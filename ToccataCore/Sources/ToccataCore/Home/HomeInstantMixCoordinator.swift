import Foundation

/// Resolved playable Instant Mix queue after catalog lookup, deduplication, and eligibility filtering.
public struct InstantMixQueueResolution: Equatable, Sendable {
    public let seed: InstantMixSeed
    public let songs: [Song]
    public let serverItemCount: Int
    public let filteredOutCount: Int

    public init(seed: InstantMixSeed, songs: [Song], serverItemCount: Int, filteredOutCount: Int) {
        self.seed = seed
        self.songs = songs
        self.serverItemCount = serverItemCount
        self.filteredOutCount = filteredOutCount
    }
}

/// Pure resolver mapping server Instant Mix item IDs to eligible local `Song`s.
public enum InstantMixResolver: Sendable {
    public static func resolve(
        response: InstantMixResponse,
        songsByItemID: [String: Song],
        eligibleSongIDs: Set<Song.ID>
    ) -> InstantMixQueueResolution {
        var resolved: [Song] = []
        resolved.reserveCapacity(response.itemIDs.count)
        var seenSongIDs = Set<Song.ID>()
        var filteredOutCount = 0

        for itemID in response.itemIDs {
            guard let song = songsByItemID[itemID],
                  eligibleSongIDs.contains(song.id)
            else {
                filteredOutCount += 1
                continue
            }
            if seenSongIDs.insert(song.id).inserted {
                resolved.append(song)
            }
        }

        return InstantMixQueueResolution(
            seed: response.seed,
            songs: resolved,
            serverItemCount: response.itemIDs.count,
            filteredOutCount: filteredOutCount
        )
    }
}

/// Outcome of an Instant Mix request after stale-request and account-generation checks.
public enum HomeInstantMixOutcome: Equatable, Sendable {
    case ready(InstantMixQueueResolution)
    case empty(seed: InstantMixSeed, serverItemCount: Int)
    case stale
    case failed(String)
}

/// Coordinates Jellyfin Instant Mix requests while discarding superseded, cancelled,
/// or cross-account stale results and resolving against the latest eligible catalog.
@MainActor
public final class HomeInstantMixCoordinator {
    public struct ActiveCatalogState: Sendable {
        public let accountGeneration: UUID
        public let songsByItemID: [String: Song]
        public let eligibleSongIDs: Set<Song.ID>

        public init(
            accountGeneration: UUID,
            songsByItemID: [String: Song],
            eligibleSongIDs: Set<Song.ID>
        ) {
            self.accountGeneration = accountGeneration
            self.songsByItemID = songsByItemID
            self.eligibleSongIDs = eligibleSongIDs
        }
    }

    private var activeSequence: UInt64 = 0

    public init() {}

    /// Invalidates any in-flight Instant Mix request (for example on sign-out or account change).
    public func invalidate() {
        activeSequence &+= 1
    }

    /// Executes an Instant Mix request against `client` and resolves the response against
    /// the current catalog state, returning `.stale` if superseded, cancelled, or account-switched.
    public func fetchMix(
        client: JellyfinClient,
        session: JellyfinSession,
        seed: InstantMixSeed,
        limit: Int = 50,
        expectedGeneration: UUID,
        currentState: @MainActor () -> ActiveCatalogState
    ) async -> HomeInstantMixOutcome {
        activeSequence &+= 1
        let token = activeSequence

        do {
            let response = try await client.fetchInstantMix(
                session: session,
                seed: seed,
                limit: limit
            )

            let latest = currentState()
            guard !Task.isCancelled, token == activeSequence,
                  latest.accountGeneration == expectedGeneration else {
                return .stale
            }

            let resolution = InstantMixResolver.resolve(
                response: response,
                songsByItemID: latest.songsByItemID,
                eligibleSongIDs: latest.eligibleSongIDs
            )
            if resolution.songs.isEmpty {
                return .empty(seed: seed, serverItemCount: resolution.serverItemCount)
            }
            return .ready(resolution)
        } catch is CancellationError {
            return .stale
        } catch let error as JellyfinClientError {
            let latest = currentState()
            guard !Task.isCancelled, token == activeSequence,
                  latest.accountGeneration == expectedGeneration else {
                return .stale
            }
            return .failed(error.errorDescription ?? "Could not start Instant Mix.")
        } catch {
            let latest = currentState()
            guard !Task.isCancelled, token == activeSequence,
                  latest.accountGeneration == expectedGeneration else {
                return .stale
            }
            return .failed("Could not start Instant Mix. Check your Jellyfin connection and try again.")
        }
    }
}
