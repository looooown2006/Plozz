import Foundation
import Security
import MediaTransportCore

/// Thread-safe box wrapping `UserDefaults` for Swift 6 strict concurrency.
private final class SendableUserDefaultsBox: @unchecked Sendable {
    let defaults: UserDefaults
    init(_ defaults: UserDefaults) {
        self.defaults = defaults
    }
}

public protocol CloudDriveTokenStorage: Sendable {
    func readTokenData(for accountID: String) -> Data?
    func writeTokenData(_ data: Data, for accountID: String) throws
    func deleteTokenData(for accountID: String)
}

public struct KeychainCloudDriveTokenStorage: CloudDriveTokenStorage {
    private let service: String

    public init(service: String = "com.thatcube.plozz.clouddrive.tokens") {
        self.service = service
    }

    public func readTokenData(for accountID: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountID,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return data
    }

    public func writeTokenData(_ data: Data, for accountID: String) throws {
        let matchQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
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

    public func deleteTokenData(for accountID: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountID
        ]
        SecItemDelete(query as CFDictionary)
    }
}

public final class InMemoryCloudDriveTokenStorage: CloudDriveTokenStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]

    public init() {}

    public func readTokenData(for accountID: String) -> Data? { lock.withLock { storage[accountID] } }
    public func writeTokenData(_ data: Data, for accountID: String) throws { lock.withLock { storage[accountID] = data } }
    public func deleteTokenData(for accountID: String) { lock.withLock { storage.removeValue(forKey: accountID) } }
}

/// Persists connected cloud drive account metadata and stores OAuth/Cookie tokens in Keychain.
///
/// Keychain writes are atomic (`SecItemUpdate` with `SecItemAdd` fallback) and ordered BEFORE
/// metadata persistence so a Keychain error never leaves orphaned accounts or destroys existing tokens.
public actor CloudDriveAccountStore {
    public static let shared = CloudDriveAccountStore()

    private let defaultsBox: SendableUserDefaultsBox
    private let tokenStorage: any CloudDriveTokenStorage
    private let accountsKey = "plozz.clouddrive.accounts.v1"
    private let activeAccountsKey = "plozz.clouddrive.active_accounts.v1"

    public init(defaults: UserDefaults = .standard, tokenStorage: any CloudDriveTokenStorage = KeychainCloudDriveTokenStorage()) {
        self.defaultsBox = SendableUserDefaultsBox(defaults)
        self.tokenStorage = tokenStorage
    }

    /// Saves an authenticated account while replacing stale duplicates for the same provider/user.
    public func saveDeduplicated(account: CloudDriveAccount, tokens: CloudDriveTokens) throws {
        let existing = accounts(for: account.provider)
        let matching = existing.first { candidate in
            if let remoteName = account.userName, !remoteName.isEmpty, candidate.userName == remoteName {
                return true
            }
            return candidate.userName == nil && candidate.displayName == account.displayName
        }
        let targetAccount: CloudDriveAccount
        if let matching {
            targetAccount = CloudDriveAccount(
                id: matching.id,
                provider: account.provider,
                displayName: account.displayName,
                userName: account.userName ?? matching.userName,
                rootPath: account.rootPath,
                customClientID: account.customClientID ?? matching.customClientID,
                createdAt: matching.createdAt
            )
        } else {
            targetAccount = account
        }

        try save(account: targetAccount, tokens: tokens)

        // Remove only same-user duplicates or accounts that have no usable credentials.
        let remoteUserName = account.userName.flatMap { $0.isEmpty ? nil : $0 }
        let updatedAccounts = accounts(for: account.provider)
        for candidate in updatedAccounts where candidate.id != targetAccount.id {
            let candidateTokens = self.tokens(for: candidate.id)
            let isSameUser = remoteUserName.map { candidate.userName == $0 } ?? false
            let isSameLegacyUser = candidate.userName == nil && candidate.displayName == account.displayName
            let hasNoUsableCreds = candidateTokens == nil
                || ((candidateTokens?.cookieHeaderValue?.isEmpty ?? true)
                    && (candidateTokens?.refreshToken?.isEmpty ?? true)
                    && (candidateTokens?.accessToken.isEmpty ?? true))
            if isSameUser || isSameLegacyUser || hasNoUsableCreds {
                removeAccount(id: candidate.id)
            }
        }
        _ = setActiveAccount(id: targetAccount.id, for: targetAccount.provider)
    }

    public func accounts() -> [CloudDriveAccount] {
        guard let data = defaultsBox.defaults.data(forKey: accountsKey),
              let decoded = try? JSONDecoder().decode([CloudDriveAccount].self, from: data) else {
            return []
        }
        return decoded
    }

    /// Returns all connected accounts filtered for a specific cloud provider.
    public func accounts(for provider: CloudDriveProvider) -> [CloudDriveAccount] {
        accounts().filter { $0.provider == provider }
    }

    /// Groups all connected accounts by provider for multi-account UI switchers.
    public func accountsGroupedByProvider() -> [CloudDriveProvider: [CloudDriveAccount]] {
        Dictionary(grouping: accounts(), by: \.provider)
    }

    public func account(id: String) -> CloudDriveAccount? {
        accounts().first { $0.id == id }
    }

    public func save(account: CloudDriveAccount, tokens: CloudDriveTokens) throws {
        guard !account.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NSError(domain: "CloudDriveAccountStore", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "account ID must not be empty"
            ])
        }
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

        // Auto-select as active account for its provider if none is selected yet.
        var activeMap = loadActiveAccountMap()
        if activeMap[account.provider.rawValue] == nil {
            activeMap[account.provider.rawValue] = account.id
            saveActiveAccountMap(activeMap)
        }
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
        let removedProvider = all.first(where: { $0.id == id })?.provider
        all.removeAll { $0.id == id }
        if let encoded = try? JSONEncoder().encode(all) {
            defaultsBox.defaults.set(encoded, forKey: accountsKey)
        }
        tokenStorage.deleteTokenData(for: id)

        if let provider = removedProvider {
            var activeMap = loadActiveAccountMap()
            if activeMap[provider.rawValue] == id {
                activeMap[provider.rawValue] = all.first(where: { $0.provider == provider })?.id
                saveActiveAccountMap(activeMap)
            }
        }
        postAccountsDidChange()
    }

    public func tokens(for accountID: String) -> CloudDriveTokens? {
        guard let data = tokenStorage.readTokenData(for: accountID) else { return nil }
        return try? JSONDecoder().decode(CloudDriveTokens.self, from: data)
    }

    public func saveTokens(_ tokens: CloudDriveTokens, for accountID: String) throws {
        let data = try JSONEncoder().encode(tokens)
        try tokenStorage.writeTokenData(data, for: accountID)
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

    /// Atomically merges rotated cookie key-value pairs into an existing account's tokens without suspension races.
    @discardableResult
    public func mergeCookieUpdates(
        _ updated: [String: String],
        forAccountID accountID: String,
        requiredProvider: CloudDriveProvider? = nil
    ) -> Bool {
        guard !updated.isEmpty,
              !accountID.isEmpty,
              let account = account(id: accountID),
              requiredProvider == nil || account.provider == requiredProvider,
              let current = tokens(for: accountID) else {
            return false
        }
        let existingHeader = current.cookieHeaderValue
            ?? (current.accessToken.contains("=") ? current.accessToken : "")
        var merged = CloudDriveCookieAuthHelper.parseCookieDictionary(existingHeader)
        var changed = false
        for (key, value) in updated where !value.isEmpty {
            if merged[key] != value {
                merged[key] = value
                changed = true
            }
        }
        guard changed else { return false }
        let nextHeader = merged.keys.sorted().map { "\($0)=\(merged[$0] ?? "")" }.joined(separator: "; ")
        let nextTokens = CloudDriveCookieAuthHelper.buildCookieTokens(
            provider: account.provider,
            cookieString: nextHeader,
            expiresAt: current.expiresAt,
            additionalHeaders: current.extraHeaders
        )
        return (try? saveTokensIfAccountExists(nextTokens, for: accountID)) ?? false
    }

    // MARK: - Multi-Account Active Selection (N005)

    /// Returns the currently active account ID for `provider`, falling back to the first connected account.
    public func activeAccount(for provider: CloudDriveProvider) -> CloudDriveAccount? {
        let providerAccounts = accounts(for: provider)
        guard !providerAccounts.isEmpty else { return nil }
        let activeMap = loadActiveAccountMap()
        if let preferredID = activeMap[provider.rawValue],
           let found = providerAccounts.first(where: { $0.id == preferredID }) {
            return found
        }
        return providerAccounts.first
    }

    /// Switches the active account for `provider` to `accountID`.
    @discardableResult
    public func setActiveAccount(id accountID: String, for provider: CloudDriveProvider) -> CloudDriveAccount? {
        guard let target = accounts(for: provider).first(where: { $0.id == accountID }) else {
            return nil
        }
        var activeMap = loadActiveAccountMap()
        activeMap[provider.rawValue] = accountID
        saveActiveAccountMap(activeMap)
        postAccountsDidChange()
        return target
    }

    private func postAccountsDidChange() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .plozzCloudAccountsDidChange, object: nil)
        }
    }

    /// Cycles to the next connected account for `provider` (useful for quick toolbar switching).
    @discardableResult
    public func cycleActiveAccount(for provider: CloudDriveProvider) -> CloudDriveAccount? {
        let list = accounts(for: provider)
        guard !list.isEmpty else { return nil }
        let current = activeAccount(for: provider)
        guard let current, let idx = list.firstIndex(where: { $0.id == current.id }) else {
            let first = list[0]
            _ = setActiveAccount(id: first.id, for: provider)
            return first
        }
        let next = list[(idx + 1) % list.count]
        _ = setActiveAccount(id: next.id, for: provider)
        return next
    }

    private func loadActiveAccountMap() -> [String: String] {
        (defaultsBox.defaults.dictionary(forKey: activeAccountsKey) as? [String: String]) ?? [:]
    }

    private func saveActiveAccountMap(_ map: [String: String]) {
        defaultsBox.defaults.set(map, forKey: activeAccountsKey)
    }

}

/// High-level multi-account switcher & health-aware account selector across all 7 cloud providers (N005).
public actor CloudDriveMultiAccountSwitcher {
    public static let shared = CloudDriveMultiAccountSwitcher()

    private let accountStore: CloudDriveAccountStore

    public init(accountStore: CloudDriveAccountStore = .shared) {
        self.accountStore = accountStore
    }

    /// Returns the active account for `provider`, automatically failing over to a healthy account with valid tokens if needed.
    public func activeHealthyAccount(for provider: CloudDriveProvider) async -> CloudDriveAccount? {
        let candidates = await accountStore.accounts(for: provider)
        guard !candidates.isEmpty else { return nil }

        if let preferred = await accountStore.activeAccount(for: provider) {
            let tokens = await accountStore.tokens(for: preferred.id)
            let health = StorageDiagnosticsService.evaluateTokenHealth(tokens).status
            if health == .valid || health == .expiringSoon || health == .expiredRefreshable {
                return preferred
            }
        }

        for candidate in candidates {
            let tokens = await accountStore.tokens(for: candidate.id)
            let health = StorageDiagnosticsService.evaluateTokenHealth(tokens).status
            if health == .valid || health == .expiringSoon || health == .expiredRefreshable {
                _ = await accountStore.setActiveAccount(id: candidate.id, for: provider)
                return candidate
            }
        }
        return await accountStore.activeAccount(for: provider)
    }

    @discardableResult
    public func switchAccount(to accountID: String, for provider: CloudDriveProvider) async -> CloudDriveAccount? {
        await accountStore.setActiveAccount(id: accountID, for: provider)
    }

    @discardableResult
    public func switchToNextAccount(for provider: CloudDriveProvider) async -> CloudDriveAccount? {
        await accountStore.cycleActiveAccount(for: provider)
    }

    public func allAccountsByProvider() async -> [CloudDriveProvider: [CloudDriveAccount]] {
        await accountStore.accountsGroupedByProvider()
    }
}
