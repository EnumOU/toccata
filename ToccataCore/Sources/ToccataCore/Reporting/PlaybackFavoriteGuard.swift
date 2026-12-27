import Foundation

/// Jellyfin can save the favorite flag it cached at playback start on each
/// progress and stop (jellyfin/jellyfin#14981). Protect only edits confirmed
/// during the affected play. The audio engine never waits for this work.
actor PlaybackFavoriteGuard {
    private struct Track: Hashable {
        let scope: AccountScope
        let deviceID: String
        let itemID: String

        init(_ session: JellyfinSession, _ itemID: String) {
            scope = AccountScope(session: session)
            deviceID = session.deviceID
            self.itemID = itemID
        }
    }

    private struct Playback {
        let track: Track
        let playSessionID: String
        var confirmedFavorite: Bool?
    }

    // The client has one reporting queue. A new play never inherits an edit
    // from a previous occurrence, including Repeat One.
    private var playback: Playback?
    private var waiters: [Track: [CheckedContinuation<Void, Never>]] = [:]

    // An actor alone would allow an inverse edit during the HTTP awaits.
    private func acquire(_ track: Track) async {
        if waiters[track] == nil {
            waiters[track] = []
        } else {
            await withCheckedContinuation { waiters[track, default: []].append($0) }
        }
    }

    private func release(_ track: Track) {
        if let next = waiters[track]?.first {
            waiters[track]?.removeFirst()
            next.resume()
        } else {
            waiters[track] = nil
        }
    }

    func change(
        session: JellyfinSession, itemID: String, requested: Bool, send: @Sendable () async throws -> Bool
    ) async throws -> Bool {
        let track = Track(session, itemID)
        await acquire(track)
        defer { release(track) }
        let confirmed = try await send()
        if playback?.track == track {
            playback?.confirmedFavorite = confirmed == requested ? confirmed : nil
        }
        return confirmed
    }

    enum Event { case start, progress, stop }

    func report(
        _ event: Event, client: JellyfinClient, session: JellyfinSession,
        itemID: String, playSessionID: String, send: @Sendable () async throws -> Void
    ) async throws {
        let track = Track(session, itemID)
        await acquire(track)
        defer { release(track) }

        try Task.checkCancellation()
        if event == .start {
            playback = nil
            try await send()
            playback = Playback(track: track, playSessionID: playSessionID)
            return
        }
        func isCurrent() -> Bool {
            playback?.track == track && playback?.playSessionID == playSessionID
        }
        guard isCurrent() else { return try await send() }
        defer {
            if event == .stop, isCurrent() { playback = nil }
        }
        guard let confirmed = playback?.confirmedFavorite else { return try await send() }

        // Avoid replaying an old edit over a change already visible from
        // another client. Failed reads must never suppress playback reports.
        let before = try? await client.readPlaybackFavorite(session: session, itemID: itemID)
        if let before, before != confirmed, isCurrent() { playback?.confirmedFavorite = nil }
        try await send()
        guard before == confirmed, isCurrent(), !Task.isCancelled,
              let after = try? await client.readPlaybackFavorite(session: session, itemID: itemID),
              after != confirmed, isCurrent() else { return }

        // Only repair a proven reversal. Never repeat the playback request
        // or rewrite play counts, timestamps, or other user data.
        _ = try? await client.writeFavorite(session: session, itemID: itemID, isFavorite: confirmed, timeout: 2)
    }
}
