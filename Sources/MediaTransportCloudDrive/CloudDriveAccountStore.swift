import Foundation
import Security

/// Thread-safe box wrapping `UserDefaults` for Swift 6 strict concurrency.
private final class SendableUserDefaultsBox: @unchecked Sendable {
    let defaults: UserDefaults
    init(_ defaults: UserDefaults) {
        self.defaults = defaults
    }
}

/// Persists connected cloud drive account metadata and stores OAuth tokens in Keychain.
///
/// Keychain writes are atomic (`SecItemUpdate` with `SecItemAdd` fallback) and ordered BEFORE
/// metadata persistence so a Keychain error never leaves orphaned accounts or destroys existing tokens.
public actor CloudDriveAccountStore {
    public static let shared = CloudDriveAccountStore()

    private let defaultsBox: SendableUserDefaultsBox
    private let accountsKey = "plozz.clouddrive.accounts.v1"
    private let keychainService = "com.thatcube.plozz.clouddrive.tokens"

    public init(defaults: UserDefaults = .standard) {
        self.defaultsBox = SendableUserDefaultsBox(defaults)
    }

    public func accounts() -> [CloudDriveAccount] {
        guard let data = defaultsBox.defaults.data(forKey: accountsKey),
              let decoded = try? JSONDecoder().decode([CloudDriveAccount].self, from: data) else {
            return []
        }
        return decoded
    }

    public func account(id: String) -> CloudDriveAccount? {
        accounts().first { $0.id == id }
    }

    public func save(account: CloudDriveAccount, tokens: CloudDriveTokens) throws {
        var all = accounts()
        if let idx = all.firstIndex(where: { $0.id == account.id }) {
            all[idx] = account
        } else {
            all.append(account)
        }
        // Encode metadata before mutating Keychain so encoding failures leave state untouched.
        let encoded = try JSONEncoder().encode(all)
        // Persist tokens atomically FIRST so Keychain failures never leave an orphaned account in UserDefaults.
        try saveTokens(tokens, for: account.id)
        defaultsBox.defaults.set(encoded, forKey: accountsKey)
    }

    public func updateAccount(_ account: CloudDriveAccount) throws {
        var all = accounts()
        guard let idx = all.firstIndex(where: { $0.id == account.id }) else {
            return
        }
        all[idx] = account
        let encoded = try JSONEncoder().encode(all)
        defaultsBox.defaults.set(encoded, forKey: accountsKey)
    }

    public func removeAccount(id: String) {
        var all = accounts()
        all.removeAll { $0.id == id }
        if let encoded = try? JSONEncoder().encode(all) {
            defaultsBox.defaults.set(encoded, forKey: accountsKey)
        }
        deleteTokens(for: id)
    }

    public func tokens(for accountID: String) -> CloudDriveTokens? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: accountID,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return try? JSONDecoder().decode(CloudDriveTokens.self, from: data)
    }

    public func saveTokens(_ tokens: CloudDriveTokens, for accountID: String) throws {
        let data = try JSONEncoder().encode(tokens)
        try writeKeychainTokenData(data, for: accountID)
    }

    /// Saves refreshed tokens ONLY if `accountID` is still registered, preventing a concurrent
    /// OAuth refresh from resurrecting Keychain credentials after the user deleted the account.
    @discardableResult
    public func saveTokensIfAccountExists(_ tokens: CloudDriveTokens, for accountID: String) throws -> Bool {
        guard account(id: accountID) != nil else {
            return false
        }
        try saveTokens(tokens, for: accountID)
        return true
    }

    private func writeKeychainTokenData(_ data: Data, for accountID: String) throws {
        let matchQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: accountID
        ]
        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        // Atomic update preserves existing token on failure instead of deleting first.
        let updateStatus = SecItemUpdate(matchQuery as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = matchQuery
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(addStatus))
            }
            return
        }
        throw NSError(domain: NSOSStatusErrorDomain, code: Int(updateStatus))
    }

    private func deleteTokens(for accountID: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: accountID
        ]
        SecItemDelete(query as CFDictionary)
    }
}
