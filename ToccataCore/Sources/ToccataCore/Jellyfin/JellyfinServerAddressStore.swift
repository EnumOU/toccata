import Foundation

/// Persistence interface for scoped primary/alternate Jellyfin server addresses.
/// Implementations must store only non-credential server address metadata (never tokens or passwords).
public protocol JellyfinServerAddressStoring: Sendable {
    func configuration(for scope: JellyfinAccountScope) -> JellyfinServerAddressConfiguration?
    func save(_ configuration: JellyfinServerAddressConfiguration) throws
    func removeConfiguration(for scope: JellyfinAccountScope)
    func removeAllConfigurations()
    func allScopes() -> [JellyfinAccountScope]
}

private struct StoredServerAddressRecord: Codable, Sendable {
    let serverID: String
    let userID: String
    let primaryURL: String
    let alternateURL: String?
    let activeSlot: JellyfinAddressSlot
}

/// `UserDefaults`-backed scoped address store.
/// Persists only `(serverID, userID)`, normalized primary/alternate URLs, and active slot.
/// Credentials are never accepted or stored here.
public final class UserDefaultsJellyfinServerAddressStore: JellyfinServerAddressStoring, @unchecked Sendable {
    public static let defaultStorageKey = "app.toccata.jellyfin.serverAddresses.v1"
    public static let shared = UserDefaultsJellyfinServerAddressStore()

    private let defaults: UserDefaults
    private let storageKey: String
    private let lock = NSLock()

    public init(
        userDefaults: UserDefaults = .standard,
        storageKey: String = UserDefaultsJellyfinServerAddressStore.defaultStorageKey
    ) {
        self.defaults = userDefaults
        self.storageKey = storageKey
    }

    public func configuration(for scope: JellyfinAccountScope) -> JellyfinServerAddressConfiguration? {
        guard scope.isValid else { return nil }
        return lock.withLock {
            let records = loadRecordsLocked()
            guard let record = records[scope.storageKey] else { return nil }
            return decodeConfiguration(from: record)
        }
    }

    public func save(_ configuration: JellyfinServerAddressConfiguration) throws {
        guard configuration.scope.isValid else {
            throw JellyfinAddressSwitchError.missingExpectedServerIdentity
        }
        // Re-validate stored URLs through JellyfinServerAddress to guarantee credentials cannot be persisted.
        let validatedPrimary = try JellyfinServerAddress(rawString: configuration.primary.displayString)
        let validatedAlternate = try configuration.alternate.map {
            try JellyfinServerAddress(rawString: $0.displayString)
        }

        let record = StoredServerAddressRecord(
            serverID: configuration.scope.serverID,
            userID: configuration.scope.userID,
            primaryURL: validatedPrimary.displayString,
            alternateURL: validatedAlternate?.displayString,
            activeSlot: validatedAlternate != nil ? configuration.activeSlot : .primary
        )

        try lock.withLock {
            var records = loadRecordsLocked()
            records[configuration.scope.storageKey] = record
            try persistRecordsLocked(records)
        }
    }

    public func removeConfiguration(for scope: JellyfinAccountScope) {
        guard scope.isValid else { return }
        lock.withLock {
            var records = loadRecordsLocked()
            guard records.removeValue(forKey: scope.storageKey) != nil else { return }
            if records.isEmpty {
                defaults.removeObject(forKey: storageKey)
            } else {
                try? persistRecordsLocked(records)
            }
        }
    }

    public func removeAllConfigurations() {
        lock.withLock {
            defaults.removeObject(forKey: storageKey)
        }
    }

    public func allScopes() -> [JellyfinAccountScope] {
        lock.withLock {
            loadRecordsLocked().values.compactMap { record in
                let scope = JellyfinAccountScope(serverID: record.serverID, userID: record.userID)
                return scope.isValid ? scope : nil
            }
        }
    }

    private func loadRecordsLocked() -> [String: StoredServerAddressRecord] {
        guard let data = defaults.data(forKey: storageKey) else { return [:] }
        return (try? JSONDecoder().decode([String: StoredServerAddressRecord].self, from: data)) ?? [:]
    }

    private func persistRecordsLocked(_ records: [String: StoredServerAddressRecord]) throws {
        let data = try JSONEncoder().encode(records)
        defaults.set(data, forKey: storageKey)
    }

    private func decodeConfiguration(from record: StoredServerAddressRecord) -> JellyfinServerAddressConfiguration? {
        let scope = JellyfinAccountScope(serverID: record.serverID, userID: record.userID)
        guard scope.isValid,
              let primary = try? JellyfinServerAddress(rawString: record.primaryURL) else {
            return nil
        }
        let alternate: JellyfinServerAddress?
        if let rawAlternate = record.alternateURL {
            guard let parsedAlternate = try? JellyfinServerAddress(rawString: rawAlternate),
                  !parsedAlternate.isEquivalent(to: primary) else {
                return JellyfinServerAddressConfiguration(
                    scope: scope,
                    primary: primary,
                    alternate: nil,
                    activeSlot: .primary
                )
            }
            alternate = parsedAlternate
        } else {
            alternate = nil
        }
        return JellyfinServerAddressConfiguration(
            scope: scope,
            primary: primary,
            alternate: alternate,
            activeSlot: alternate != nil ? record.activeSlot : .primary
        )
    }
}

/// In-memory scoped address store for isolated tests and SwiftUI previews.
public final class InMemoryJellyfinServerAddressStore: JellyfinServerAddressStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [String: JellyfinServerAddressConfiguration] = [:]

    public init(initial: [JellyfinServerAddressConfiguration] = []) {
        for config in initial where config.scope.isValid {
            records[config.scope.storageKey] = config
        }
    }

    public func configuration(for scope: JellyfinAccountScope) -> JellyfinServerAddressConfiguration? {
        guard scope.isValid else { return nil }
        return lock.withLock { records[scope.storageKey] }
    }

    public func save(_ configuration: JellyfinServerAddressConfiguration) throws {
        guard configuration.scope.isValid else {
            throw JellyfinAddressSwitchError.missingExpectedServerIdentity
        }
        lock.withLock {
            records[configuration.scope.storageKey] = configuration
        }
    }

    public func removeConfiguration(for scope: JellyfinAccountScope) {
        guard scope.isValid else { return }
        lock.withLock {
            _ = records.removeValue(forKey: scope.storageKey)
        }
    }

    public func removeAllConfigurations() {
        lock.withLock {
            records.removeAll()
        }
    }

    public func allScopes() -> [JellyfinAccountScope] {
        lock.withLock {
            records.values.map(\.scope)
        }
    }
}
