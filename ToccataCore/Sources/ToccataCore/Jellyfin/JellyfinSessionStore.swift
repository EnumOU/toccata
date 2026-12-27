import Foundation
import Security

/// Persistence boundary for restorable Jellyfin authentication sessions.
///
/// Only session tokens and non-secret connection metadata are stored—never passwords.
public protocol JellyfinSessionStore: Sendable {
    func loadSession() throws -> JellyfinSession?
    func saveSession(_ session: JellyfinSession) throws
    func clearSession() throws
}

/// Keychain-backed store for a restorable `JellyfinSession`.
///
/// Requests `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` for new generic passwords.
/// On macOS we retain the existing default keychain and its access policy.
/// Serializes a private record so `JellyfinSession` itself remains non-`Codable`.
public final class KeychainJellyfinSessionStore: JellyfinSessionStore {
    public let service: String
    public let account: String
    // If Keychain is temporarily unavailable at sign-out, retry deletion on
    // the next launch before allowing any old credential to be read.
    private var pendingRemoval: String { "\(service).\(account).pendingRemoval" }

    public init(
        service: String = (Bundle.main.bundleIdentifier ?? "org.example.toccata") + ".jellyfin.session",
        account: String = "primary"
    ) {
        self.service = service
        self.account = account
    }

    public func loadSession() throws -> JellyfinSession? {
        if UserDefaults.standard.bool(forKey: pendingRemoval) {
            try clearSession()
            return nil
        }
        var query = baseQuery()
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw JellyfinClientError.keychainFailure("Keychain read failed (OSStatus \(status)).")
        }
        guard let data = item as? Data else {
            throw JellyfinClientError.keychainFailure("Saved Keychain item had an unexpected format.")
        }

        let record: StoredSessionRecord
        do {
            record = try JSONDecoder().decode(StoredSessionRecord.self, from: data)
        } catch {
            throw JellyfinClientError.keychainFailure("Saved session data could not be decoded.")
        }

        return try record.toSession()
    }

    public func saveSession(_ session: JellyfinSession) throws {
        let record = StoredSessionRecord(session: session)
        let data: Data
        do {
            data = try JSONEncoder().encode(record)
        } catch {
            throw JellyfinClientError.keychainFailure("Could not encode session for Keychain storage.")
        }

        let query = baseQuery()
        let updateAttributes: [String: Any] = [
            kSecValueData as String: data
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecSuccess {
            UserDefaults.standard.removeObject(forKey: pendingRemoval)
            return
        }
        if updateStatus != errSecItemNotFound {
            throw JellyfinClientError.keychainFailure("Keychain update failed (OSStatus \(updateStatus)).")
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        var addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecDuplicateItem {
            addStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
        }
        guard addStatus == errSecSuccess else {
            throw JellyfinClientError.keychainFailure("Keychain write failed (OSStatus \(addStatus)).")
        }
        UserDefaults.standard.removeObject(forKey: pendingRemoval)
    }

    public func clearSession() throws {
        let status = SecItemDelete(baseQuery() as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            UserDefaults.standard.set(true, forKey: pendingRemoval)
            throw JellyfinClientError.keychainFailure("Keychain delete failed (OSStatus \(status)).")
        }
        UserDefaults.standard.removeObject(forKey: pendingRemoval)
    }

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }
}

/// Deterministic in-memory mock Keychain store for unit tests and previews.
public final class InMemoryJellyfinSessionStore: JellyfinSessionStore, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: JellyfinSession?
    private var _loadCount = 0
    private var _saveCount = 0
    private var _clearCount = 0
    private var _loadError: Error?
    private var _saveError: Error?
    private var _clearError: Error?

    public init(initialSession: JellyfinSession? = nil) {
        self.stored = initialSession
    }

    public var currentSession: JellyfinSession? {
        lock.withLock { stored }
    }

    public var loadCount: Int {
        lock.withLock { _loadCount }
    }

    public var saveCount: Int {
        lock.withLock { _saveCount }
    }

    public var clearCount: Int {
        lock.withLock { _clearCount }
    }

    public func setErrors(load: Error? = nil, save: Error? = nil, clear: Error? = nil) {
        lock.withLock {
            _loadError = load
            _saveError = save
            _clearError = clear
        }
    }

    public func loadSession() throws -> JellyfinSession? {
        try lock.withLock {
            _loadCount += 1
            if let error = _loadError { throw error }
            return stored
        }
    }

    public func saveSession(_ session: JellyfinSession) throws {
        try lock.withLock {
            _saveCount += 1
            if let error = _saveError { throw error }
            stored = session
        }
    }

    public func clearSession() throws {
        try lock.withLock {
            _clearCount += 1
            if let error = _clearError { throw error }
            stored = nil
        }
    }
}

/// Private Keychain serialization record. Intentionally omits passwords and stays file-private.
private struct StoredSessionRecord: Codable {
    let schemaVersion: Int
    let serverURLString: String
    let serverID: String
    let serverName: String
    let serverVersion: String
    let userID: String
    let userName: String
    let accessToken: String
    let deviceID: String
    let deviceName: String

    init(session: JellyfinSession) {
        self.schemaVersion = 1
        self.serverURLString = session.serverAddress.baseURL.absoluteString
        self.serverID = session.serverID
        self.serverName = session.serverName
        self.serverVersion = session.serverVersion
        self.userID = session.userID
        self.userName = session.userName
        self.accessToken = session.accessToken
        self.deviceID = session.deviceID
        self.deviceName = session.deviceName
    }

    func toSession() throws -> JellyfinSession {
        guard schemaVersion == 1 else {
            throw JellyfinClientError.keychainFailure("Unsupported saved session format.")
        }
        let address = try JellyfinServerAddress(rawString: serverURLString)
        guard !serverID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !userID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !deviceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw JellyfinClientError.keychainFailure("Saved session is missing required identity fields.")
        }
        return JellyfinSession(
            serverAddress: address,
            serverID: serverID,
            serverName: serverName,
            serverVersion: serverVersion,
            userID: userID,
            userName: userName,
            accessToken: accessToken,
            deviceID: deviceID,
            deviceName: deviceName
        )
    }
}
