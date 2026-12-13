import Foundation
import SwiftUI
import CryptoKit
#if canImport(LocalAuthentication) && !os(tvOS)
import LocalAuthentication
#endif

/// Delay before locking after app moves to background (N13).
public enum PrivacyLockDelay: Int, Codable, CaseIterable, Identifiable, Sendable {
    case immediate = 0
    case seconds30 = 30
    case minutes1 = 60
    case minutes5 = 300
    case minutes15 = 900

    public var id: Int { rawValue }

    public var displayName: String {
        switch self {
        case .immediate: return "立即锁定"
        case .seconds30: return "30 秒后"
        case .minutes1: return "1 分钟后"
        case .minutes5: return "5 分钟后"
        case .minutes15: return "15 分钟后"
        }
    }
}

public enum BiometricKind: String, Sendable {
    case faceID
    case touchID
    case opticID
    case none

    public var displayName: String {
        switch self {
        case .faceID: return "面容 ID"
        case .touchID: return "触控 ID"
        case .opticID: return "视控 ID"
        case .none: return "生物识别"
        }
    }

    public var systemImage: String {
        switch self {
        case .faceID: return "faceid"
        case .touchID: return "touchid"
        case .opticID: return "opticid"
        case .none: return "lock.shield"
        }
    }
}

public struct PrivacyLockConfiguration: Codable, Equatable, Sendable {
    public var isEnabled: Bool = false
    public var useBiometrics: Bool = true
    public var lockDelay: PrivacyLockDelay = .immediate
    public var hidePrivateVault: Bool = false
    public var pinSalt: String? = nil
    public var pinHash: String? = nil

    public init() {}
}

/// Manages biometric/PIN privacy lock, failed-attempt lockout backoff (B085),
/// background auto-lock delay, and private vault visibility (N13 / P077).
@MainActor
public final class PrivacyLockManager: ObservableObject {
    public static let shared = PrivacyLockManager()

    public static let maxAttemptsBeforeLockout = 5
    public static let lockoutDurationSeconds: TimeInterval = 30

    @Published public private(set) var config: PrivacyLockConfiguration
    @Published public private(set) var isLocked: Bool = false
    @Published public private(set) var lastErrorMessage: String?
    @Published public private(set) var failedAttempts: Int = 0
    @Published public private(set) var lockoutUntil: Date?
    @Published public private(set) var isAuthenticatingBiometrics: Bool = false

    private var backgroundEnteredAt: Date?
    private let defaults: UserDefaults
    private let persistence: PersonalMediaPersistenceActor
    private let fileURL: URL?
    private let storageKey = "plozz.pm.privacy_lock.v1"

    public init(
        defaults: UserDefaults = .standard,
        storageDirectory: URL? = nil,
        persistence: PersonalMediaPersistenceActor = .shared
    ) {
        self.defaults = defaults
        self.persistence = persistence
        if let storageDirectory {
            self.fileURL = storageDirectory.appendingPathComponent("privacy_lock.json")
        } else if defaults === UserDefaults.standard {
            self.fileURL = PersonalMediaPersistenceActor.defaultStorageDirectory()
                .appendingPathComponent("privacy_lock.json")
        } else {
            self.fileURL = nil
        }

        let loaded: PrivacyLockConfiguration = PersonalMediaPersistenceActor.loadInitial(
            fileURL: self.fileURL,
            legacyData: defaults.data(forKey: storageKey)
        ) ?? PrivacyLockConfiguration()
        self.config = loaded
        self.isLocked = loaded.isEnabled
    }

    // MARK: - Computed Properties

    public var isLockEnabled: Bool { config.isEnabled }
    public var useBiometrics: Bool { config.useBiometrics }
    public var lockDelay: PrivacyLockDelay { config.lockDelay }
    public var isPrivateVaultHidden: Bool { config.hidePrivateVault }
    public var hasPINConfigured: Bool { config.pinHash != nil && config.pinSalt != nil }

    public func isLockedOut(at now: Date = Date()) -> Bool {
        guard let lockoutUntil else { return false }
        return now < lockoutUntil
    }

    public func remainingLockoutSeconds(at now: Date = Date()) -> Int {
        guard let lockoutUntil else { return 0 }
        return max(0, Int(ceil(lockoutUntil.timeIntervalSince(now))))
    }

    public var biometricKind: BiometricKind {
        #if canImport(LocalAuthentication) && !os(tvOS)
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) else {
            return .none
        }
        switch context.biometryType {
        case .faceID: return .faceID
        case .touchID: return .touchID
        case .opticID: return .opticID
        default: return .none
        }
        #else
        return .none
        #endif
    }

    // MARK: - Configuration Mutations

    public func setLockEnabled(_ enabled: Bool) {
        config.isEnabled = enabled
        if !enabled {
            isLocked = false
            backgroundEnteredAt = nil
            failedAttempts = 0
            lockoutUntil = nil
        }
        schedulePersist()
    }

    public func setUseBiometrics(_ enabled: Bool) {
        config.useBiometrics = enabled
        schedulePersist()
    }

    public func setLockDelay(_ delay: PrivacyLockDelay) {
        config.lockDelay = delay
        schedulePersist()
    }

    public func setPrivateVaultHidden(_ hidden: Bool) {
        config.hidePrivateVault = hidden
        schedulePersist()
    }

    /// Sets a 4-8 digit PIN stored as a salted SHA-256 digest and resets lockout state (B085).
    @discardableResult
    public func setPIN(_ pin: String) -> Bool {
        let trimmed = pin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 4, trimmed.count <= 8, trimmed.allSatisfy(\.isNumber) else {
            lastErrorMessage = "请输入 4 至 8 位数字密码"
            return false
        }
        let salt = UUID().uuidString
        config.pinSalt = salt
        config.pinHash = Self.hashPIN(trimmed, salt: salt)
        failedAttempts = 0
        lockoutUntil = nil
        lastErrorMessage = nil
        schedulePersist()
        return true
    }

    public func clearPIN() {
        config.pinSalt = nil
        config.pinHash = nil
        failedAttempts = 0
        lockoutUntil = nil
        if biometricKind == .none {
            config.isEnabled = false
            isLocked = false
        }
        schedulePersist()
    }

    public func verifyPIN(_ pin: String) -> Bool {
        guard let salt = config.pinSalt, let expected = config.pinHash else { return false }
        let candidate = Self.hashPIN(pin, salt: salt)
        return Self.constantTimeEquals(candidate, expected)
    }

    // MARK: - Lock / Unlock Lifecycle

    public func lockNow() {
        guard config.isEnabled else { return }
        isLocked = true
        lastErrorMessage = nil
    }

    @discardableResult
    public func unlockWithPIN(_ pin: String, now: Date = Date()) -> Bool {
        if isLockedOut(at: now) {
            let remain = remainingLockoutSeconds(at: now)
            lastErrorMessage = "尝试次数过多，请 \(remain) 秒后再试"
            return false
        }
        if verifyPIN(pin) {
            isLocked = false
            failedAttempts = 0
            lockoutUntil = nil
            lastErrorMessage = nil
            backgroundEnteredAt = nil
            return true
        }
        failedAttempts += 1
        if failedAttempts >= Self.maxAttemptsBeforeLockout {
            lockoutUntil = now.addingTimeInterval(Self.lockoutDurationSeconds)
            lastErrorMessage = "密码错误次数过多，已暂停验证 \(Int(Self.lockoutDurationSeconds)) 秒"
        } else {
            lastErrorMessage = "密码不正确"
        }
        return false
    }

    public func recordBackgroundEntry(at date: Date = Date()) {
        guard config.isEnabled else { return }
        backgroundEnteredAt = date
    }

    /// Evaluates whether the background duration exceeded `lockDelay` and locks if needed.
    @discardableResult
    public func evaluateLockOnForeground(at date: Date = Date()) -> Bool {
        guard config.isEnabled else {
            backgroundEnteredAt = nil
            return false
        }
        guard let entered = backgroundEnteredAt else { return isLocked }
        backgroundEnteredAt = nil
        let elapsed = date.timeIntervalSince(entered)
        if elapsed >= TimeInterval(config.lockDelay.rawValue) {
            isLocked = true
            return true
        }
        return isLocked
    }

    public func handleScenePhaseChange(_ phase: ScenePhase, now: Date = Date()) {
        switch phase {
        case .background:
            recordBackgroundEntry(at: now)
        case .active:
            _ = evaluateLockOnForeground(at: now)
        default:
            break
        }
    }

    /// Attempts FaceID / TouchID authentication with re-entrancy protection against double prompts (B085).
    @discardableResult
    public func authenticateBiometric(reason: String = "验证身份以解锁") async -> Bool {
        guard config.useBiometrics, !isAuthenticatingBiometrics else { return false }
        #if canImport(LocalAuthentication) && !os(tvOS)
        isAuthenticatingBiometrics = true
        defer { isAuthenticatingBiometrics = false }
        let cancelTitle = hasPINConfigured ? "使用密码" : "取消"
        let outcome = await Self.evaluateBiometricsOffActor(reason: reason, cancelTitle: cancelTitle)
        switch outcome {
        case .success:
            isLocked = false
            failedAttempts = 0
            lockoutUntil = nil
            lastErrorMessage = nil
            backgroundEnteredAt = nil
            return true
        case .failure(let message):
            lastErrorMessage = message
            return false
        }
        #else
        lastErrorMessage = "当前平台不支持生物识别，请使用密码解锁"
        return false
        #endif
    }

    #if canImport(LocalAuthentication) && !os(tvOS)
    private enum BiometricOutcome: Sendable {
        case success
        case failure(String)
    }

    private nonisolated static func evaluateBiometricsOffActor(
        reason: String,
        cancelTitle: String
    ) async -> BiometricOutcome {
        let context = LAContext()
        context.localizedCancelTitle = cancelTitle
        var authError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &authError) else {
            return .failure(authError?.localizedDescription ?? "当前设备不支持生物识别")
        }
        do {
            let success = try await context.evaluatePolicy(
                .deviceOwnerAuthenticationWithBiometrics,
                localizedReason: reason
            )
            return success ? .success : .failure("身份验证未通过")
        } catch {
            return .failure(error.localizedDescription)
        }
    }
    #endif

    public func flushPersistence() async {
        await persistence.flush(key: storageKey)
    }

    private func schedulePersist() {
        let snapshot = config
        let key = storageKey
        let targetURL = fileURL
        let actor = persistence
        if let targetURL {
            Task {
                await actor.scheduleSave(snapshot, key: key, fileURL: targetURL, onEncoded: nil)
            }
        } else {
            Task { [weak self] in
                await actor.scheduleSave(snapshot, key: key, fileURL: nil) { [weak self] data in
                    await MainActor.run { [weak self] in
                        self?.defaults.set(data, forKey: key)
                    }
                }
            }
        }
    }

    private static func hashPIN(_ pin: String, salt: String) -> String {
        let digest = SHA256.hash(data: Data("\(salt)::\(pin)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for idx in a.indices {
            diff |= a[idx] ^ b[idx]
        }
        return diff == 0
    }
}

/// Full-screen privacy lock overlay with FaceID/TouchID and PIN fallback (N13 / P077).
public struct PrivacyLockOverlayView: View {
    @ObservedObject private var manager: PrivacyLockManager
    @State private var pinInput = ""

    public init(manager: PrivacyLockManager = .shared) {
        self.manager = manager
    }

    public var body: some View {
        if manager.isLocked {
            ZStack {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .ignoresSafeArea()

                VStack(spacing: 20) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 48))
                        .foregroundStyle(Color.accentColor)

                    Text("已锁定")
                        .font(.title2.bold())

                    if manager.hasPINConfigured {
                        pinUnlockPanel
                    }

                    if manager.useBiometrics && manager.biometricKind != .none {
                        Button {
                            Task { _ = await manager.authenticateBiometric() }
                        } label: {
                            Label(
                                "使用\(manager.biometricKind.displayName)解锁",
                                systemImage: manager.biometricKind.systemImage
                            )
                        }
                        .buttonStyle(.bordered)
                        .disabled(manager.isAuthenticatingBiometrics)
                    }

                    if let error = manager.lastErrorMessage {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(32)
            }
            .task {
                if manager.useBiometrics && manager.biometricKind != .none && !manager.isAuthenticatingBiometrics {
                    _ = await manager.authenticateBiometric()
                }
            }
        }
    }

    private var pinUnlockPanel: some View {
        VStack(spacing: 12) {
            SecureField("输入密码", text: $pinInput)
                #if os(iOS)
                .keyboardType(.numberPad)
                .textFieldStyle(.roundedBorder)
                #endif
                .frame(maxWidth: 220)
                .multilineTextAlignment(.center)

            Button("解锁") {
                _ = manager.unlockWithPIN(pinInput)
                pinInput = ""
            }
            .buttonStyle(.borderedProminent)
            .tint(PersonalMediaButtonTheme.primaryBlue)
            .foregroundStyle(.white)
            .disabled(pinInput.count < 4 || manager.isLockedOut())
        }
    }
}

/// Settings view for configuring privacy lock, lock delay, PIN, and private vault hiding (N13 / P077).
public struct PrivacyLockSettingsView: View {
    @ObservedObject private var manager: PrivacyLockManager
    @State private var showingPINSetup = false
    @State private var showingClearPINConfirm = false
    @State private var newPIN = ""
    @State private var confirmPIN = ""
    @State private var pinFormError: String?

    public init(manager: PrivacyLockManager = .shared) {
        self.manager = manager
    }

    public var body: some View {
        Form {
            lockSection
            pinSection
            privateVaultSection
        }
        .navigationTitle("隐私保护")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .sheet(isPresented: $showingPINSetup) {
            pinSetupSheet
        }
        .alert("清除备用密码？", isPresented: $showingClearPINConfirm) {
            Button("取消", role: .cancel) {}
            Button("清除", role: .destructive) {
                manager.clearPIN()
            }
        } message: {
            Text("若设备未开启生物识别，清除密码将同时关闭隐私锁。")
        }
    }

    private var lockSection: some View {
        Section("应用锁") {
            Toggle("开启隐私锁", isOn: Binding(
                get: { manager.isLockEnabled },
                set: { enabled in
                    if enabled && !manager.hasPINConfigured && manager.biometricKind == .none {
                        showingPINSetup = true
                    } else {
                        manager.setLockEnabled(enabled)
                    }
                }
            ))

            if manager.biometricKind != .none {
                Toggle("使用\(manager.biometricKind.displayName)", isOn: Binding(
                    get: { manager.useBiometrics },
                    set: { manager.setUseBiometrics($0) }
                ))
            }

            Picker("后台自动锁定", selection: Binding(
                get: { manager.lockDelay },
                set: { manager.setLockDelay($0) }
            )) {
                ForEach(PrivacyLockDelay.allCases) { delay in
                    Text(delay.displayName).tag(delay)
                }
            }
        }
    }

    private var pinSection: some View {
        Section("备用密码") {
            Button(manager.hasPINConfigured ? "修改密码" : "设置密码") {
                newPIN = ""
                confirmPIN = ""
                pinFormError = nil
                showingPINSetup = true
            }

            if manager.hasPINConfigured {
                Button("清除密码", role: .destructive) {
                    showingClearPINConfirm = true
                }
            }
        }
    }

    private var privateVaultSection: some View {
        Section("私密空间") {
            Toggle("隐藏私密内容", isOn: Binding(
                get: { manager.isPrivateVaultHidden },
                set: { manager.setPrivateVaultHidden($0) }
            ))

            if manager.isLockEnabled {
                Button("立即锁定") {
                    manager.lockNow()
                }
            }
        }
    }

    private var pinSetupSheet: some View {
        NavigationStack {
            Form {
                Section("输入 4-8 位数字密码") {
                    SecureField("新密码", text: $newPIN)
                        #if os(iOS)
                        .keyboardType(.numberPad)
                        #endif
                    SecureField("确认密码", text: $confirmPIN)
                        #if os(iOS)
                        .keyboardType(.numberPad)
                        #endif
                }
                if let pinFormError {
                    Section {
                        Text(pinFormError).foregroundStyle(.red).font(.footnote)
                    }
                }
            }
            .navigationTitle("设置密码")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showingPINSetup = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        guard newPIN == confirmPIN else {
                            pinFormError = "两次输入的密码不一致"
                            return
                        }
                        if manager.setPIN(newPIN) {
                            manager.setLockEnabled(true)
                            showingPINSetup = false
                        } else {
                            pinFormError = manager.lastErrorMessage
                        }
                    }
                    .disabled(newPIN.count < 4 || confirmPIN.count < 4)
                }
            }
        }
    }
}
