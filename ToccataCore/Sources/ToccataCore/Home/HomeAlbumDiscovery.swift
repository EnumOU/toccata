import Foundation

public enum HomeAlbumDiscoveryChoice: String, CaseIterable, Identifiable, Sendable {
    case surpriseMe, rediscover, neverPlayed, recentlyAdded, favorites

    public var id: Self { self }
}

public struct HomeAlbumDiscoveryCandidate: Equatable, Sendable {
    public let album: Album
    public let date: Date?

    init(album: Album, date: Date? = nil) {
        self.album = album
        self.date = date
    }
}

/// Shares pick history across choices so overlapping pools can also avoid repeats.
public struct HomeAlbumDiscoveryHistory: Sendable {
    private var lastPickByID: [Album.ID: Int] = [:]
    private var pickCount = 0

    public init() {}

    public mutating func record(_ albumID: Album.ID) {
        pickCount += 1
        lastPickByID[albumID] = pickCount
    }

    public mutating func pick<G: RandomNumberGenerator>(
        from candidates: [HomeAlbumDiscoveryCandidate],
        using generator: inout G
    ) -> HomeAlbumDiscoveryCandidate? {
        // Unseen albums tie for first. Once all have appeared, start with the least recent pick.
        let lastPickByID = self.lastPickByID
        guard let oldestPick = candidates.lazy.map({ lastPickByID[$0.album.id] ?? 0 }).min() else {
            return nil
        }
        let oldest = candidates.filter { (lastPickByID[$0.album.id] ?? 0) == oldestPick }
        guard let pick = oldest.randomElement(using: &generator) else { return nil }
        record(pick.album.id)
        return pick
    }
}
