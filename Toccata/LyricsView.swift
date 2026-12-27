import SwiftUI
import ToccataCore
#if canImport(Translation)
import Translation
#endif

/// Gallery-styled Lyrics reader surface embedded inside `NowPlayingView`.
///
/// Supports:
/// - Timed Jellyfin lyrics with active-line highlight, smooth playback following, manual scroll pause + resume,
///   and tap-to-seek by line.
/// - Plain (unsynced) Jellyfin lyrics and graceful missing/offline/local-track states.
/// - Display-awake management while visible and active in the foreground.
/// - On-device Apple Translation with target language selection and graceful unsupported/missing-language handling.
struct NowPlayingLyricsPanel: View {
    @Environment(MusicModel.self) private var music
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Bindable var controller: LyricsReaderController
    let song: Song
    let compact: Bool
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            lyricsToolbar
                .padding(.horizontal, compact ? 4 : 8)
                .padding(.bottom, 10)

            translationStatusBanner

            lyricsBody
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Top Toolbar

    private var lyricsToolbar: some View {
        HStack(spacing: 10) {
            if compact {
                Cover(album: song.album, radius: 8, pixelSize: 160)
                    .frame(width: 42, height: 42)
                VStack(alignment: .leading, spacing: 2) {
                    Text(song.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(song.artist)
                        .font(.caption)
                        .foregroundStyle(Color.primary.opacity(0.76))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(spacing: 8) {
                    Label("Lyrics", systemImage: "quote.bubble.fill")
                        .font(.headline)
                    if let badge = modeBadgeText {
                        Text(badge)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.primary.opacity(0.16), in: .capsule)
                    }
                }
                Spacer(minLength: 8)
            }

            if controller.state.hasReadableLyrics {
                translationControls
            }

            if music.jellyfinSession != nil && song.track.jellyfinID != nil {
                Button {
                    LyricsTrackRequest(music)?.load(in: music, controller: controller, forceRefresh: true)
                } label: {
                    Group {
                        if controller.isRefreshing {
                            ProgressView()
                                .controlSize(.small)
                                .tint(Color.primary)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.body.weight(.semibold))
                        }
                    }
                    .frame(width: 36, height: 36)
                    .background(Color.primary.opacity(0.14), in: .circle)
                }
                .buttonStyle(.plain)
                .disabled(controller.isRefreshing)
                .accessibilityLabel("Refresh Lyrics")
                .help("Refresh Lyrics")
            }

            if !compact {
                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .frame(width: 36, height: 36)
                        .background(Color.primary.opacity(0.14), in: .circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close Lyrics")
                .help("Close Lyrics")
            }
        }
    }

    private var modeBadgeText: String? {
        guard case let .loaded(document, source) = controller.state else { return nil }
        switch (document.kind, source) {
        case (.timed, .cache): return String(localized: "Synced · Saved")
        case (.plain, .cache): return String(localized: "Plain · Saved")
        case (.plain, .remote): return String(localized: "Unsynced")
        case (.timed, .remote): return nil
        }
    }

    @ViewBuilder
    private var translationControls: some View {
        let isActive = controller.translationState.isActiveOrBusy
        Menu {
            if isActive {
                Button("Show Original Only", systemImage: "text.alignleft") {
                    controller.cancelTranslation()
                }
                Divider()
            } else {
                Button(
                    "Translate to \(controller.selectedTargetLanguage.displayName())",
                    systemImage: "translate"
                ) {
                    controller.translateCurrentLyrics(to: controller.selectedTargetLanguageCode)
                }
                Divider()
            }

            if controller.supportedLanguages.isEmpty {
                Button("Translate Lyrics", systemImage: "translate") {
                    controller.translateCurrentLyrics(to: controller.selectedTargetLanguageCode)
                }
            } else {
                Section("Translate To") {
                    ForEach(controller.supportedLanguages) { language in
                        Button {
                            controller.selectTargetLanguage(language.code)
                        } label: {
                            HStack {
                                Text(language.displayName())
                                if language.code == controller.selectedTargetLanguageCode && isActive {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                if case .checkingAvailability = controller.translationState {
                    ProgressView().controlSize(.mini).tint(Color.primary)
                } else if case .translating = controller.translationState {
                    ProgressView().controlSize(.mini).tint(Color.primary)
                } else if case .awaitingDownload = controller.translationState {
                    ProgressView().controlSize(.mini).tint(Color.primary)
                } else {
                    Image(systemName: "translate")
                        .font(.body.weight(.semibold))
                }
                if !compact {
                    Text(isActive ? "Translated" : "Translate")
                        .font(.caption.weight(.semibold))
                }
            }
            .padding(.horizontal, compact ? 10 : 12)
            .frame(height: 36)
            .background(isActive ? Color.primary.opacity(0.28) : Color.primary.opacity(0.14), in: .capsule)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Translate Lyrics")
        .help("Translate Lyrics On Device")
    }

    // MARK: - Translation Status Banner

    @ViewBuilder
    private var translationStatusBanner: some View {
        switch controller.translationState {
        case .off:
            EmptyView()

        case .checkingAvailability:
            statusStrip(text: String(localized: "Checking on-device translation…"), showProgress: true, dismissable: true)

        case let .awaitingDownload(targetCode):
            let name = LyricsTranslationLanguage(code: targetCode).displayName()
            statusStrip(text: String(localized: "Preparing \(name) translation on device…"), showProgress: true, dismissable: true)

        case let .translating(targetCode):
            let name = LyricsTranslationLanguage(code: targetCode).displayName()
            statusStrip(text: String(localized: "Translating to \(name)…"), showProgress: true, dismissable: true)

        case let .translated(result):
            let targetName = LyricsTranslationLanguage(code: result.targetLanguageCode).displayName()
            HStack(spacing: 8) {
                Image(systemName: "translate")
                    .font(.caption.weight(.semibold))
                Text("Translated to \(targetName) on device")
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("Hide") {
                    controller.cancelTranslation()
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.plain)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.primary.opacity(0.16), in: .capsule)
            }
            .foregroundStyle(Color.primary.opacity(0.9))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.primary.opacity(0.12), in: .rect(cornerRadius: 10))
            .padding(.horizontal, compact ? 4 : 8)
            .padding(.bottom, 8)

        case let .unavailable(reason):
            HStack(spacing: 8) {
                Image(systemName: "info.circle")
                    .font(.caption.weight(.semibold))
                Text(reason.localizedMessage)
                    .font(.caption)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Dismiss") {
                    controller.cancelTranslation()
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.plain)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.primary.opacity(0.16), in: .capsule)
            }
            .foregroundStyle(Color.primary.opacity(0.9))
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.1), in: .rect(cornerRadius: 10))
            .padding(.horizontal, compact ? 4 : 8)
            .padding(.bottom, 8)
        }
    }

    private func statusStrip(text: String, showProgress: Bool, dismissable: Bool) -> some View {
        HStack(spacing: 8) {
            if showProgress {
                ProgressView()
                    .controlSize(.mini)
                    .tint(Color.primary)
            }
            Text(text)
                .font(.caption.weight(.medium))
                .lineLimit(1)
            Spacer(minLength: 4)
            if dismissable {
                Button("Cancel") {
                    controller.cancelTranslation()
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.plain)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.primary.opacity(0.16), in: .capsule)
            }
        }
        .foregroundStyle(Color.primary.opacity(0.9))
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.12), in: .rect(cornerRadius: 10))
        .padding(.horizontal, compact ? 4 : 8)
        .padding(.bottom, 8)
    }

    // MARK: - Main Lyrics Content

    @ViewBuilder
    private var lyricsBody: some View {
        switch controller.state {
        case .idle, .loading:
            VStack(spacing: 12) {
                ProgressView()
                    .tint(Color.primary)
                Text("Loading lyrics…")
                    .font(.subheadline)
                    .foregroundStyle(Color.primary.opacity(0.75))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case let .loaded(document, source):
            lyricsScrollView(document: document, source: source)

        case .missing:
            emptyLyricsView(
                symbol: "quote.bubble",
                title: String(localized: "No Lyrics"),
                message: String(localized: "Jellyfin doesn’t have lyrics for this song."),
                canRetry: music.jellyfinSession != nil && song.track.jellyfinID != nil
            )

        case .unavailableOffline:
            emptyLyricsView(
                symbol: "wifi.slash",
                title: String(localized: "Lyrics Unavailable Offline"),
                message: String(localized: "Open this song’s lyrics while connected to save them for offline reading."),
                canRetry: false
            )

        case .unavailableForLocalTrack:
            emptyLyricsView(
                symbol: "music.note",
                title: String(localized: "No Lyrics"),
                message: String(localized: "Lyrics are loaded from your Jellyfin library."),
                canRetry: false
            )

        case let .failed(message):
            emptyLyricsView(
                symbol: "exclamationmark.triangle",
                title: String(localized: "Couldn’t Load Lyrics"),
                message: message,
                canRetry: music.jellyfinSession != nil && song.track.jellyfinID != nil
            )
        }
    }

    private func lyricsScrollView(document: LyricsDocument, source: LyricsLoadSource) -> some View {
        let translatedByID = controller.translationState.result?.translatedLinesByID ?? [:]

        return ZStack(alignment: .bottom) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: document.isTimed ? 18 : 12) {
                        Color.clear
                            .frame(height: 0)
                            .id(LyricsReaderController.topAnchorID)

                        if compact, let badge = modeBadgeText {
                            Text(badge)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color.primary.opacity(0.78))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 3)
                                .background(Color.primary.opacity(0.14), in: .capsule)
                        }

                        ForEach(document.lines) { line in
                            if document.isTimed {
                                timedLineRow(
                                    line: line,
                                    isActive: controller.activeLineID == line.id,
                                    translatedText: translatedByID[line.id]
                                )
                                .id(line.id)
                            } else {
                                plainLineRow(
                                    line: line,
                                    translatedText: translatedByID[line.id]
                                )
                                .id(line.id)
                            }
                        }

                        if let attribution = lyricsAttribution(for: document, source: source) {
                            Text(attribution)
                                .font(.caption)
                                .foregroundStyle(Color.primary.opacity(0.5))
                                .padding(.top, 14)
                        }
                    }
                    .padding(.horizontal, compact ? 4 : 12)
                    .padding(.top, 8)
                    .padding(.bottom, document.isTimed ? 64 : 28)
                }
                .scrollIndicators(.hidden)
                .onAppear {
                    if document.isTimed,
                       controller.isFollowingPlayback,
                       let activeID = controller.activeLineID {
                        proxy.scrollTo(activeID, anchor: .center)
                    }
                }
                .onScrollPhaseChange { _, newPhase in
                    if newPhase == .interacting {
                        controller.userDidBeginManualScroll()
                    }
                }
                .onChange(of: controller.scrollTargetNonce) { _, _ in
                    guard document.isTimed, controller.isFollowingPlayback,
                          let targetID = controller.scrollTargetLineID else {
                        return
                    }
                    let anchor: UnitPoint = targetID == LyricsReaderController.topAnchorID ? .top : .center
                    if reduceMotion {
                        proxy.scrollTo(targetID, anchor: anchor)
                    } else {
                        withAnimation(.easeInOut(duration: 0.32)) {
                            proxy.scrollTo(targetID, anchor: anchor)
                        }
                    }
                }
            }
            .id(controller.loadedScrollIdentity)

            if document.isTimed && !controller.isFollowingPlayback {
                Button {
                    controller.resumeFollowing(at: music.playbackPosition)
                } label: {
                    Label("Follow Playback", systemImage: "arrow.down.to.line")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: .capsule)
                        .overlay {
                            Capsule().strokeBorder(Color.primary.opacity(0.22), lineWidth: 1)
                        }
                }
                .buttonStyle(.plain)
                .padding(.bottom, 10)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: controller.isFollowingPlayback)
    }

    @ViewBuilder
    private func timedLineRow(line: LyricsLine, isActive: Bool, translatedText: String?) -> some View {
        if line.isInstrumentalBreak {
            HStack(spacing: 6) {
                ForEach(0..<3, id: \.self) { _ in
                    Circle()
                        .fill(Color.primary.opacity(isActive ? 0.85 : 0.28))
                        .frame(width: 6, height: 6)
                }
            }
            .padding(.vertical, 6)
            .accessibilityLabel("Instrumental break")
        } else {
            Button {
                controller.seek(to: line, music: music)
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    Text(line.text)
                        .font((compact ? Font.title3 : Font.title2).weight(isActive ? .bold : .semibold))
                        .foregroundStyle(Color.primary.opacity(isActive ? 1.0 : 0.68))
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)

                    if let translatedText, !translatedText.isEmpty {
                        Text(translatedText)
                            .font(.callout.weight(isActive ? .medium : .regular))
                            .foregroundStyle(Color.primary.opacity(isActive ? 0.84 : 0.65))
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
                .padding(.horizontal, 6)
                .background(
                    isActive ? Color.primary.opacity(0.10) : .clear,
                    in: .rect(cornerRadius: 10)
                )
                .contentShape(.rect)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isActive)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(lineAccessibilityLabel(line: line, translatedText: translatedText))
            .accessibilityHint("Seeks playback to this line")
            .accessibilityAddTraits(isActive ? [.isSelected] : [])
        }
    }

    @ViewBuilder
    private func plainLineRow(line: LyricsLine, translatedText: String?) -> some View {
        if line.isBlank {
            Spacer().frame(height: 10)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text(line.text)
                    .font((compact ? Font.body : Font.title3).weight(.medium))
                    .foregroundStyle(Color.primary.opacity(0.92))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)

                if let translatedText, !translatedText.isEmpty {
                    Text(translatedText)
                        .font(.callout)
                        .foregroundStyle(Color.primary.opacity(0.68))
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func emptyLyricsView(
        symbol: String,
        title: String,
        message: String,
        canRetry: Bool
    ) -> some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 34, weight: .regular))
                .foregroundStyle(Color.primary.opacity(0.65))
            Text(title)
                .font(.headline)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(Color.primary.opacity(0.72))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 300)
            if canRetry {
                Button("Try Again") {
                    LyricsTrackRequest(music)?.load(in: music, controller: controller, forceRefresh: true)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .padding(.top, 4)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Helpers

    private func lineAccessibilityLabel(line: LyricsLine, translatedText: String?) -> String {
        var parts = [line.text]
        if let translatedText, !translatedText.isEmpty {
            parts.append(translatedText)
        }
        if let start = line.startTimeSeconds {
            parts.append(String(localized: "at \(PlaybackTimeFormatter.spoken(start))"))
        }
        return parts.joined(separator: ", ")
    }

    private func lyricsAttribution(for document: LyricsDocument, source: LyricsLoadSource) -> String? {
        var parts: [String] = []
        if let author = document.metadata.author {
            parts.append(String(localized: "Lyrics by \(author)"))
        } else if let by = document.metadata.by {
            parts.append(String(localized: "Lyrics by \(by)"))
        }
        if source == .cache {
            parts.append(String(localized: "Saved on this device"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

@MainActor
private struct LyricsTrackRequest: Equatable {
    let queueEntryID: UUID
    let scope: LibraryScope?
    let accountGeneration: UUID
    let session: JellyfinSession?

    init?(_ music: MusicModel) {
        guard let entry = music.queue.currentEntry else { return nil }
        queueEntryID = entry.id
        scope = music.libraryScope
        accountGeneration = music.accountGeneration
        session = music.jellyfinSession
    }

    func load(in music: MusicModel, controller: LyricsReaderController, forceRefresh: Bool = false) {
        guard let entry = music.queue.currentEntry, entry.id == queueEntryID else { return }
        controller.loadLyrics(
            for: entry.song,
            queueEntryID: queueEntryID,
            session: session,
            libraryScope: scope,
            service: music.lyricsService,
            accountGeneration: accountGeneration,
            playbackPosition: { [weak music] in music?.playbackPosition ?? 0 },
            isCurrentRequest: { [weak music] in
                guard let music else { return false }
                return LyricsTrackRequest(music) == self
            },
            forceRefresh: forceRefresh
        )
    }
}

/// Resizing Now Playing swaps the two panel layouts. Keep the reader, translation
/// task and display wake request on their common parent for the whole session.
struct LyricsReaderLifecycle: ViewModifier {
    @Environment(MusicModel.self) private var music
    @Environment(\.scenePhase) private var scenePhase
    let controller: LyricsReaderController
    let isVisible: Bool
    let isCovered: Bool

    func body(content: Content) -> some View {
        let active = scenePhase == .active && !isCovered
        content
            .onChange(of: isVisible ? LyricsTrackRequest(music) : nil, initial: true) { _, request in
                controller.updateReaderLifecycle(isVisible: request != nil, isSceneActive: active)
                guard let request else { return }
                controller.loadSupportedLanguagesIfNeeded()
                request.load(in: music, controller: controller)
            }
            .onChange(of: active) { _, active in
                controller.updateReaderLifecycle(isVisible: isVisible, isSceneActive: active)
            }
            .onChange(of: isVisible ? music.playbackPosition : nil) { _, position in
                if let position { controller.updatePlaybackPosition(position) }
            }
            .onDisappear {
                controller.updateReaderLifecycle(isVisible: false, isSceneActive: false)
            }
            #if canImport(Translation)
            .translationTask(controller.translationConfiguration) { @Sendable [controller, pending = controller.pendingTranslation] session in
                guard let pending else { return }
                await Self.runAppleTranslation(using: session, pending: pending, controller: controller)
            }
            #endif
    }

    #if canImport(Translation)
    nonisolated private static func runAppleTranslation(
        using session: TranslationSession,
        pending: LyricsReaderController.PendingTranslationRequest,
        controller: LyricsReaderController
    ) async {
        guard !Task.isCancelled, await controller.isCurrentTranslation(token: pending.token, itemID: pending.itemID) else {
            return
        }

        do {
            try Task.checkCancellation()
            // The batch lets Apple identify an unspecified source from the text
            // and request any language packs it needs.
            let requests = pending.plan.entries.map { entry in
                TranslationSession.Request(sourceText: entry.text, clientIdentifier: entry.key)
            }
            let responses = try await session.translations(from: requests)
            try Task.checkCancellation()
            guard await controller.isCurrentTranslation(token: pending.token, itemID: pending.itemID) else {
                return
            }

            var translatedByKey: [String: String] = [:]
            translatedByKey.reserveCapacity(responses.count)
            var detectedSource: String?
            for response in responses {
                if let key = response.clientIdentifier {
                    translatedByKey[key] = response.targetText
                }
                if detectedSource == nil {
                    detectedSource = response.sourceLanguage.minimalIdentifier
                }
            }

            let expanded = pending.plan.expandTranslations(translatedByKey)
            await controller.applyTranslationSuccess(
                token: pending.token,
                itemID: pending.itemID,
                targetLanguageCode: pending.targetLanguage.code,
                detectedSourceCode: detectedSource ?? pending.sourceHint?.code,
                translatedLinesByID: expanded
            )
        } catch {
            // SwiftUI can replace this panel while the same reader stays open.
            guard !Task.isCancelled else { return }
            await controller.applyTranslationFailure(
                token: pending.token,
                itemID: pending.itemID,
                error: error,
                sourceHint: pending.sourceHint,
                targetLanguage: pending.targetLanguage
            )
        }
    }
    #endif
}
