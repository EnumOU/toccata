import Foundation

// MARK: - Playback Follow State Machine

/// Pure state machine coordinating timed-lyrics active-line highlighting, manual scroll pause,
/// line tap-to-seek, and auto-follow resumption.
public struct LyricsPlaybackFollowState: Equatable, Sendable {
    public private(set) var isFollowingPlayback: Bool = true
    public private(set) var activeLineID: String?

    public init(isFollowingPlayback: Bool = true, activeLineID: String? = nil) {
        self.isFollowingPlayback = isFollowingPlayback
        self.activeLineID = activeLineID
    }

    /// Updates `activeLineID` for `position` and returns a scroll target line ID only when
    /// playback following is active and the active line changed.
    @discardableResult
    public mutating func updatePlaybackPosition(
        _ position: Double,
        document: LyricsDocument?,
        tolerance: Double = 0.001
    ) -> String? {
        let nextID = document?.activeLine(at: position, tolerance: tolerance)?.id
        let changed = nextID != activeLineID
        activeLineID = nextID
        guard isFollowingPlayback, changed else { return nil }
        return nextID
    }

    /// Pauses automatic scrolling when the listener manually scrolls away to read ahead or back.
    public mutating func userDidBeginManualScroll() {
        isFollowingPlayback = false
    }

    /// Re-enables automatic scrolling and returns the current active line ID (if any) to scroll to.
    @discardableResult
    public mutating func resumeFollowing(
        at position: Double,
        document: LyricsDocument?,
        tolerance: Double = 0.001
    ) -> String? {
        isFollowingPlayback = true
        activeLineID = document?.activeLine(at: position, tolerance: tolerance)?.id
        return activeLineID
    }

    /// Records a line tap-to-seek action, immediately highlights the tapped line, and re-enables following.
    @discardableResult
    public mutating func didSeek(to line: LyricsLine) -> String {
        isFollowingPlayback = true
        activeLineID = line.id
        return line.id
    }

    /// Resets active-line tracking and re-enables playback following when switching tracks.
    public mutating func resetForNewTrack() {
        isFollowingPlayback = true
        activeLineID = nil
    }
}

// MARK: - Display Awake Policy

/// Pure decision rule for keeping the display awake while actively reading lyrics.
public enum LyricsDisplayAwakePolicy: Sendable {
    public static func shouldKeepDisplayAwake(
        isReaderVisible: Bool,
        isSceneActive: Bool,
        keepAwakeEnabled: Bool,
        hasReadableLyrics: Bool
    ) -> Bool {
        isReaderVisible && isSceneActive && keepAwakeEnabled && hasReadableLyrics
    }
}

// MARK: - Translation Models & Batch Planning

/// Identifies a language for on-device lyrics translation.
public struct LyricsTranslationLanguage: Identifiable, Hashable, Codable, Sendable {
    public let code: String
    public var id: String { code }

    public init(code: String) {
        self.code = code.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Normalized primary language subtag (e.g. `"en"` from `"en-US"` or `"zh-Hans"` preserved for scripts).
    public var baseLanguageCode: String {
        let components = Locale.Components(identifier: code)
        return components.languageComponents.languageCode?.identifier.lowercased()
            ?? code.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init)?.lowercased()
            ?? code.lowercased()
    }

    public func matchesBaseLanguage(of other: LyricsTranslationLanguage) -> Bool {
        !baseLanguageCode.isEmpty && baseLanguageCode == other.baseLanguageCode
    }

    public func displayName(in locale: Locale = .current) -> String {
        if let localized = locale.localizedString(forIdentifier: code), !localized.isEmpty {
            return localized
        }
        if let localizedCode = locale.localizedString(forLanguageCode: baseLanguageCode), !localizedCode.isEmpty {
            return localizedCode
        }
        return code.uppercased()
    }
}

/// One unique text entry to send to an on-device translation backend.
public struct LyricsTranslationBatchEntry: Equatable, Hashable, Sendable {
    public let key: String
    public let text: String
    public let lineIDs: [String]

    public init(key: String, text: String, lineIDs: [String]) {
        self.key = key
        self.text = text
        self.lineIDs = lineIDs
    }
}

/// Deduplicated batch plan mapping non-empty lyric lines to unique translation requests and back.
public struct LyricsTranslationBatchPlan: Equatable, Sendable {
    public let itemID: String
    public let entries: [LyricsTranslationBatchEntry]
    public let sampleText: String

    public init(document: LyricsDocument) {
        self.itemID = document.itemID
        var keyByText: [String: Int] = [:]
        var groupedTexts: [String] = []
        var groupedLineIDs: [[String]] = []

        for line in document.lines where !line.isBlank {
            let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if let existingIndex = keyByText[trimmed] {
                groupedLineIDs[existingIndex].append(line.id)
            } else {
                let nextIndex = groupedTexts.count
                keyByText[trimmed] = nextIndex
                groupedTexts.append(trimmed)
                groupedLineIDs.append([line.id])
            }
        }

        self.entries = groupedTexts.enumerated().map { idx, text in
            LyricsTranslationBatchEntry(
                key: "u-\(idx)",
                text: text,
                lineIDs: groupedLineIDs[idx]
            )
        }

        // Build a bounded representative sample for language detection / availability checks.
        self.sampleText = groupedTexts.prefix(12).joined(separator: "\n")
    }

    public var isEmpty: Bool { entries.isEmpty }

    /// Expands translated responses keyed by `LyricsTranslationBatchEntry.key` back onto every matching `LyricsLine.id`.
    public func expandTranslations(_ translatedByKey: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for entry in entries {
            guard let translated = translatedByKey[entry.key]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !translated.isEmpty else {
                continue
            }
            for lineID in entry.lineIDs {
                result[lineID] = translated
            }
        }
        return result
    }
}

/// Availability status for translating a lyrics document into a target language.
public enum LyricsTranslationAvailability: Equatable, Sendable {
    case installed
    case downloadRequired
    case sameLanguage(languageCode: String)
    case unsupported(sourceLanguageCode: String?)
    case unableToIdentifyLanguage
    case platformUnavailable
}

/// Reason why on-device translation could not be completed for the current track/language pair.
public enum LyricsTranslationUnavailableReason: Equatable, Hashable, Sendable {
    case sameLanguage(languageName: String)
    case unsupportedLanguage(sourceName: String?, targetName: String)
    case unableToIdentifyLanguage
    case languagePackNotInstalled(targetName: String)
    case nothingToTranslate
    case platformUnavailable
    case failed(String)

    public var localizedMessage: String {
        switch self {
        case let .sameLanguage(languageName):
            return "Lyrics are already in \(languageName)."
        case let .unsupportedLanguage(sourceName, targetName):
            if let sourceName, !sourceName.isEmpty {
                return "On-device translation isn’t available from \(sourceName) to \(targetName)."
            }
            return "On-device translation to \(targetName) isn’t supported for these lyrics."
        case .unableToIdentifyLanguage:
            return "Couldn’t identify the language of these lyrics for translation."
        case let .languagePackNotInstalled(targetName):
            return "The on-device \(targetName) translation pack isn’t installed yet."
        case .nothingToTranslate:
            return "There are no lyric lines to translate."
        case .platformUnavailable:
            return "On-device translation isn’t available on this device."
        case let .failed(message):
            return message
        }
    }
}

/// Error domain mapped into graceful `LyricsTranslationUnavailableReason` states.
public enum LyricsTranslationError: Error, Equatable, Sendable {
    case unsupportedSourceLanguage
    case unsupportedTargetLanguage
    case unsupportedLanguagePairing
    case unableToIdentifyLanguage
    case notInstalled
    case nothingToTranslate
    case sameLanguage(languageCode: String)
    case cancelled
    case platformUnavailable
    case internalFailure
}

/// Completed on-device lyrics translation keyed by `LyricsLine.id`.
public struct LyricsTranslationResult: Equatable, Hashable, Sendable {
    public let itemID: String
    public let sourceLanguageCode: String?
    public let targetLanguageCode: String
    public let translatedLinesByID: [String: String]

    public init(
        itemID: String,
        sourceLanguageCode: String?,
        targetLanguageCode: String,
        translatedLinesByID: [String: String]
    ) {
        self.itemID = itemID
        self.sourceLanguageCode = sourceLanguageCode
        self.targetLanguageCode = targetLanguageCode
        self.translatedLinesByID = translatedLinesByID
    }
}

/// UI-facing translation lifecycle state for the currently displayed lyrics.
public enum LyricsTranslationState: Equatable, Hashable, Sendable {
    case off
    case checkingAvailability
    case awaitingDownload(targetLanguageCode: String)
    case translating(targetLanguageCode: String)
    case translated(LyricsTranslationResult)
    case unavailable(LyricsTranslationUnavailableReason)

    public var isActiveOrBusy: Bool {
        switch self {
        case .off, .unavailable: return false
        case .checkingAvailability, .awaitingDownload, .translating, .translated: return true
        }
    }

    public var result: LyricsTranslationResult? {
        if case let .translated(result) = self { return result }
        return nil
    }
}

/// Testable backend abstraction for checking availability and translating deduplicated lyric entries.
public protocol LyricsTranslationBackend: Sendable {
    func checkAvailability(
        sampleText: String,
        hintedSourceLanguage: LyricsTranslationLanguage?,
        targetLanguage: LyricsTranslationLanguage
    ) async throws -> LyricsTranslationAvailability

    func translate(
        entries: [LyricsTranslationBatchEntry],
        hintedSourceLanguage: LyricsTranslationLanguage?,
        targetLanguage: LyricsTranslationLanguage
    ) async throws -> (sourceLanguageCode: String?, translatedByKey: [String: String])
}

/// Coordinates on-device lyrics translation with deduplication, graceful error mapping,
/// and strict stale-task cancellation.
public actor LyricsTranslationCoordinator {
    private let backend: any LyricsTranslationBackend
    private var activeToken: UInt64 = 0
    private var activeTask: Task<LyricsTranslationState, Never>?

    public init(backend: any LyricsTranslationBackend) {
        self.backend = backend
    }

    /// Cancels any in-flight translation work immediately.
    public func cancel() {
        activeToken &+= 1
        activeTask?.cancel()
        activeTask = nil
    }

    /// Translates `document` into `targetLanguage`, cancelling any prior in-flight translation.
    /// Returns `nil` if superseded or cancelled before completion.
    public func translate(
        document: LyricsDocument,
        targetLanguage: LyricsTranslationLanguage,
        hintedSourceLanguage: LyricsTranslationLanguage? = nil,
        locale: Locale = .current
    ) async -> LyricsTranslationState? {
        activeToken &+= 1
        let requestToken = activeToken
        activeTask?.cancel()
        activeTask = nil
        guard !Task.isCancelled else { return nil }

        let plan = document.translationBatchPlan()
        let targetName = targetLanguage.displayName(in: locale)
        if plan.isEmpty {
            return .unavailable(.nothingToTranslate)
        }

        let resolvedSourceHint = hintedSourceLanguage
            ?? document.metadata.language.map { LyricsTranslationLanguage(code: $0) }

        if let resolvedSourceHint, resolvedSourceHint.matchesBaseLanguage(of: targetLanguage) {
            return .unavailable(.sameLanguage(languageName: targetName))
        }

        let backend = self.backend
        let task = Task<LyricsTranslationState, Never> {
            do {
                try Task.checkCancellation()
                let availability = try await backend.checkAvailability(
                    sampleText: plan.sampleText,
                    hintedSourceLanguage: resolvedSourceHint,
                    targetLanguage: targetLanguage
                )
                try Task.checkCancellation()

                switch availability {
                case .installed, .downloadRequired:
                    let response = try await backend.translate(
                        entries: plan.entries,
                        hintedSourceLanguage: resolvedSourceHint,
                        targetLanguage: targetLanguage
                    )
                    try Task.checkCancellation()
                    let expanded = plan.expandTranslations(response.translatedByKey)
                    guard !expanded.isEmpty else {
                        return .unavailable(.nothingToTranslate)
                    }
                    let result = LyricsTranslationResult(
                        itemID: document.itemID,
                        sourceLanguageCode: response.sourceLanguageCode ?? resolvedSourceHint?.code,
                        targetLanguageCode: targetLanguage.code,
                        translatedLinesByID: expanded
                    )
                    return .translated(result)

                case let .sameLanguage(code):
                    let name = LyricsTranslationLanguage(code: code).displayName(in: locale)
                    return .unavailable(.sameLanguage(languageName: name))

                case let .unsupported(sourceCode):
                    let sourceName = sourceCode.map { LyricsTranslationLanguage(code: $0).displayName(in: locale) }
                    return .unavailable(.unsupportedLanguage(sourceName: sourceName, targetName: targetName))

                case .unableToIdentifyLanguage:
                    return .unavailable(.unableToIdentifyLanguage)

                case .platformUnavailable:
                    return .unavailable(.platformUnavailable)
                }
            } catch is CancellationError {
                return .off
            } catch let error as LyricsTranslationError {
                return Self.mapError(
                    error,
                    sourceLanguage: resolvedSourceHint,
                    targetLanguage: targetLanguage,
                    locale: locale
                )
            } catch {
                return .unavailable(.failed("Couldn’t translate these lyrics on this device."))
            }
        }

        activeTask = task
        let outcome = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard requestToken == activeToken else { return nil }
        activeTask = nil
        return Task.isCancelled ? nil : outcome
    }

    public static func mapError(
        _ error: LyricsTranslationError,
        sourceLanguage: LyricsTranslationLanguage?,
        targetLanguage: LyricsTranslationLanguage,
        locale: Locale = .current
    ) -> LyricsTranslationState {
        let targetName = targetLanguage.displayName(in: locale)
        let sourceName = sourceLanguage?.displayName(in: locale)
        switch error {
        case .cancelled:
            return .off
        case let .sameLanguage(code):
            let name = LyricsTranslationLanguage(code: code).displayName(in: locale)
            return .unavailable(.sameLanguage(languageName: name))
        case .unsupportedSourceLanguage, .unsupportedTargetLanguage, .unsupportedLanguagePairing:
            return .unavailable(.unsupportedLanguage(sourceName: sourceName, targetName: targetName))
        case .unableToIdentifyLanguage:
            return .unavailable(.unableToIdentifyLanguage)
        case .notInstalled:
            return .unavailable(.languagePackNotInstalled(targetName: targetName))
        case .nothingToTranslate:
            return .unavailable(.nothingToTranslate)
        case .platformUnavailable:
            return .unavailable(.platformUnavailable)
        case .internalFailure:
            return .unavailable(.failed("On-device translation isn’t available right now."))
        }
    }
}
