import Foundation
import Observation
import ToccataCore
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif
#if canImport(Translation)
import Translation
#endif

// MARK: - Reader View State

enum LyricsViewState: Equatable {
    case idle
    case loading
    case loaded(LyricsDocument, source: LyricsLoadSource)
    case missing(source: LyricsLoadSource?)
    case unavailableOffline
    case unavailableForLocalTrack
    case failed(String)

    var document: LyricsDocument? {
        if case let .loaded(document, _) = self {
            return document
        }
        return nil
    }

    var source: LyricsLoadSource? {
        switch self {
        case let .loaded(_, source): return source
        case let .missing(source): return source
        default: return nil
        }
    }

    var hasReadableLyrics: Bool {
        document?.hasDisplayableContent == true
    }
}

// MARK: - Now Playing Lyrics Reader Controller

/// Coordinates lyrics loading, offline caching, active-line playback following, line seeking,
/// display-awake management, on-device Apple Translation, and strict stale-task cancellation.
@MainActor @Observable
final class LyricsReaderController {
    private struct TrackLoadKey: Equatable {
        let itemID: String
        let queueEntryID: UUID
        let scope: AccountScope
        let accountGeneration: UUID
    }

    struct PendingTranslationRequest: Sendable {
        let token: UInt64
        let itemID: String
        let plan: LyricsTranslationBatchPlan
        let targetLanguage: LyricsTranslationLanguage
        let sourceHint: LyricsTranslationLanguage?
    }

    static let topAnchorID = "__toccata_lyrics_top__"

    private(set) var state: LyricsViewState = .idle
    private(set) var isRefreshing = false
    private(set) var followState = LyricsPlaybackFollowState()
    private(set) var scrollTargetLineID: String?
    private(set) var scrollTargetNonce: UInt64 = 0
    private(set) var loadedScrollIdentity: UUID?
    private(set) var isKeepingDisplayAwake = false
    var keepAwakeEnabled = true {
        didSet {
            evaluateDisplayAwake()
        }
    }

    // Translation state
    private(set) var translationState: LyricsTranslationState = .off
    private(set) var selectedTargetLanguageCode: String
    private(set) var supportedLanguages: [LyricsTranslationLanguage] = []
    private(set) var hasLoadedSupportedLanguages = false
    private(set) var pendingTranslation: PendingTranslationRequest?
    #if canImport(Translation)
    private(set) var translationConfiguration: TranslationSession.Configuration?
    @ObservationIgnored private var lastTranslationConfiguration = TranslationSession.Configuration()
    #endif

    @ObservationIgnored private let screenAwakeController: any ScreenAwakeControlling
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var loadToken: UInt64 = 0
    @ObservationIgnored private var loadSession: JellyfinSession?
    @ObservationIgnored private var availabilityTask: Task<Void, Never>?
    @ObservationIgnored private var languagesTask: Task<Void, Never>?
    @ObservationIgnored private var translationToken: UInt64 = 0
    @ObservationIgnored private var loadedKey: TrackLoadKey?
    @ObservationIgnored private var isReaderVisible = false
    @ObservationIgnored private var isSceneActive = true

    init(
        screenAwakeController: any ScreenAwakeControlling = PlatformScreenAwakeController()
    ) {
        self.screenAwakeController = screenAwakeController
        self.selectedTargetLanguageCode = Self.defaultTargetLanguageCode()
    }

    var activeLineID: String? { followState.activeLineID }
    var isFollowingPlayback: Bool { followState.isFollowingPlayback }

    var selectedTargetLanguage: LyricsTranslationLanguage {
        LyricsTranslationLanguage(code: selectedTargetLanguageCode)
    }

    var isTranslationSupportedOnPlatform: Bool {
        #if canImport(Translation)
        return true
        #else
        return false
        #endif
    }

    // MARK: - Loading & Stale Task Cancellation

    func loadLyrics(
        for song: Song,
        queueEntryID: UUID,
        session: JellyfinSession?,
        libraryScope: LibraryScope?,
        service: LyricsService,
        accountGeneration: UUID,
        playbackPosition: @escaping @MainActor () -> Double,
        isCurrentRequest: @escaping @MainActor () -> Bool,
        forceRefresh: Bool = false
    ) {
        let resolvedScope: AccountScope? = session.map(AccountScope.init(session:))
            ?? libraryScope.map { AccountScope(serverID: $0.serverID, userID: $0.userID) }

        guard let rawItemID = song.track.jellyfinID,
              let itemID = try? LyricsItemIDValidator.validatedItemID(rawItemID),
              let scope = resolvedScope else {
            cancelLoad()
            cancelTranslation()
            loadedKey = nil
            followState.resetForNewTrack()
            scrollTargetLineID = nil
            loadedScrollIdentity = nil
            state = .unavailableForLocalTrack
            evaluateDisplayAwake()
            return
        }

        let key = TrackLoadKey(
            itemID: itemID, queueEntryID: queueEntryID, scope: scope, accountGeneration: accountGeneration
        )

        if !forceRefresh, loadedKey == key {
            switch state {
            case .loaded:
                if loadTask != nil && loadSession != session {
                    cancelLoad()
                }
                updatePlaybackPosition(playbackPosition())
                return
            case .loading where loadTask != nil && loadSession == session:
                return
            case .missing where session == nil:
                return
            case .unavailableOffline where session == nil:
                return
            default:
                break
            }
        }

        let sameTrackRefresh = forceRefresh && state.document?.itemID == itemID && loadedKey == key
        cancelLoad()
        let requestToken = loadToken
        loadedKey = key
        loadSession = session

        if !sameTrackRefresh {
            cancelTranslation()
            followState.resetForNewTrack()
            scrollTargetLineID = nil
            loadedScrollIdentity = nil
            state = .loading
            isRefreshing = false
        } else {
            isRefreshing = true
        }
        evaluateDisplayAwake()

        let policy: LyricsCachePolicy = forceRefresh ? .refreshRemote : .cacheFirst

        loadTask = Task { [weak self] in
            do {
                let result = try await service.loadLyrics(
                    itemID: itemID,
                    scope: scope,
                    session: session,
                    policy: policy
                )
                guard let self,
                      !Task.isCancelled,
                      self.loadToken == requestToken,
                      self.loadedKey == key, isCurrentRequest() else {
                    return
                }

                self.loadTask = nil
                self.loadSession = nil
                self.isRefreshing = false
                switch result {
                case let .available(document, source):
                    let previous = self.state.document
                    let translationInputsChanged = previous?.lines != document.lines
                        || previous?.metadata.language != document.metadata.language
                    self.loadedScrollIdentity = key.queueEntryID
                    self.state = .loaded(document, source: source)
                    if translationInputsChanged && sameTrackRefresh {
                        self.cancelTranslation()
                    }
                    if self.isFollowingPlayback {
                        self.resumeFollowing(at: playbackPosition())
                    } else {
                        self.updatePlaybackPosition(playbackPosition())
                    }

                case let .missing(source):
                    self.cancelTranslation()
                    self.followState.resetForNewTrack()
                    self.state = .missing(source: source)

                case .unavailableOffline:
                    self.cancelTranslation()
                    self.followState.resetForNewTrack()
                    self.state = .unavailableOffline
                }
                self.evaluateDisplayAwake()
            } catch {
                guard let self,
                      !Task.isCancelled,
                      self.loadToken == requestToken,
                      self.loadedKey == key, isCurrentRequest() else {
                    return
                }
                self.loadTask = nil
                self.loadSession = nil
                self.isRefreshing = false
                if !sameTrackRefresh {
                    self.state = .failed(Self.userFacingLoadError(error))
                }
                self.evaluateDisplayAwake()
            }
        }
    }

    // MARK: - Playback Highlighting, Following & Line Seeking

    func updatePlaybackPosition(_ position: Double) {
        var next = followState
        let targetID = next.updatePlaybackPosition(position, document: state.document)
        let hadActiveLine = followState.activeLineID != nil
        if next != followState {
            followState = next
        }
        if let targetID {
            requestScroll(to: targetID)
        } else if hadActiveLine, next.activeLineID == nil, next.isFollowingPlayback {
            requestScroll(to: Self.topAnchorID)
        }
    }

    func userDidBeginManualScroll() {
        guard state.document?.isTimed == true else { return }
        followState.userDidBeginManualScroll()
    }

    func resumeFollowing(at position: Double) {
        if let targetID = followState.resumeFollowing(at: position, document: state.document) {
            requestScroll(to: targetID)
        }
    }

    func seek(to line: LyricsLine, music: MusicModel) {
        guard let entry = music.queue.currentEntry, loadedKey?.queueEntryID == entry.id,
              loadedKey?.accountGeneration == music.accountGeneration,
              let document = state.document,
              let targetSeconds = document.seekTarget(for: line, trackDuration: music.queue.playbackDuration) else {
            return
        }
        music.queue.seek(to: targetSeconds)
        let targetID = followState.didSeek(to: line)
        requestScroll(to: targetID)
    }

    private func requestScroll(to lineID: String) {
        scrollTargetLineID = lineID
        scrollTargetNonce &+= 1
    }

    // MARK: - Display Awake Lifecycle

    func updateReaderLifecycle(isVisible: Bool, isSceneActive: Bool) {
        self.isReaderVisible = isVisible
        self.isSceneActive = isSceneActive
        if !isVisible {
            cancelAllWork()
            loadedKey = nil
            followState.resetForNewTrack()
            scrollTargetLineID = nil
            loadedScrollIdentity = nil
            state = .idle
        }
        evaluateDisplayAwake()
    }

    func releaseDisplayAwake() {
        screenAwakeController.endKeepingAwake()
        isKeepingDisplayAwake = screenAwakeController.isKeepingAwake
    }

    private func evaluateDisplayAwake() {
        let shouldKeepAwake = LyricsDisplayAwakePolicy.shouldKeepDisplayAwake(
            isReaderVisible: isReaderVisible,
            isSceneActive: isSceneActive,
            keepAwakeEnabled: keepAwakeEnabled,
            hasReadableLyrics: state.hasReadableLyrics
        )
        if shouldKeepAwake {
            screenAwakeController.beginKeepingAwake(reason: "Reading lyrics in Toccata")
        } else {
            screenAwakeController.endKeepingAwake()
        }
        isKeepingDisplayAwake = screenAwakeController.isKeepingAwake
    }

    // MARK: - On-Device Apple Translation

    func loadSupportedLanguagesIfNeeded() {
        #if canImport(Translation)
        guard !hasLoadedSupportedLanguages, languagesTask == nil else { return }
        languagesTask = Task { [weak self] in
            let identifiers = await Self.fetchSupportedLanguageIdentifiers()
            guard let self, !Task.isCancelled else { return }
            let locale = Locale.current
            var seenCodes = Set<String>()
            var normalized: [LyricsTranslationLanguage] = []
            for identifier in identifiers {
                let item = LyricsTranslationLanguage(code: identifier)
                if !item.code.isEmpty, seenCodes.insert(item.code.lowercased()).inserted {
                    normalized.append(item)
                }
            }
            normalized.sort {
                $0.displayName(in: locale).localizedStandardCompare($1.displayName(in: locale)) == .orderedAscending
            }
            self.supportedLanguages = normalized
            self.hasLoadedSupportedLanguages = true
            self.languagesTask = nil
        }
        #else
        hasLoadedSupportedLanguages = true
        #endif
    }

    func toggleTranslation() {
        if translationState.isActiveOrBusy {
            cancelTranslation()
        } else {
            translateCurrentLyrics(to: selectedTargetLanguageCode)
        }
    }

    func selectTargetLanguage(_ code: String) {
        selectedTargetLanguageCode = code
        translateCurrentLyrics(to: code)
    }

    func translateCurrentLyrics(to targetCode: String) {
        guard let document = state.document, document.hasDisplayableContent else {
            cancelTranslation()
            return
        }

        selectedTargetLanguageCode = targetCode
        cancelTranslation()

        let targetLanguage = LyricsTranslationLanguage(code: targetCode)
        let plan = document.translationBatchPlan()
        guard !plan.isEmpty else {
            translationState = .unavailable(.nothingToTranslate)
            return
        }

        #if canImport(Translation)
        translationToken &+= 1
        let token = translationToken
        let itemID = document.itemID
        let locale = Locale.current
        let targetDisplayName = targetLanguage.displayName(in: locale)

        // Fast local hint from Jellyfin metadata or NaturalLanguage (only when confident).
        let sourceHint = Self.detectSourceLanguageHint(for: document, sampleText: plan.sampleText)
        if let sourceHint, sourceHint.matchesBaseLanguage(of: targetLanguage) {
            translationState = .unavailable(.sameLanguage(languageName: targetDisplayName))
            return
        }

        translationState = .checkingAvailability
        let targetLocaleLanguage = Locale.Language(identifier: targetLanguage.code)
        let sourceLanguage = sourceHint.map { Locale.Language(identifier: $0.code) }

        availabilityTask = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let status = try await Self.checkLanguageAvailability(
                    sampleText: plan.sampleText,
                    source: sourceLanguage,
                    target: targetLocaleLanguage
                )
                try Task.checkCancellation()

                guard let self,
                      self.translationToken == token,
                      self.state.document?.itemID == itemID else {
                    return
                }

                switch status {
                case .installed:
                    self.beginTranslationSession(
                        token: token,
                        itemID: itemID,
                        plan: plan,
                        sourceLanguage: sourceLanguage,
                        targetLanguage: targetLanguage,
                        targetLocaleLanguage: targetLocaleLanguage,
                        sourceHint: sourceHint,
                        needsDownload: false
                    )

                case .supported:
                    self.beginTranslationSession(
                        token: token,
                        itemID: itemID,
                        plan: plan,
                        sourceLanguage: sourceLanguage,
                        targetLanguage: targetLanguage,
                        targetLocaleLanguage: targetLocaleLanguage,
                        sourceHint: sourceHint,
                        needsDownload: true
                    )

                case .unsupported:
                    let sourceName = sourceHint?.displayName(in: locale)
                    self.translationState = .unavailable(
                        .unsupportedLanguage(sourceName: sourceName, targetName: targetDisplayName)
                    )
                @unknown default:
                    self.translationState = .unavailable(
                        .unsupportedLanguage(sourceName: sourceHint?.displayName(in: locale), targetName: targetDisplayName)
                    )
                }
            } catch {
                guard let self,
                      self.translationToken == token,
                      self.state.document?.itemID == itemID else {
                    return
                }
                self.translationState = error is CancellationError ? .off : Self.mapPlatformTranslationError(
                    error,
                    sourceHint: sourceHint,
                    targetLanguage: targetLanguage,
                    locale: locale
                )
            }
        }
        #else
        translationState = .unavailable(.platformUnavailable)
        #endif
    }

    #if canImport(Translation)
    private func beginTranslationSession(
        token: UInt64,
        itemID: String,
        plan: LyricsTranslationBatchPlan,
        sourceLanguage: Locale.Language?,
        targetLanguage: LyricsTranslationLanguage,
        targetLocaleLanguage: Locale.Language,
        sourceHint: LyricsTranslationLanguage?,
        needsDownload: Bool
    ) {
        pendingTranslation = PendingTranslationRequest(
            token: token,
            itemID: itemID,
            plan: plan,
            targetLanguage: targetLanguage,
            sourceHint: sourceHint
        )
        translationState = needsDownload
            ? .awaitingDownload(targetLanguageCode: targetLanguage.code)
            : .translating(targetLanguageCode: targetLanguage.code)

        lastTranslationConfiguration.source = sourceLanguage
        lastTranslationConfiguration.target = targetLocaleLanguage
        lastTranslationConfiguration.invalidate()
        translationConfiguration = lastTranslationConfiguration
    }

    func applyTranslationSuccess(
        token: UInt64,
        itemID: String,
        targetLanguageCode: String,
        detectedSourceCode: String?,
        translatedLinesByID: [String: String]
    ) {
        guard isCurrentTranslation(token: token, itemID: itemID) else { return }
        pendingTranslation = nil
        translationConfiguration = nil

        if translatedLinesByID.isEmpty {
            translationState = .unavailable(.nothingToTranslate)
            return
        }

        translationState = .translated(
            LyricsTranslationResult(
                itemID: itemID,
                sourceLanguageCode: detectedSourceCode,
                targetLanguageCode: targetLanguageCode,
                translatedLinesByID: translatedLinesByID
            )
        )
    }

    func applyTranslationFailure(
        token: UInt64,
        itemID: String,
        error: any Error,
        sourceHint: LyricsTranslationLanguage?,
        targetLanguage: LyricsTranslationLanguage
    ) {
        guard isCurrentTranslation(token: token, itemID: itemID) else { return }
        pendingTranslation = nil
        translationConfiguration = nil

        if error is CancellationError {
            translationState = .off
            return
        }
        translationState = Self.mapPlatformTranslationError(
            error,
            sourceHint: sourceHint,
            targetLanguage: targetLanguage,
            locale: .current
        )
    }

    func isCurrentTranslation(token: UInt64, itemID: String) -> Bool {
        pendingTranslation?.token == token && state.document?.itemID == itemID
    }
    #endif

    func cancelTranslation() {
        translationToken &+= 1
        availabilityTask?.cancel()
        availabilityTask = nil
        pendingTranslation = nil
        #if canImport(Translation)
        translationConfiguration = nil
        #endif
        translationState = .off
    }

    private func cancelLoad() {
        loadToken &+= 1
        loadTask?.cancel()
        loadTask = nil
        loadSession = nil
        isRefreshing = false
    }

    private func cancelAllWork() {
        cancelLoad()
        languagesTask?.cancel()
        languagesTask = nil
        cancelTranslation()
    }

    // MARK: - Helpers

    private static func defaultTargetLanguageCode() -> String {
        if let code = Locale.current.language.languageCode?.identifier, !code.isEmpty {
            return code
        }
        if let preferred = Locale.preferredLanguages.first, !preferred.isEmpty {
            return LyricsTranslationLanguage(code: preferred).baseLanguageCode
        }
        return "en"
    }

    private static func detectSourceLanguageHint(
        for document: LyricsDocument,
        sampleText: String
    ) -> LyricsTranslationLanguage? {
        if let metadataLanguage = document.metadata.language, !metadataLanguage.isEmpty {
            return LyricsTranslationLanguage(code: metadataLanguage)
        }
        #if canImport(NaturalLanguage)
        guard sampleText.count >= 24 else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sampleText)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 1)
        if let (lang, confidence) = hypotheses.first,
           lang != .undetermined,
           confidence >= 0.75 {
            return LyricsTranslationLanguage(code: lang.rawValue)
        }
        #endif
        return nil
    }

    #if canImport(Translation)
    nonisolated private static func fetchSupportedLanguageIdentifiers() async -> [String] {
        let available = await LanguageAvailability().supportedLanguages
        return available.map(\.minimalIdentifier)
    }

    nonisolated private static func checkLanguageAvailability(
        sampleText: String,
        source: Locale.Language?,
        target: Locale.Language
    ) async throws -> LanguageAvailability.Status {
        let availability = LanguageAvailability()
        if let source {
            return await availability.status(from: source, to: target)
        }
        return try await availability.status(for: sampleText, to: target)
    }

    private static func mapPlatformTranslationError(
        _ error: any Error,
        sourceHint: LyricsTranslationLanguage?,
        targetLanguage: LyricsTranslationLanguage,
        locale: Locale
    ) -> LyricsTranslationState {
        let mapped: LyricsTranslationError
        if TranslationError.alreadyCancelled ~= error {
            mapped = .cancelled
        } else if TranslationError.unsupportedSourceLanguage ~= error {
            mapped = .unsupportedSourceLanguage
        } else if TranslationError.unsupportedTargetLanguage ~= error {
            mapped = .unsupportedTargetLanguage
        } else if TranslationError.unsupportedLanguagePairing ~= error {
            mapped = .unsupportedLanguagePairing
        } else if TranslationError.unableToIdentifyLanguage ~= error {
            mapped = .unableToIdentifyLanguage
        } else if TranslationError.notInstalled ~= error {
            mapped = .notInstalled
        } else if TranslationError.nothingToTranslate ~= error {
            mapped = .nothingToTranslate
        } else if TranslationError.internalError ~= error {
            mapped = .internalFailure
        } else {
            return .unavailable(.failed(String(localized: "Couldn’t translate these lyrics on this device.")))
        }
        return LyricsTranslationCoordinator.mapError(
            mapped,
            sourceLanguage: sourceHint,
            targetLanguage: targetLanguage,
            locale: locale
        )
    }
    #endif

    private static func userFacingLoadError(_ error: any Error) -> String {
        if let jfError = error as? JellyfinClientError {
            switch jfError {
            case .invalidCredentials:
                return String(localized: "Sign in to Jellyfin again to load lyrics.")
            case .crossOriginRedirectBlocked:
                return String(localized: "Blocked an unsafe server redirect while loading lyrics.")
            case .networkFailure:
                return String(localized: "Couldn’t reach your Jellyfin server to load lyrics.")
            case let .httpError(code):
                return String(localized: "Jellyfin couldn’t load lyrics right now (HTTP \(code)).")
            default:
                return String(localized: "Couldn’t load lyrics from your Jellyfin server.")
            }
        }
        return String(localized: "Couldn’t load lyrics for this song.")
    }
}
