import CryptoKit
import Foundation
import MachO
import Security
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
import Darwin

enum PlozzObfuscatedStrings {
    private static let key: [UInt8] = [0x5A, 0x3C, 0x91, 0xE7, 0x42, 0xB8, 0x1F, 0x6D]

    // XOR("https://auth.looooown.cc.cd", key)
    private static let authBaseBytes: [UInt8] = [
        0x32, 0x48, 0xE5, 0x97, 0x31, 0x82, 0x30, 0x42,
        0x3B, 0x49, 0xE5, 0x8F, 0x6C, 0xD4, 0x70, 0x02,
        0x35, 0x53, 0xFE, 0x90, 0x2C, 0x96, 0x7C, 0x0E,
        0x74, 0x5F, 0xF5
    ]

    static let appId = "plozz"

    static var authBaseURL: String {
        decode(authBaseBytes, key: key)
    }

    static func decode(_ bytes: [UInt8], key: [UInt8]) -> String {
        guard !key.isEmpty else { return "" }
        let plain = bytes.enumerated().map { index, byte in
            byte ^ key[index % key.count]
        }
        return String(bytes: plain, encoding: .utf8) ?? ""
    }
}

struct PlozzAuthSession: Codable, Equatable, Sendable {
    let username: String
    let deviceId: String
    let appId: String
    let accessToken: String
    let refreshToken: String
    let accessExpiresAt: TimeInterval
    var lastVerifiedAt: TimeInterval
}

private struct PlozzAuthResponse: Decodable, Sendable {
    let ok: Bool?
    let username: String?
    let deviceId: String?
    let appId: String?
    let accessToken: String?
    let refreshToken: String?
    let expiresAt: TimeInterval?
    let error: String?
}

enum PlozzAuthError: Error, LocalizedError, Equatable, Sendable {
    case invalidBaseURL
    case invalidCredentials
    case rateLimited
    case deviceLimitReached
    case appNotAllowed
    case sessionRevoked
    case integrityViolation
    case serverError(String)
    case networkError(String)

    var errorDescription: String? {
        switch self {
        case .invalidBaseURL: return "认证地址无效"
        case .invalidCredentials: return "账号或密码错误"
        case .rateLimited: return "尝试次数过多，请稍后再试"
        case .deviceLimitReached: return "已绑定设备达到上限"
        case .appNotAllowed: return "该账号未授权此应用"
        case .sessionRevoked: return "会话已失效，请重新登录"
        case .integrityViolation: return "运行环境异常，已锁定"
        case .serverError(let msg): return msg
        case .networkError(let msg): return msg
        }
    }

    var isFatalAuthFailure: Bool {
        switch self {
        case .invalidCredentials, .appNotAllowed, .sessionRevoked, .integrityViolation:
            return true
        case .invalidBaseURL, .rateLimited, .deviceLimitReached, .serverError, .networkError:
            return false
        }
    }
}

enum PlozzAuthKeychain {
    private static let service = "com.thatcube.plozz.authgate"

    static func saveData(_ data: Data, key: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        let updateFields: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, updateFields as CFDictionary)
        if updateStatus == errSecSuccess { return }
        if updateStatus != errSecItemNotFound {
            throw NSError(domain: "PlozzAuthKeychain", code: Int(updateStatus))
        }
        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(attrs as CFDictionary, nil)
        if addStatus == errSecDuplicateItem {
            let retry = SecItemUpdate(query as CFDictionary, updateFields as CFDictionary)
            guard retry == errSecSuccess else {
                throw NSError(domain: "PlozzAuthKeychain", code: Int(retry))
            }
            return
        }
        guard addStatus == errSecSuccess else {
            throw NSError(domain: "PlozzAuthKeychain", code: Int(addStatus))
        }
    }

    static func loadData(key: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    static func save<T: Encodable>(_ value: T, key: String) throws {
        try saveData(try JSONEncoder().encode(value), key: key)
    }

    static func load<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let data = loadData(key: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func delete(key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        SecItemDelete(query as CFDictionary)
    }
}

enum PlozzIntegrityGuard {
    private static let suspiciousTokens: [String] = [
        "fridagadget", "frida-agent", "mobilesubstrate", "substrateinserter",
        "substitute", "ellekit", "libhooker", "sslkillswitch", "cycript"
    ]

    static func isDebuggerAttached() -> Bool {
        var info = kinfo_proc()
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0 else { return true }
        return (info.kp_proc.p_flag & P_TRACED) != 0
    }

    static func hasSuspiciousDylib() -> Bool {
        let count = _dyld_image_count()
        for index in 0..<count {
            guard let cName = _dyld_get_image_name(index) else { continue }
            let lower = String(cString: cName).lowercased()
            if suspiciousTokens.contains(where: { lower.contains($0) }) {
                return true
            }
        }
        return false
    }

    static func evaluateEnvironment() -> Bool {
        #if DEBUG || targetEnvironment(simulator)
        return true
        #else
        return !(isDebuggerAttached() || hasSuspiciousDylib())
        #endif
    }

    static func applyDebuggerProtection() {
        #if !DEBUG && !targetEnvironment(simulator)
        typealias PtraceType = @convention(c) (CInt, pid_t, UnsafeMutableRawPointer?, CInt) -> CInt
        guard let handle = dlopen(nil, RTLD_GLOBAL | RTLD_NOW),
              let sym = dlsym(handle, "ptrace") else { return }
        let fn = unsafeBitCast(sym, to: PtraceType.self)
        _ = fn(31, 0, nil, 0)
        #endif
    }
}

final class PlozzAuthClient: Sendable {
    private let baseURLString: String
    private let appId: String
    private let session: URLSession

    init(
        baseURLString: String = PlozzObfuscatedStrings.authBaseURL,
        appId: String = PlozzObfuscatedStrings.appId
    ) {
        self.baseURLString = baseURLString.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        self.appId = appId
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 15
        config.httpCookieStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: config)
    }

    func login(
        username: String,
        password: String,
        deviceId: String,
        devicePublicKeyB64: String,
        deviceName: String,
        now: Date = Date()
    ) async throws -> PlozzAuthSession {
        let payload: [String: String] = [
            "username": username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            "password": password,
            "deviceId": deviceId,
            "devicePublicKeyB64": devicePublicKeyB64,
            "deviceName": deviceName,
            "appId": appId
        ]
        let (status, parsed) = try await requestJSON(method: "POST", path: "/auth/login", body: payload)
        guard status == 200,
              let access = parsed.accessToken,
              let refresh = parsed.refreshToken,
              let exp = parsed.expiresAt,
              let user = parsed.username else {
            throw mapError(status: status, code: parsed.error)
        }
        return PlozzAuthSession(
            username: user,
            deviceId: parsed.deviceId ?? deviceId,
            appId: parsed.appId ?? appId,
            accessToken: access,
            refreshToken: refresh,
            accessExpiresAt: exp,
            lastVerifiedAt: now.timeIntervalSince1970
        )
    }

    func refresh(
        session current: PlozzAuthSession,
        timestamp: Int,
        nonce: String,
        signatureB64: String,
        now: Date = Date()
    ) async throws -> PlozzAuthSession {
        let payload: [String: String] = [
            "username": current.username,
            "deviceId": current.deviceId,
            "refreshToken": current.refreshToken,
            "timestamp": String(timestamp),
            "nonce": nonce,
            "signatureB64": signatureB64,
            "appId": appId
        ]
        // Encode timestamp as integer for strict worker validation
        var dict: [String: Any] = payload
        dict["timestamp"] = timestamp
        let bodyData = try JSONSerialization.data(withJSONObject: dict)
        let (status, parsed) = try await requestRaw(method: "POST", path: "/auth/refresh", bodyData: bodyData, bearer: nil)
        guard status == 200,
              let access = parsed.accessToken,
              let refresh = parsed.refreshToken,
              let exp = parsed.expiresAt else {
            throw mapError(status: status, code: parsed.error)
        }
        return PlozzAuthSession(
            username: parsed.username ?? current.username,
            deviceId: parsed.deviceId ?? current.deviceId,
            appId: parsed.appId ?? appId,
            accessToken: access,
            refreshToken: refresh,
            accessExpiresAt: exp,
            lastVerifiedAt: now.timeIntervalSince1970
        )
    }

    func verify(accessToken: String) async throws {
        let (status, parsed) = try await requestRaw(method: "GET", path: "/auth/verify", bodyData: nil, bearer: accessToken)
        guard status == 200, parsed.ok == true else {
            throw mapError(status: status, code: parsed.error)
        }
    }

    func logout(accessToken: String) async {
        _ = try? await requestRaw(method: "POST", path: "/auth/logout", bodyData: Data("{}".utf8), bearer: accessToken)
    }

    private func requestJSON(method: String, path: String, body: [String: String]) async throws -> (Int, PlozzAuthResponse) {
        let data = try JSONEncoder().encode(body)
        return try await requestRaw(method: method, path: path, bodyData: data, bearer: nil)
    }

    private func requestRaw(method: String, path: String, bodyData: Data?, bearer: String?) async throws -> (Int, PlozzAuthResponse) {
        guard let url = URL(string: baseURLString + path), url.scheme?.lowercased() == "https" else {
            throw PlozzAuthError.invalidBaseURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let bearer, !bearer.isEmpty {
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        }
        if let bodyData {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = bodyData
        }
        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let parsed = (try? JSONDecoder().decode(PlozzAuthResponse.self, from: data)) ?? PlozzAuthResponse(
                ok: false, username: nil, deviceId: nil, appId: nil,
                accessToken: nil, refreshToken: nil, expiresAt: nil, error: nil
            )
            return (status, parsed)
        } catch let err as PlozzAuthError {
            throw err
        } catch {
            throw PlozzAuthError.networkError("网络异常，请稍后重试")
        }
    }

    private func mapError(status: Int, code: String?) -> PlozzAuthError {
        switch (status, code) {
        case (401, "invalid_credentials"): return .invalidCredentials
        case (429, _): return .rateLimited
        case (403, "device_limit_reached"): return .deviceLimitReached
        case (403, "app_not_allowed"): return .appNotAllowed
        case (401, _): return .sessionRevoked
        default: return .serverError(code ?? "认证失败 (\(status))")
        }
    }
}

@MainActor
final class PlozzAuthStore: ObservableObject {
    private static let sessionKey = "plozz_auth_session_v1"
    private static let deviceIdKey = "plozz_auth_device_id_v1"
    private static let deviceKeyKey = "plozz_auth_device_p256_v1"

    static let offlineGraceSeconds: TimeInterval = 12 * 60 * 60
    private static let refreshLeadSeconds: TimeInterval = 2 * 60 * 60
    private static let verifyIntervalSeconds: TimeInterval = 30 * 60
    private static let maxClockRollbackSeconds: TimeInterval = 60

    @Published private(set) var session: PlozzAuthSession?
    @Published private(set) var isUnlocked: Bool = false
    @Published private(set) var isBusy: Bool = false
    @Published var errorMessage: String = ""

    private let client = PlozzAuthClient()
    private var lastRevalidateAttempt: TimeInterval = 0
    private var authGeneration: UInt64 = 0

    init() {
        self.session = PlozzAuthKeychain.load(PlozzAuthSession.self, key: Self.sessionKey)
        evaluateLocalUnlockState()
    }

    func evaluateLocalUnlockState() {
        guard PlozzIntegrityGuard.evaluateEnvironment() else {
            clearLocalSession()
            errorMessage = PlozzAuthError.integrityViolation.localizedDescription
            return
        }
        guard let saved = session else {
            isUnlocked = false
            return
        }
        let now = Date().timeIntervalSince1970
        if now < saved.lastVerifiedAt - Self.maxClockRollbackSeconds {
            isUnlocked = false
            errorMessage = "系统时间异常，请重新验证"
            return
        }
        isUnlocked = now <= max(saved.accessExpiresAt, saved.lastVerifiedAt + Self.offlineGraceSeconds)
        if !isUnlocked {
            errorMessage = "登录已过期，请重新验证"
        }
    }

    func login(username: String, password: String) async {
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUser.isEmpty, !password.isEmpty else {
            errorMessage = "请输入账号和密码"
            return
        }
        guard PlozzIntegrityGuard.evaluateEnvironment() else {
            clearLocalSession()
            errorMessage = PlozzAuthError.integrityViolation.localizedDescription
            return
        }
        authGeneration &+= 1
        let gen = authGeneration
        isBusy = true
        errorMessage = ""
        defer {
            if authGeneration == gen {
                isBusy = false
            }
        }

        do {
            let deviceId = try loadOrCreateDeviceId()
            let key = try loadOrCreateDeviceKey()
            let pubB64 = key.publicKey.x963Representation.base64EncodedString()
            #if canImport(UIKit)
            let devName = UIDevice.current.model
            #else
            let devName = "AppleDevice"
            #endif
            let created = try await client.login(
                username: trimmedUser,
                password: password,
                deviceId: deviceId,
                devicePublicKeyB64: pubB64,
                deviceName: devName
            )
            guard authGeneration == gen else {
                await client.logout(accessToken: created.accessToken)
                return
            }
            do {
                try PlozzAuthKeychain.save(created, key: Self.sessionKey)
            } catch {
                await client.logout(accessToken: created.accessToken)
                throw error
            }
            session = created
            isUnlocked = true
            errorMessage = ""
        } catch let err as PlozzAuthError {
            if authGeneration == gen {
                errorMessage = err.localizedDescription
                isUnlocked = false
            }
        } catch {
            if authGeneration == gen {
                errorMessage = error.localizedDescription
                isUnlocked = false
            }
        }
    }

    func handleBecomeActive() async {
        evaluateLocalUnlockState()
        guard let current = session else { return }
        let gen = authGeneration
        let now = Date().timeIntervalSince1970
        let clockRolledBack = now < current.lastVerifiedAt - Self.maxClockRollbackSeconds
        guard clockRolledBack || now - lastRevalidateAttempt >= 10 else { return }
        let needsRefresh = clockRolledBack || now >= current.accessExpiresAt - Self.refreshLeadSeconds
        let needsVerify = now - current.lastVerifiedAt >= Self.verifyIntervalSeconds
        guard needsRefresh || needsVerify else { return }

        lastRevalidateAttempt = now
        do {
            if needsRefresh {
                try await refreshSession(current: current, expectedGeneration: gen)
            } else {
                try await client.verify(accessToken: current.accessToken)
                guard authGeneration == gen, session == current else { return }
                var updated = current
                updated.lastVerifiedAt = Date().timeIntervalSince1970
                try PlozzAuthKeychain.save(updated, key: Self.sessionKey)
                session = updated
                isUnlocked = true
                errorMessage = ""
            }
        } catch let err as PlozzAuthError where err.isFatalAuthFailure {
            guard authGeneration == gen, session == current else { return }
            clearLocalSession()
            errorMessage = err.localizedDescription
        } catch {
            guard authGeneration == gen, session == current else { return }
            evaluateLocalUnlockState()
        }
    }

    func logout() async {
        let token = session?.accessToken
        clearLocalSession()
        errorMessage = ""
        if let token {
            await client.logout(accessToken: token)
        }
    }

    private func refreshSession(current: PlozzAuthSession, expectedGeneration: UInt64) async throws {
        let key = try loadOrCreateDeviceKey()
        let ts = Int(Date().timeIntervalSince1970)
        let nonce = try Self.randomNonce()
        let canonical = "refresh\n\(current.username)\n\(current.deviceId)\n\(ts)\n\(nonce)\n\(current.appId)"
        let sig = try key.signature(for: Data(canonical.utf8))
        let renewed = try await client.refresh(
            session: current,
            timestamp: ts,
            nonce: nonce,
            signatureB64: sig.rawRepresentation.base64EncodedString()
        )
        guard authGeneration == expectedGeneration, session == current else {
            await client.logout(accessToken: renewed.accessToken)
            return
        }
        do {
            try PlozzAuthKeychain.save(renewed, key: Self.sessionKey)
        } catch {
            await client.logout(accessToken: renewed.accessToken)
            clearLocalSession()
            throw error
        }
        session = renewed
        isUnlocked = true
        errorMessage = ""
    }

    private func clearLocalSession() {
        authGeneration &+= 1
        PlozzAuthKeychain.delete(key: Self.sessionKey)
        session = nil
        isUnlocked = false
    }

    private func loadOrCreateDeviceId() throws -> String {
        if let existing = PlozzAuthKeychain.load(String.self, key: Self.deviceIdKey), !existing.isEmpty {
            return existing
        }
        let created = "plozz-\(UUID().uuidString.lowercased())"
        try PlozzAuthKeychain.save(created, key: Self.deviceIdKey)
        return created
    }

    private func loadOrCreateDeviceKey() throws -> P256.Signing.PrivateKey {
        if let rawB64 = PlozzAuthKeychain.load(String.self, key: Self.deviceKeyKey),
           let raw = Data(base64Encoded: rawB64),
           let key = try? P256.Signing.PrivateKey(rawRepresentation: raw) {
            return key
        }
        let created = P256.Signing.PrivateKey()
        try PlozzAuthKeychain.save(created.rawRepresentation.base64EncodedString(), key: Self.deviceKeyKey)
        return created
    }

    private static func randomNonce() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw PlozzAuthError.serverError("随机数生成失败")
        }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

struct PlozzAuthLockView: View {
    @ObservedObject var authStore: PlozzAuthStore

    @State private var username = ""
    @State private var password = ""
    @FocusState private var focusedField: Field?

    private enum Field {
        case username
        case password
    }

    var body: some View {
        VStack(spacing: 22) {
            Spacer(minLength: 24)

            VStack(spacing: 10) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 46))
                    .foregroundStyle(.tint)
                Text("Plozz")
                    .font(.title2.weight(.bold))
            }

            VStack(spacing: 12) {
                TextField("账号", text: $username)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .username)
                    .onSubmit { focusedField = .password }
                    .padding(12)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                SecureField("密码", text: $password)
                    .focused($focusedField, equals: .password)
                    .onSubmit { submit() }
                    .padding(12)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .frame(maxWidth: 420)

            if !authStore.errorMessage.isEmpty {
                Text(authStore.errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }

            Button(action: submit) {
                HStack(spacing: 8) {
                    if authStore.isBusy {
                        ProgressView()
                    }
                    Text("登录")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: 320)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .disabled(authStore.isBusy || username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || password.isEmpty)

            Spacer()
        }
        .padding(.horizontal, 28)
    }

    private func submit() {
        focusedField = nil
        let u = username
        let p = password
        password = ""
        Task { @MainActor in
            await authStore.login(username: u, password: p)
        }
    }
}
