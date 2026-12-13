#if os(iOS)
import AppRuntime
import Darwin
import FeatureAppleAI
import FeatureDanmaku
import FeaturePersonalMedia
import MediaTransportCloudDrive
import Foundation
import Network
import QuartzCore
import SwiftUI
import UIKit

// MARK: - N18: PlozzDeepLinkRouter

/// Parsed personal-media / storage / OAuth deep link routes supported by `plozz://`.
public enum PlozzDeepLinkRoute: Sendable, Equatable {
    case playDirect(url: URL, title: String?, headers: [String: String])
    case addStorage(providerHint: String?)
    case quarkShareSave(shareURL: URL?, passcode: String?)
    case panSearch(query: String?)
    case wifiTransfer
    case sleepTimer(minutes: Int)
    case oauthCallback(provider: String, code: String?, state: String?, error: String?, rawURL: URL)
    case openTab(tab: String)
}

/// Pure, deterministic router for `plozz://` deep links (direct play, add storage,
/// Quark share save, Wi-Fi transfer, sleep timer, OAuth callbacks, and tab navigation).
public enum PlozzDeepLinkRouter {
    public static let supportedSchemes: Set<String> = ["plozz", "plozz-selfbuild"]
    private static let allowedPlaySchemes: Set<String> = ["http", "https", "rtsp", "rtmp"]
    private static let allowedQuarkHosts: Set<String> = ["pan.quark.cn", "drive.quark.cn"]

    private static func sanitizeHeaderValue(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let stripped = raw.unicodeScalars.filter { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F
        }
        let cleaned = String(String.UnicodeScalarView(stripped))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        return String(cleaned.prefix(512))
    }

    public static func parse(_ url: URL) -> PlozzDeepLinkRoute? {
        guard let scheme = url.scheme?.lowercased(),
              supportedSchemes.contains(scheme) else {
            return nil
        }

        let host = (url.host ?? "").lowercased()
        let pathComponents = url.pathComponents
            .filter { $0 != "/" && !$0.isEmpty }
            .map { $0.lowercased() }
        let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []

        func queryValue(_ name: String) -> String? {
            queryItems.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
        }

        switch host {
        case "play":
            guard let rawTarget = queryValue("url")?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawTarget.isEmpty,
                  let targetURL = URL(string: rawTarget),
                  let targetScheme = targetURL.scheme?.lowercased(),
                  allowedPlaySchemes.contains(targetScheme) else {
                return nil
            }
            var headers: [String: String] = [:]
            if let ua = sanitizeHeaderValue(queryValue("ua")) {
                headers["User-Agent"] = ua
            }
            if let referer = sanitizeHeaderValue(queryValue("referer")) {
                headers["Referer"] = referer
            }
            let title = queryValue("title")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedTitle = (title?.isEmpty == false) ? title : nil
            return .playDirect(url: targetURL, title: normalizedTitle, headers: headers)

        case "storage":
            let subroute = pathComponents.first ?? "add"
            guard subroute == "add" else { return nil }
            let hint = queryValue("provider")?.trimmingCharacters(in: .whitespacesAndNewlines)
            return .addStorage(providerHint: (hint?.isEmpty == false) ? hint : nil)

        case "quark":
            let subroute = pathComponents.first ?? "save"
            guard subroute == "save" || subroute == "share" else { return nil }
            let rawShare = queryValue("url")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let parsedShareURL: URL?
            if let rawShare, !rawShare.isEmpty,
               let candidate = URL(string: rawShare),
               let candidateScheme = candidate.scheme?.lowercased(),
               candidateScheme == "https" || candidateScheme == "http",
               let candidateHost = candidate.host?.lowercased(),
               allowedQuarkHosts.contains(candidateHost) {
                parsedShareURL = candidate
            } else if rawShare == nil || rawShare?.isEmpty == true {
                parsedShareURL = nil
            } else {
                return nil
            }
            let rawCode = (queryValue("code") ?? queryValue("pwd"))?.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedCode = (rawCode?.isEmpty == false) ? String(rawCode!.prefix(16)) : nil
            return .quarkShareSave(shareURL: parsedShareURL, passcode: normalizedCode)

        case "pansearch", "pan-search", "search-pan":
            let rawQuery = (queryValue("q") ?? queryValue("kw") ?? queryValue("query"))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedQuery = (rawQuery?.isEmpty == false) ? String(rawQuery!.prefix(200)) : nil
            return .panSearch(query: normalizedQuery)

        case "wifi", "wifi-transfer":
            return .wifiTransfer

        case "sleep", "sleep-timer":
            let rawMinutes = Int(queryValue("minutes") ?? "30") ?? 30
            let clamped = max(1, min(rawMinutes, 240))
            return .sleepTimer(minutes: clamped)

        case "oauth":
            guard let provider = pathComponents.first, !provider.isEmpty else {
                return nil
            }
            let code = queryValue("code")
            let state = queryValue("state")
            let error = queryValue("error") ?? queryValue("error_description")
            return .oauthCallback(
                provider: provider,
                code: code,
                state: state,
                error: error,
                rawURL: url
            )

        case "tab":
            guard let tab = pathComponents.first, !tab.isEmpty else {
                return nil
            }
            return .openTab(tab: tab)

        default:
            return nil
        }
    }

    public static func isPersonalMediaRoute(_ url: URL) -> Bool {
        parse(url) != nil
    }
}

public extension Notification.Name {
    static let plozzOAuthCallbackReceived = Notification.Name("com.thatcube.plozz.oauthCallbackReceived")
    static let plozzQuarkShareSaveRequested = Notification.Name("com.thatcube.plozz.quarkShareSaveRequested")
}

/// Main-actor coordinator holding queued deep-link presentations without dropping back-to-back routes.
@MainActor
@Observable
public final class PlozzDeepLinkCoordinator {
    public static let shared = PlozzDeepLinkCoordinator()

    public var pendingRoute: PlozzDeepLinkRoute?
    public private(set) var lastOAuthCallbackURL: URL?
    @ObservationIgnored private var routeQueue: [PlozzDeepLinkRoute] = []
    private static let maxQueuedRoutes = 8

    public init() {}

    @discardableResult
    public func handle(_ url: URL) -> Bool {
        guard let route = PlozzDeepLinkRouter.parse(url) else { return false }
        if case .oauthCallback = route {
            lastOAuthCallbackURL = url
            NotificationCenter.default.post(
                name: .plozzOAuthCallbackReceived,
                object: nil,
                userInfo: ["url": url]
            )
        }
        if case let .quarkShareSave(shareURL, passcode) = route {
            var payload: [String: Any] = [:]
            if let shareURL { payload["url"] = shareURL }
            if let passcode { payload["code"] = passcode }
            NotificationCenter.default.post(
                name: .plozzQuarkShareSaveRequested,
                object: nil,
                userInfo: payload
            )
        }
        if pendingRoute == nil {
            pendingRoute = route
        } else {
            if routeQueue.count >= Self.maxQueuedRoutes {
                routeQueue.removeFirst()
            }
            routeQueue.append(route)
        }
        return true
    }

    public func consumePendingRoute() -> PlozzDeepLinkRoute? {
        guard let current = pendingRoute else { return nil }
        pendingRoute = routeQueue.isEmpty ? nil : routeQueue.removeFirst()
        return current
    }
}

// MARK: - N19: AppQuickActionsManager

/// Supported Home Screen Quick Actions (long-press app icon shortcuts).
public enum PlozzQuickAction: String, CaseIterable, Sendable, Identifiable {
    case continueWatching = "com.thatcube.plozz.action.continueWatching"
    case wifiTransfer = "com.thatcube.plozz.action.wifiTransfer"
    case cloudBrowser = "com.thatcube.plozz.action.cloudBrowser"
    case panSearch = "com.thatcube.plozz.action.panSearch"
    case search = "com.thatcube.plozz.action.search"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .continueWatching: "继续观看"
        case .wifiTransfer: "Wi-Fi 传片"
        case .cloudBrowser: "网盘资源库"
        case .panSearch: "全网搜盘"
        case .search: "搜索媒体"
        }
    }

    public var symbolName: String {
        switch self {
        case .continueWatching: "play.circle.fill"
        case .wifiTransfer: "wifi"
        case .cloudBrowser: "icloud.fill"
        case .panSearch: "sparkle.magnifyingglass"
        case .search: "magnifyingglass"
        }
    }
}

/// Manages registration and dispatch of `UIApplicationShortcutItem` Home Screen quick actions.
@MainActor
@Observable
public final class AppQuickActionsManager {
    public static let shared = AppQuickActionsManager()

    public private(set) var pendingAction: PlozzQuickAction?

    public init() {}

    public func buildShortcutItems(continueWatchingTitle: String? = nil) -> [UIApplicationShortcutItem] {
        PlozzQuickAction.allCases.map { action in
            let subtitle: String?
            if action == .continueWatching, let title = continueWatchingTitle, !title.isEmpty {
                subtitle = title
            } else {
                subtitle = nil
            }
            return UIApplicationShortcutItem(
                type: action.rawValue,
                localizedTitle: action.title,
                localizedSubtitle: subtitle,
                icon: UIApplicationShortcutIcon(systemImageName: action.symbolName)
            )
        }
    }

    public func registerDefaultShortcuts(
        on application: UIApplication = .shared,
        continueWatchingTitle: String? = nil
    ) {
        application.shortcutItems = buildShortcutItems(continueWatchingTitle: continueWatchingTitle)
    }

    @discardableResult
    public func handle(shortcutItem: UIApplicationShortcutItem) -> Bool {
        handle(actionType: shortcutItem.type)
    }

    @discardableResult
    public func handle(actionType: String) -> Bool {
        guard let action = PlozzQuickAction(rawValue: actionType) else { return false }
        pendingAction = action
        return true
    }

    public func consumePendingAction() -> PlozzQuickAction? {
        defer { pendingAction = nil }
        return pendingAction
    }
}

// MARK: - N17: DiagnosticsConsoleView & Live Metrics Monitor

/// Lock-protected cache hit/miss counter fed by caches across the app.
public final class AppDiagnosticsCacheStats: @unchecked Sendable {
    public static let shared = AppDiagnosticsCacheStats()

    private let lock = NSLock()
    private var hits: Int = 0
    private var misses: Int = 0

    public init() {}

    public func record(hit: Bool) {
        lock.lock()
        if hit { hits += 1 } else { misses += 1 }
        lock.unlock()
    }

    public func hitRate() -> Double {
        lock.lock()
        let total = hits + misses
        let ratio = total > 0 ? Double(hits) / Double(total) : 0.0
        lock.unlock()
        return ratio
    }

    public func counts() -> (hits: Int, misses: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (hits, misses)
    }

    public func reset() {
        lock.lock()
        hits = 0
        misses = 0
        lock.unlock()
    }
}

/// Snapshot of runtime performance and transport diagnostics.
public struct AppDiagnosticsSnapshot: Sendable, Equatable {
    public let fps: Double
    public let memoryFootprintMB: Double
    public let cacheHitRate: Double
    public let thermalStateLabel: String
    public let thermalSeverity: Int
    public let networkStatusLabel: String
    public let transports: [TransportAdapterHealthSnapshot]
    public let sampledAt: Date

    public init(
        fps: Double = 0,
        memoryFootprintMB: Double = 0,
        cacheHitRate: Double = 0,
        thermalStateLabel: String = "正常",
        thermalSeverity: Int = 0,
        networkStatusLabel: String = "检测中",
        transports: [TransportAdapterHealthSnapshot] = [],
        sampledAt: Date = Date()
    ) {
        self.fps = fps
        self.memoryFootprintMB = memoryFootprintMB
        self.cacheHitRate = cacheHitRate
        self.thermalStateLabel = thermalStateLabel
        self.thermalSeverity = thermalSeverity
        self.networkStatusLabel = networkStatusLabel
        self.transports = transports
        self.sampledAt = sampledAt
    }

    public static func currentMemoryFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }

    public static func thermalDescriptor(for state: ProcessInfo.ThermalState) -> (label: String, severity: Int) {
        switch state {
        case .nominal: ("正常", 0)
        case .fair: ("轻微发热", 1)
        case .serious: ("较热", 2)
        case .critical: ("过热", 3)
        @unknown default: ("未知", 0)
        }
    }
}

@MainActor
private final class DisplayLinkProxy: NSObject {
    var onTick: (@MainActor (CFTimeInterval) -> Void)?

    @objc func handleTick(_ link: CADisplayLink) {
        onTick?(link.timestamp)
    }
}

private final class DiagnosticsResourceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var displayLink: CADisplayLink?
    private var displayLinkProxy: DisplayLinkProxy?
    private var pathMonitor: NWPathMonitor?
    private var refreshTask: Task<Void, Never>?

    func store(
        displayLink: CADisplayLink,
        proxy: DisplayLinkProxy,
        pathMonitor: NWPathMonitor,
        refreshTask: Task<Void, Never>
    ) {
        lock.lock()
        self.displayLink = displayLink
        self.displayLinkProxy = proxy
        self.pathMonitor = pathMonitor
        self.refreshTask = refreshTask
        lock.unlock()
    }

    func invalidateAll() {
        lock.lock()
        let link = displayLink
        let proxy = displayLinkProxy
        let monitor = pathMonitor
        let task = refreshTask
        displayLink = nil
        displayLinkProxy = nil
        pathMonitor = nil
        refreshTask = nil
        lock.unlock()

        task?.cancel()
        monitor?.cancel()
        if let link {
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    proxy?.onTick = nil
                    link.invalidate()
                }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        proxy?.onTick = nil
                        link.invalidate()
                    }
                }
            }
        }
    }
}

/// Live diagnostics sampler for FPS, memory footprint, cache hit rate, thermal state, and network path.
@MainActor
@Observable
public final class AppDiagnosticsMonitor {
    public private(set) var snapshot = AppDiagnosticsSnapshot()
    public private(set) var isRunning = false

    @ObservationIgnored private let resources = DiagnosticsResourceBox()
    @ObservationIgnored private var monitorGeneration: UInt64 = 0
    @ObservationIgnored private var lastTickTimestamp: CFTimeInterval = 0
    @ObservationIgnored private var accumulatedFrames: Int = 0
    @ObservationIgnored private var measuredFPS: Double = 60.0
    @ObservationIgnored private var networkLabel: String = "检测中"

    private let cacheStats: AppDiagnosticsCacheStats
    private let transportRegistry: MediaShareTransportDiagnosticsRegistry

    public init(
        cacheStats: AppDiagnosticsCacheStats = .shared,
        transportRegistry: MediaShareTransportDiagnosticsRegistry = .shared
    ) {
        self.cacheStats = cacheStats
        self.transportRegistry = transportRegistry
    }

    deinit {
        resources.invalidateAll()
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        monitorGeneration &+= 1
        let generation = monitorGeneration
        lastTickTimestamp = 0
        accumulatedFrames = 0

        let proxy = DisplayLinkProxy()
        proxy.onTick = { [weak self] timestamp in
            guard let self, self.monitorGeneration == generation else { return }
            self.recordFrame(at: timestamp)
        }
        let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.handleTick(_:)))
        link.add(to: .main, forMode: .common)

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let label: String
            if path.status != .satisfied {
                label = "离线"
            } else if path.usesInterfaceType(.wifi) {
                label = "Wi-Fi"
            } else if path.usesInterfaceType(.cellular) {
                label = "蜂窝网络"
            } else if path.usesInterfaceType(.wiredEthernet) {
                label = "有线网络"
            } else {
                label = "在线"
            }
            Task { @MainActor [weak self] in
                guard let self, self.monitorGeneration == generation else { return }
                self.networkLabel = label
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.thatcube.plozz.diagnostics.network", qos: .utility))

        sampleNow()
        let task = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, self.monitorGeneration == generation else { break }
                self.sampleNow()
            }
        }
        resources.store(displayLink: link, proxy: proxy, pathMonitor: monitor, refreshTask: task)
    }

    public func stop() {
        isRunning = false
        monitorGeneration &+= 1
        resources.invalidateAll()
    }

    public func sampleNow() {
        let thermal = AppDiagnosticsSnapshot.thermalDescriptor(for: ProcessInfo.processInfo.thermalState)
        let memMB = AppDiagnosticsSnapshot.currentMemoryFootprintMB()
        let hitRate = cacheStats.hitRate()
        let now = Date()
        let frameMs = measuredFPS > 0.1 ? (1000.0 / measuredFPS) : 0.0
        PerformanceTelemetryRingBuffer.shared.append(
            PerformanceTelemetrySample(
                timestamp: now.timeIntervalSince1970,
                fps: measuredFPS,
                frameTimeMs: frameMs,
                memoryFootprintMB: memMB,
                cacheHitRate: hitRate
            )
        )
        snapshot = AppDiagnosticsSnapshot(
            fps: measuredFPS,
            memoryFootprintMB: memMB,
            cacheHitRate: hitRate,
            thermalStateLabel: thermal.label,
            thermalSeverity: thermal.severity,
            networkStatusLabel: networkLabel,
            transports: transportRegistry.snapshot(),
            sampledAt: now
        )
    }

    private func recordFrame(at timestamp: CFTimeInterval) {
        guard timestamp.isFinite, timestamp > 0 else { return }
        guard lastTickTimestamp > 0 else {
            lastTickTimestamp = timestamp
            return
        }
        let delta = timestamp - lastTickTimestamp
        if delta <= 0 || delta > 5.0 {
            lastTickTimestamp = timestamp
            accumulatedFrames = 0
            return
        }
        accumulatedFrames += 1
        if delta >= 0.5 {
            let computed = Double(accumulatedFrames) / delta
            measuredFPS = computed.isFinite ? min(240.0, max(0.0, computed)) : 0.0
            accumulatedFrames = 0
            lastTickTimestamp = timestamp
        }
    }
}

/// Live diagnostics console rendered either as a compact HUD overlay or a full Settings page.
public struct DiagnosticsConsoleView: View {
    public enum PresentationMode: Sendable {
        case hud
        case fullPage
    }

    private let mode: PresentationMode
    @State private var monitor = AppDiagnosticsMonitor()
    @State private var cloudReports: [AccountDiagnosticReport] = []
    @State private var isProbingCloud = false
    @State private var offlineTasks: [OfflineDownloadTaskRecord] = []
    @State private var telemetryExportMessage: String?
    @State private var memoryReleaseMessage: String?

    public init(mode: PresentationMode = .fullPage) {
        self.mode = mode
    }

    public var body: some View {
        Group {
            switch mode {
            case .hud:
                hudCard
            case .fullPage:
                fullPageContent
            }
        }
        .onAppear { monitor.start() }
        .onDisappear { monitor.stop() }
    }

    private var hudCard: some View {
        let s = monitor.snapshot
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Text(String(format: "%.0f FPS", s.fps))
                    .monospacedDigit()
                Text(String(format: "%.0f MB", s.memoryFootprintMB))
                    .monospacedDigit()
                Text(String(format: "命中 %.0f%%", s.cacheHitRate * 100))
                    .monospacedDigit()
            }
            .font(.caption2.weight(.semibold))
            HStack(spacing: 10) {
                Text("温控: \(s.thermalStateLabel)")
                Text("网络: \(s.networkStatusLabel)")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var fullPageContent: some View {
        let s = monitor.snapshot
        return List {
            Section("实时性能") {
                LabeledContent("帧率", value: String(format: "%.1f FPS", s.fps))
                LabeledContent("内存占用", value: String(format: "%.1f MB", s.memoryFootprintMB))
                LabeledContent("缓存命中率", value: String(format: "%.1f%%", s.cacheHitRate * 100))
                LabeledContent("设备温控", value: s.thermalStateLabel)
                LabeledContent("网络状态", value: s.networkStatusLabel)
                let policySnap = AdaptiveNetworkQualityPolicy.shared.snapshot()
                LabeledContent("预加载策略", value: "\(policySnap.recommendation.profileLabel) · \(policySnap.recommendation.prefetchChunkCount) 块")
                let ringSummary = PerformanceTelemetryRingBuffer.shared.summary()
                if ringSummary.sampleCount > 0 {
                    LabeledContent("P95 帧耗时", value: String(format: "%.1f ms", ringSummary.p95FrameTimeMs))
                    LabeledContent("峰值内存", value: String(format: "%.1f MB", ringSummary.peakMemoryMB))
                }
                Button("复制诊断 JSON") {
                    if let data = try? PerformanceTelemetryRingBuffer.shared.exportDiagnosticJSON(),
                       let json = String(data: data, encoding: .utf8) {
                        UIPasteboard.general.string = json
                        telemetryExportMessage = "已复制 \(ringSummary.sampleCount) 条采样到剪贴板"
                    }
                }
                if let telemetryExportMessage {
                    Text(telemetryExportMessage)
                        .font(.caption)
                        .foregroundStyle(.green)
                }
                Button("主动释放内存缓存") {
                    let count = MemoryPressureCoordinator.shared.trigger(level: .warning)
                    memoryReleaseMessage = "已通知 \(count) 个缓存模块释放内存"
                }
                if let memoryReleaseMessage {
                    Text(memoryReleaseMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("运行时特性开关") {
                ForEach(PlozzFeatureFlag.allCases) { flag in
                    Toggle(flag.displayName, isOn: Binding(
                        get: { FeatureFlagRegistry.shared.isEnabled(flag) },
                        set: { FeatureFlagRegistry.shared.setEnabled($0, for: flag) }
                    ))
                }
            }

            Section("传输协议状态 (\(s.transports.count))") {
                if s.transports.isEmpty {
                    Text("尚未加载存储传输协议")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(s.transports) { item in
                        HStack {
                            Image(systemName: item.isHealthy ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(item.isHealthy ? .green : .orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.transportIdentifier.uppercased())
                                    .font(.subheadline.weight(.medium))
                                if let error = item.lastErrorDescription {
                                    Text(error)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer()
                            if let latency = item.lastLatencyMs {
                                Text(String(format: "%.0f ms", latency))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("就绪")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }

            Section("云盘存储诊断") {
                if isProbingCloud {
                    ProgressView("正在检测云盘账号与令牌...")
                } else if cloudReports.isEmpty {
                    Button("检测已连接云盘健康度") {
                        Task { await refreshStorageDiagnostics() }
                    }
                } else {
                    ForEach(cloudReports, id: \.accountID) { report in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(report.displayName)
                                    .font(.subheadline.weight(.medium))
                                Text("\(report.provider.displayName) · 评分 \(report.overallScore)/100")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if let latency = report.apiLatencyMs {
                                Text(String(format: "%.0f ms", latency))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(report.isReachable ? .green : .orange)
                            } else {
                                Text(report.isReachable ? "正常" : "异常")
                                    .font(.caption)
                                    .foregroundStyle(report.isReachable ? .green : .orange)
                            }
                        }
                    }
                }
            }

            if !offlineTasks.isEmpty {
                Section("云盘离线下载队列 (\(offlineTasks.count))") {
                    ForEach(offlineTasks) { task in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(task.fileName)
                                    .font(.subheadline)
                                    .lineLimit(1)
                                Spacer()
                                Text(String(format: "%.0f%%", task.fraction * 100))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            ProgressView(value: task.fraction)
                        }
                    }
                }
            }
        }
        .navigationTitle("性能与存储诊断")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("刷新", systemImage: "arrow.clockwise") {
                    monitor.sampleNow()
                    Task { await refreshStorageDiagnostics() }
                }
            }
        }
        .task {
            offlineTasks = await OfflineDownloadManager.shared.tasks()
        }
    }

    private func refreshStorageDiagnostics() async {
        isProbingCloud = true
        defer { isProbingCloud = false }
        cloudReports = await StorageDiagnosticsService.shared.probeAllAccounts()
        offlineTasks = await OfflineDownloadManager.shared.tasks()
    }
}

// MARK: - P17 / P18 Bridge Views (Glossary, Audio EQ, Player Enhancement Tools)

/// Lightweight settings/sheet editor for custom AI subtitle terminology overrides (`AISubtitleGlossaryStore`).
public struct AISubtitleGlossarySettingsView: View {
    @ObservedObject private var store: AISubtitleGlossaryStore
    private let embedsNavigationTitle: Bool
    @State private var sourceTerm = ""
    @State private var replacement = ""
    @State private var scope: AISubtitleGlossaryScope = .both

    public init(store: AISubtitleGlossaryStore? = nil, embedsNavigationTitle: Bool = true) {
        self.store = store ?? .shared
        self.embedsNavigationTitle = embedsNavigationTitle
    }

    public var body: some View {
        List {
            Section("添加术语替换") {
                TextField("原文术语", text: $sourceTerm)
                TextField("目标译文", text: $replacement)
                Picker("作用范围", selection: $scope) {
                    ForEach(AISubtitleGlossaryScope.allCases) { item in
                        Text(item.displayName).tag(item)
                    }
                }
                Button("添加词条") {
                    let src = sourceTerm.trimmingCharacters(in: .whitespacesAndNewlines)
                    let dst = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !src.isEmpty, !dst.isEmpty else { return }
                    store.add(sourceTerm: src, replacement: dst, scope: scope)
                    sourceTerm = ""
                    replacement = ""
                }
                .disabled(
                    sourceTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }

            Section("已启用词条 (\(store.entries.count))") {
                if store.entries.isEmpty {
                    Text("暂无术语词条")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(store.entries) { entry in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(entry.sourceTerm) → \(entry.replacement)")
                                    .font(.subheadline)
                                Text(entry.scope.displayName)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { entry.isEnabled },
                                set: { store.setEnabled($0, for: entry.id) }
                            ))
                            .labelsHidden()
                        }
                    }
                    .onDelete { offsets in
                        let idsToRemove = offsets.compactMap { index -> UUID? in
                            guard index >= 0 && index < store.entries.count else { return nil }
                            return store.entries[index].id
                        }
                        for id in idsToRemove {
                            store.remove(id: id)
                        }
                    }
                }
            }
        }
        .navigationTitle(embedsNavigationTitle ? "AI 术语词典" : "播放增强")
    }
}

/// Persisted 5-band audio equalizer preferences bridged to `AudioEqualizerEngine`.
@MainActor
@Observable
public final class AudioEqualizerPreferencesStore {
    public static let shared = AudioEqualizerPreferencesStore()

    private static let storageKey = "plozz.pm.audio_eq.v1"
    @ObservationIgnored private let defaults: UserDefaults

    public var config: AudioEqualizerConfig {
        didSet {
            engine.updateConfig(config)
            if let data = try? JSONEncoder().encode(config) {
                defaults.set(data, forKey: Self.storageKey)
            }
        }
    }

    @ObservationIgnored public let engine: AudioEqualizerEngine

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let loaded: AudioEqualizerConfig
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode(AudioEqualizerConfig.self, from: data) {
            loaded = decoded
        } else {
            loaded = AudioEqualizerConfig()
        }
        self.config = loaded
        self.engine = AudioEqualizerEngine(config: loaded)
    }

    public func selectPreset(_ preset: AudioEqualizerPreset) {
        var next = config
        next.selectPreset(preset)
        config = next
    }

    public func setBandGain(_ gainDB: Float, bandIndex: Int) {
        var next = config
        next.setGainDB(gainDB, forBand: bandIndex)
        config = next
    }
}

/// Interactive 5-band Audio Equalizer editor for Settings and Player Tools.
public struct AudioEqualizerSettingsView: View {
    private let embedsNavigationTitle: Bool
    @State private var store = AudioEqualizerPreferencesStore.shared

    public init(embedsNavigationTitle: Bool = true) {
        self.embedsNavigationTitle = embedsNavigationTitle
    }

    public var body: some View {
        List {
            Section("音效预设") {
                Toggle("启用均衡器", isOn: Binding(
                    get: { store.config.isEnabled },
                    set: { enabled in
                        var next = store.config
                        next.isEnabled = enabled
                        store.config = next
                    }
                ))

                Picker("预设", selection: Binding(
                    get: { store.config.preset },
                    set: { store.selectPreset($0) }
                )) {
                    ForEach(AudioEqualizerPreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
            }

            Section("频段微调") {
                ForEach(store.config.bands) { band in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(band.label)
                                .font(.subheadline.weight(.medium))
                            Spacer()
                            Text(String(format: "%+.1f dB", band.gainDB))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: Binding(
                                get: { Double(band.gainDB) },
                                set: { store.setBandGain(Float($0), bandIndex: band.id) }
                            ),
                            in: -12.0...12.0,
                            step: 0.5
                        )
                        .disabled(!store.config.isEnabled)
                    }
                }
            }
        }
        .navigationTitle(embedsNavigationTitle ? "音频均衡器" : "播放增强")
    }
}

/// Unified player enhancement tools sheet bridging Danmaku Heatmap, AI Transcript,
/// AI Glossary, Audio EQ, Sleep Timer, A-B Loop, and Quick Video Notes (P17).
public struct PlozziOSPlayerToolsSheet: View {
    public enum ToolTab: String, CaseIterable, Identifiable {
        case transcript = "字幕文稿"
        case heatmap = "高能弹幕"
        case equalizer = "均衡器"
        case glossary = "术语词典"
        case timerAndLoop = "定时/循环"

        public var id: String { rawValue }
    }

    public let mediaID: String
    public let mediaTitle: String
    public let currentTime: TimeInterval
    public let duration: TimeInterval
    public let onSeekTo: (TimeInterval) -> Void
    public let onDismiss: () -> Void

    @State private var selectedTab: ToolTab = .transcript
    @State private var heatmap: DanmakuHeatmapData = .empty
    @State private var isLoadingHeatmap = false
    @State private var quickNoteText = ""
    @State private var quickNoteSaved = false
    @State private var showingSleepTimer = false
    @State private var showingABLoop = false

    public init(
        mediaID: String,
        mediaTitle: String,
        currentTime: TimeInterval,
        duration: TimeInterval,
        onSeekTo: @escaping (TimeInterval) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.mediaID = mediaID
        self.mediaTitle = mediaTitle
        self.currentTime = currentTime
        self.duration = duration
        self.onSeekTo = onSeekTo
        self.onDismiss = onDismiss
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(ToolTab.allCases) { tab in
                            Button(tab.rawValue) {
                                selectedTab = tab
                            }
                            .buttonStyle(.bordered)
                            .tint(selectedTab == tab ? .accentColor : .secondary)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }

                Divider()

                Group {
                    switch selectedTab {
                    case .transcript:
                        AISubtitleTranscriptView(
                            currentTime: currentTime,
                            onSeek: { seconds in
                                onSeekTo(seconds)
                                onDismiss()
                            }
                        )
                    case .heatmap:
                        heatmapSection
                    case .equalizer:
                        AudioEqualizerSettingsView(embedsNavigationTitle: false)
                    case .glossary:
                        AISubtitleGlossarySettingsView(embedsNavigationTitle: false)
                    case .timerAndLoop:
                        timerLoopAndNoteSection
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .navigationTitle("播放增强")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", action: onDismiss)
                }
            }
            .task(id: mediaID) {
                await loadDanmakuHeatmap()
            }
        }
    }

    private var heatmapSection: some View {
        List {
            Section("弹幕热力图") {
                if isLoadingHeatmap {
                    ProgressView("加载弹幕热力图...")
                } else if heatmap.buckets.isEmpty {
                    Text("暂无弹幕热力数据")
                        .foregroundStyle(.secondary)
                } else {
                    DanmakuHeatmapBarView(
                        heatmap: heatmap,
                        currentTime: currentTime,
                        onSeek: { target in
                            onSeekTo(target)
                            onDismiss()
                        }
                    )
                    .padding(.vertical, 6)
                }
            }

            if !heatmap.peaks.isEmpty {
                Section("高能节点") {
                    ForEach(heatmap.peaks) { peak in
                        Button {
                            onSeekTo(peak.timeSeconds)
                            onDismiss()
                        } label: {
                            HStack {
                                Text(formatTime(peak.timeSeconds))
                                    .font(.subheadline.monospacedDigit().weight(.semibold))
                                if let sample = peak.sampleText {
                                    Text(sample)
                                        .font(.subheadline)
                                        .lineLimit(1)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text("\(peak.commentCount) 条")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                }
            }
        }
    }

    private var timerLoopAndNoteSection: some View {
        List {
            Section("快速视频笔记") {
                HStack {
                    TextField("记录当前画面要点...", text: $quickNoteText)
                    Button("保存") {
                        let trimmed = quickNoteText.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        PersonalMediaRecordsStore.shared.addNote(
                            mediaID: mediaID,
                            mediaTitle: mediaTitle,
                            timestampSeconds: currentTime,
                            content: trimmed
                        )
                        quickNoteText = ""
                        quickNoteSaved = true
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(PersonalMediaButtonTheme.primaryBlue)
                    .foregroundStyle(.white)
                    .disabled(quickNoteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if quickNoteSaved {
                    Text("已保存到记录中心（\(formatTime(currentTime))）")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }

            Section("定时与循环") {
                Button {
                    showingSleepTimer = true
                } label: {
                    Label("睡眠定时器", systemImage: "moon.zzz")
                }
                Button {
                    showingABLoop = true
                } label: {
                    Label("A-B 循环与片段", systemImage: "repeat")
                }
            }
        }
        .sheet(isPresented: $showingSleepTimer) {
            SleepTimerSheetView()
        }
        .sheet(isPresented: $showingABLoop) {
            ABLoopControlsView(
                mediaID: mediaID,
                currentTime: currentTime,
                onSeekTo: { target in
                    showingABLoop = false
                    onSeekTo(target)
                    onDismiss()
                }
            )
        }
    }

    private func loadDanmakuHeatmap() async {
        isLoadingHeatmap = true
        defer { isLoadingHeatmap = false }
        let settings = DanmakuSettingsStore.shared.settings
        guard settings.isOverlayActive,
              settings.useBuiltInDanmaku || settings.apiEndpoints.contains(where: \.isEnabled) else {
            heatmap = .empty
            return
        }
        let comments = await DanmakuService.shared.loadDanmaku(
            title: mediaTitle,
            fileName: mediaTitle,
            settings: settings
        )
        guard !Task.isCancelled else { return }
        let effectiveDuration = duration > 0 ? duration : (comments.last?.timeSeconds ?? 0)
        heatmap = DanmakuHeatmapGenerator.generate(
            from: comments,
            duration: effectiveDuration
        )
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds)
        let mins = total / 60
        let secs = total % 60
        return String(format: "%02d:%02d", mins, secs)
    }
}
#endif
