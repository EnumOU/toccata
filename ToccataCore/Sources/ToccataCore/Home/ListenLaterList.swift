/// Device-local album IDs in newest-first order. Library changes only affect the visible projection.
public struct ListenLaterList: Codable, Equatable, Sendable {
    private static let storageKey = "listenLaterAlbums"

    public private(set) var albumIDs: [Album.ID] = []

    public init() {}

    public mutating func add(_ id: Album.ID) {
        guard !albumIDs.contains(id) else { return }
        albumIDs.insert(id, at: 0)
    }

    public mutating func remove(_ id: Album.ID) {
        albumIDs.removeAll { $0 == id }
    }

    public func visibleAlbums(in feed: HomeFeedSnapshot) -> [Album] {
        albumIDs.compactMap { feed.eligibleAlbumsByID[$0] }
    }

    public static func load(from storage: AccountStorageIsolator) -> Self {
        storage.loadActiveValue(Self.self, forKey: storageKey) ?? Self()
    }

    public func save(to storage: AccountStorageIsolator, token: AccountSessionToken) throws -> Bool {
        try storage.saveValue(self, forKey: Self.storageKey, token: token)
    }
}
