import Foundation

/// Coordinates Jellyfin lyrics fetching, account-scoped offline disk caching, offline fallback,
/// prefetching, and sign-out purging.
public final class LyricsService: Sendable {
    public let client: JellyfinClient
    public let store: OfflineLyricsStore

    /// Default duration to treat a cached `.missing` response as fresh before re-querying online.
    public static let defaultMissingCacheTTL: TimeInterval = 60 * 60

    public init(
        client: JellyfinClient = JellyfinClient(),
        store: OfflineLyricsStore = OfflineLyricsStore()
    ) {
        self.client = client
        self.store = store
    }

    // MARK: - Single Track Load

    /// Loads lyrics for a Jellyfin audio item using `policy`.
    ///
    /// - Offline (`session == nil` or `policy == .cacheOnly`): consults only `store` under `scope`.
    /// - Online `.cacheFirst`: returns cached available lyrics immediately; re-queries remote on cache miss
    ///   or when a cached `.missing` record is older than `missingCacheTTL`.
    /// - Online `.refreshRemote`: queries Jellyfin; if a transient network/server error occurs and cached
    ///   available lyrics already exist, falls back to the cached copy instead of failing.
    /// - Cooperative cancellation: checks cancellation before and after network/store boundaries and
    ///   never persists a cancelled request as missing.
    public func loadLyrics(
        itemID: String,
        scope: AccountScope,
        session: JellyfinSession?,
        policy: LyricsCachePolicy = .cacheFirst,
        missingCacheTTL: TimeInterval = LyricsService.defaultMissingCacheTTL,
        now: Date = Date()
    ) async throws -> LyricsLoadResult {
        let normalizedID = try LyricsItemIDValidator.validatedItemID(itemID)
        try Task.checkCancellation()

        let (cached, generation) = await store.lookupWithGeneration(itemID: normalizedID, scope: scope)
        try Task.checkCancellation()

        if policy == .cacheOnly || session == nil {
            switch cached?.status {
            case let .available(document):
                return .available(document, source: .cache)
            case .missing:
                return .missing(source: .cache)
            case nil:
                return .unavailableOffline
            }
        }

        guard let session else {
            return .unavailableOffline
        }

        // Guard against mismatched session/scope callers.
        guard AccountScope(session: session) == scope else {
            throw JellyfinClientError.invalidCredentials
        }

        if policy == .cacheFirst, let cached {
            switch cached.status {
            case let .available(document):
                return .available(document, source: .cache)
            case .missing:
                if now.timeIntervalSince(cached.cachedAt) < missingCacheTTL {
                    return .missing(source: .cache)
                }
            }
        }

        do {
            let fetched = try await client.fetchLyrics(session: session, itemID: normalizedID)
            try Task.checkCancellation()

            let status: CachedLyricsStatus
            let result: LyricsLoadResult
            switch fetched {
            case let .available(document):
                status = .available(document)
                result = .available(document, source: .remote)
            case .missing:
                status = .missing
                result = .missing(source: .remote)
            }
            let record = CachedLyricsRecord(itemID: normalizedID, status: status, cachedAt: now)
            // A disk error need not prevent reading a successful server response.
            let written = try? await store.store(record, scope: scope, expectedGeneration: generation)
            try Task.checkCancellation()
            guard written != false else { throw CancellationError() }
            return result
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as JellyfinClientError where error == .invalidCredentials || error == .crossOriginRedirectBlocked {
            throw error
        } catch {
            try Task.checkCancellation()
            guard await store.generation(for: scope) == generation else { throw CancellationError() }
            try Task.checkCancellation()
            // Transient server/network failure: fall back to cached available lyrics if present.
            if case let .available(document)? = cached?.status {
                return .available(document, source: .cache)
            }
            throw error
        }
    }

    // MARK: - Batch Prefetch (Downloads / Queue Integration)

    /// Prefetches and caches lyrics for multiple Jellyfin item IDs under `session`'s account scope.
    ///
    /// Intended for parent/app integration after downloads finish or for upcoming queued tracks.
    /// The default fills gaps only. Recheck missing lyrics when the listener opens
    /// that track, without refreshing an entire downloaded library every hour.
    @discardableResult
    public func prefetchLyrics(
        itemIDs: [String],
        session: JellyfinSession,
        maxConcurrency: Int = 3,
        missingCacheTTL: TimeInterval = .infinity,
        now: Date = Date()
    ) async -> LyricsPrefetchReport {
        let scope = AccountScope(session: session)
        let concurrencyLimit = max(1, min(maxConcurrency, 8))

        // Deduplicate & validate IDs in input order.
        var seen = Set<String>()
        var targets: [String] = []
        targets.reserveCapacity(itemIDs.count)
        for raw in itemIDs {
            guard let clean = try? LyricsItemIDValidator.validatedItemID(raw),
                  seen.insert(clean).inserted else {
                continue
            }
            targets.append(clean)
        }
        guard !targets.isEmpty else { return .empty }

        let generation = await store.generation(for: scope)

        enum ItemOutcome: Sendable {
            case fetched
            case missing
            case skippedCached
            case failed
            case cancelled
        }

        var fetched = 0
        var missing = 0
        var skippedCached = 0
        var failed = 0

        await withTaskGroup(of: ItemOutcome.self) { group in
            var nextIndex = 0

            func enqueueNext() {
                guard nextIndex < targets.count, !Task.isCancelled else { return }
                let itemID = targets[nextIndex]
                nextIndex += 1
                let service = self
                group.addTask {
                    if Task.isCancelled { return .cancelled }
                    let (cached, currentGeneration) = await service.store.lookupWithGeneration(itemID: itemID, scope: scope)
                    guard currentGeneration == generation, !Task.isCancelled else { return .cancelled }
                    if let cached {
                        switch cached.status {
                        case .available:
                            return .skippedCached
                        case .missing:
                            if now.timeIntervalSince(cached.cachedAt) < missingCacheTTL {
                                return .skippedCached
                            }
                        }
                    }
                    if Task.isCancelled { return .cancelled }
                    do {
                        let result = try await service.client.fetchLyrics(session: session, itemID: itemID)
                        let status: CachedLyricsStatus
                        let outcome: ItemOutcome
                        switch result {
                        case let .available(document):
                            status = .available(document)
                            outcome = .fetched
                        case .missing:
                            status = .missing
                            outcome = .missing
                        }
                        let record = CachedLyricsRecord(itemID: itemID, status: status, cachedAt: now)
                        let written = try await service.store.storePrefetched(
                            record, scope: scope, generation: generation, replacing: cached
                        )
                        return written ? outcome : .skippedCached
                    } catch is CancellationError {
                        return .cancelled
                    } catch {
                        return .failed
                    }
                }
            }

            for _ in 0..<min(concurrencyLimit, targets.count) {
                enqueueNext()
            }

            for await outcome in group {
                switch outcome {
                case .fetched: fetched += 1
                case .missing: missing += 1
                case .skippedCached: skippedCached += 1
                case .failed: failed += 1
                case .cancelled: break
                }
                enqueueNext()
            }
        }

        return LyricsPrefetchReport(
            fetched: fetched,
            missing: missing,
            skippedCached: skippedCached,
            failed: failed
        )
    }

    // MARK: - Account Purge & Diagnostics

    public func purge(scope: AccountScope) async throws {
        try await store.purge(scope: scope)
    }

    public func purge(scope: LibraryScope) async throws {
        try await store.purge(scope: scope)
    }

    public func stats(for scope: AccountScope) async -> OfflineLyricsStats {
        await store.stats(for: scope)
    }
}
