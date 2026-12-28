import SwiftUI
import CoreUI
import MediaTransportCore
import MediaTransportCloudDrive
import Network
import Darwin
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

private struct PlozzDebugLogsResponse: Codable {
    let device: String
    let appVersion: String
    let count: Int
    let earliestSeq: Int
    let latestSeq: Int
    let hasGap: Bool
    let entries: [PlozzDebugLogEntry]
}

private struct PlozzDebugHealthResponse: Codable {
    let status: String
    let ip: String
    let logCount: Int
    let connectedProviders: [String]
}

@MainActor
public final class PlozzLiveDebugServer: ObservableObject {
    public static let shared = PlozzLiveDebugServer()

    @Published public private(set) var isRunning = false
    @Published public private(set) var port: UInt16 = 8765
    @Published public private(set) var ipAddress = "127.0.0.1"
    @Published public private(set) var sessionToken: String = PlozzLiveDebugServer.makeSessionToken()
    @Published public private(set) var lastError: String?

    private var listener: NWListener?
    private var listenerGeneration = 0

    private static func makeSessionToken() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))
    }

    private init() {
        ipAddress = Self.wifiAddress() ?? "127.0.0.1"
    }

    public func start() {
        guard listener == nil else { return }
        lastError = nil
        ipAddress = Self.wifiAddress() ?? "127.0.0.1"
        sessionToken = Self.makeSessionToken()
        start(port: 8765)
    }

    private func start(port candidate: UInt16) {
        guard candidate <= 8775, let nwPort = NWEndpoint.Port(rawValue: candidate) else {
            isRunning = false
            lastError = "端口 8765-8775 均不可用"
            return
        }
        do {
            let server = try NWListener(using: .tcp, on: nwPort)
            listenerGeneration += 1
            let generation = listenerGeneration
            let token = sessionToken
            listener = server
            port = candidate
            server.newConnectionHandler = { connection in
                connection.start(queue: .global(qos: .utility))
                Self.handle(connection, expectedToken: token, buffer: Data())
            }
            server.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    let resolvedIP = Self.wifiAddress() ?? "127.0.0.1"
                    Task { @MainActor in
                        guard let self, self.listenerGeneration == generation else { return }
                        self.ipAddress = resolvedIP
                        self.port = candidate
                        self.isRunning = true
                        self.lastError = nil
                        plozzDebugLog("调试", "局域网实时调试服务已启动", meta: ["port": String(candidate)])
                    }
                case .failed(let error):
                    let message = error.localizedDescription
                    Task { @MainActor in
                        guard let self, self.listenerGeneration == generation else { return }
                        self.listener?.cancel()
                        self.listener = nil
                        self.isRunning = false
                        if candidate < 8775 {
                            self.start(port: candidate + 1)
                        } else {
                            self.lastError = message
                        }
                    }
                case .cancelled:
                    Task { @MainActor in
                        guard let self, self.listenerGeneration == generation else { return }
                        self.listener = nil
                        self.isRunning = false
                    }
                default:
                    break
                }
            }
            server.start(queue: .global(qos: .utility))
        } catch {
            if candidate < 8775 {
                start(port: candidate + 1)
            } else {
                isRunning = false
                lastError = error.localizedDescription
            }
        }
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
    }

    nonisolated private static func handle(_ connection: NWConnection, expectedToken: String, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32_768) { data, _, isComplete, error in
            var accumulated = buffer
            if let data {
                accumulated.append(data)
            }
            guard error == nil, accumulated.count <= 32_768 else {
                connection.cancel()
                return
            }
            let delimiter = Data("\r\n\r\n".utf8)
            guard let headerEnd = accumulated.range(of: delimiter) else {
                if isComplete {
                    connection.cancel()
                } else {
                    handle(connection, expectedToken: expectedToken, buffer: accumulated)
                }
                return
            }

            let headString = String(decoding: accumulated[..<headerEnd.lowerBound], as: UTF8.self)
            let lines = headString.components(separatedBy: "\r\n")
            guard let first = lines.first else {
                connection.cancel()
                return
            }
            let parts = first.split(separator: " ")
            let method = parts.first.map(String.init) ?? "GET"
            let path = parts.dropFirst().first.map(String.init) ?? "/"

            let comps = URLComponents(string: "http://local\(path)")
            let query = comps?.queryItems ?? []
            func queryValue(_ key: String) -> String? { query.first(where: { $0.name == key })?.value }

            let headerToken = lines.dropFirst().compactMap { line -> String? in
                let kv = line.split(separator: ":", maxSplits: 1)
                guard kv.count == 2,
                      kv[0].trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("X-Plozz-Debug-Token") == .orderedSame else {
                    return nil
                }
                return kv[1].trimmingCharacters(in: .whitespaces)
            }.first

            let suppliedToken = queryValue("token") ?? headerToken
            guard suppliedToken == expectedToken else {
                let denied = Data("{\"error\":\"unauthorized\"}".utf8)
                let header = "HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(denied.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(header.utf8) + denied, completion: .contentProcessed { _ in connection.cancel() })
                return
            }

            Task {
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                let body: Data
                let contentType: String

                if path.hasPrefix("/health") {
                    let count = await PlozzDebugLogStore.shared.sequenceBounds().total
                    let accounts = await CloudDriveAccountStore.shared.accounts()
                    let providers = accounts.map { "\($0.provider.rawValue):\($0.displayName)" }
                    let health = PlozzDebugHealthResponse(
                        status: "ok",
                        ip: Self.wifiAddress() ?? "127.0.0.1",
                        logCount: count,
                        connectedProviders: providers
                    )
                    body = (try? encoder.encode(health)) ?? Data("{}".utf8)
                    contentType = "application/json; charset=utf-8"
                } else if path.hasPrefix("/clear"), method == "POST" {
                    await PlozzDebugLogStore.shared.clear()
                    body = Data("{\"status\":\"cleared\"}".utf8)
                    contentType = "application/json; charset=utf-8"
                } else if path.hasPrefix("/logs") {
                    let since = Int(queryValue("since") ?? "0") ?? 0
                    let beforeSeq = queryValue("beforeSeq").flatMap(Int.init)
                    let limit = max(1, min(Int(queryValue("limit") ?? "200") ?? 200, 500))
                    let bounds = await PlozzDebugLogStore.shared.sequenceBounds()
                    let entries = await PlozzDebugLogStore.shared.entries(
                        since: since,
                        beforeSeq: beforeSeq,
                        category: queryValue("category"),
                        limit: limit
                    )
                    let hasGap = (since > 0 && bounds.earliest > since + 1)
                        || (beforeSeq == nil && bounds.total > entries.count && entries.first.map { $0.seq > bounds.earliest } == true)
                    let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
                    let payload = PlozzDebugLogsResponse(
                        device: Self.wifiAddress() ?? "iPhone",
                        appVersion: version,
                        count: entries.count,
                        earliestSeq: bounds.earliest,
                        latestSeq: entries.last?.seq ?? bounds.latest,
                        hasGap: hasGap,
                        entries: entries
                    )
                    body = (try? encoder.encode(payload)) ?? Data("{}".utf8)
                    contentType = "application/json; charset=utf-8"
                } else {
                    let escapedToken = expectedToken
                    let html = """
                    <!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width">
                    <style>body{background:#111;color:#eee;font:14px/1.5 ui-monospace,monospace;padding:16px}button{background:#247bfa;color:#fff;border:0;border-radius:6px;padding:6px 12px;cursor:pointer}pre{white-space:pre-wrap;word-break:break-word}</style>
                    <h2>Plozz Live Debug</h2>
                    <button onclick="fetch('/clear?token=\(escapedToken)',{method:'POST'}).then(u)">清空日志</button>
                    <pre id="l">Loading...</pre>
                    <script>const tok='\(escapedToken)';async function u(){try{let r=await fetch('/logs?token='+encodeURIComponent(tok));let x=await r.json();l.textContent=x.entries.map(e=>'['+e.seq+'] '+e.timestamp+' ['+e.category+'/'+e.level+'] '+e.message+(Object.keys(e.meta||{}).length?' | '+JSON.stringify(e.meta):'')).join('\\n')||'暂无日志';}catch(err){l.textContent=String(err);}}u();setInterval(u,2000);</script>
                    """
                    body = Data(html.utf8)
                    contentType = "text/html; charset=utf-8"
                }

                let header = "HTTP/1.1 200 OK\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                let response = Data(header.utf8) + body
                connection.send(content: response, completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }
    }

    nonisolated private static func wifiAddress() -> String? {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0, let first = addresses else { return nil }
        defer { freeifaddrs(addresses) }

        var fallback: String?
        for item in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = item.pointee.ifa_flags
            guard (flags & UInt32(IFF_UP)) != 0,
                  (flags & UInt32(IFF_LOOPBACK)) == 0,
                  let addrPtr = item.pointee.ifa_addr,
                  addrPtr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addrPtr, socklen_t(addrPtr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else {
                continue
            }
            let ip = String(cString: host)
            let name = String(cString: item.pointee.ifa_name)
            if name == "en0" { return ip }
            if name == "en1" || fallback == nil { fallback = ip }
        }
        return fallback
    }
}

public struct PlozzLiveDebugSheet: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var server = PlozzLiveDebugServer.shared
    @State private var entries: [PlozzDebugLogEntry] = []
    @State private var category = "全部"
    @State private var pushURL = ""
    @State private var pushEnabled = false
    @State private var copyToast: String?

    private let categories = ["全部", "搜盘", "转存", "登录", "播放"]

    public init() {}

    private var lanLogsURL: String {
        "http://\(server.ipAddress):\(server.port)/logs?token=\(server.sessionToken)"
    }

    public var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle("开启局域网实时调试服务", isOn: Binding(
                        get: { server.isRunning },
                        set: { $0 ? server.start() : server.stop() }
                    ))

                    if server.isRunning {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("电脑同 Wi-Fi 下直接访问或发给助手：")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(lanLogsURL)
                                .font(.footnote.monospaced())
                                #if os(iOS) || os(macOS)
                                .textSelection(.enabled)
                                #endif
                            HStack(spacing: 10) {
                                Button("复制调试地址") {
                                    copy(lanLogsURL)
                                    copyToast = "已复制调试地址"
                                }
                                .plozzActionButton()

                                Button("写入测试日志") {
                                    plozzDebugLog("调试", "手机端手动连通性测试", meta: ["ip": server.ipAddress])
                                    Task { await refresh() }
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                        .padding(.vertical, 4)
                    }

                    if let lastError = server.lastError {
                        Text(lastError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    if let copyToast {
                        Text(copyToast)
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                } header: {
                    Text("局域网日志服务（只保留脱敏诊断日志）")
                }

                Section("可选：主动推送到电脑") {
                    HStack {
                        TextField("http://192.168.1.10:8766/ingest", text: $pushURL)
                            #if os(iOS) || os(tvOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .autocorrectionDisabled()
                        Button(pushEnabled ? "停止" : "启用") {
                            if pushEnabled {
                                pushEnabled = false
                                Task { await PlozzDebugLogStore.shared.setPushTargetURL(nil) }
                            } else if let url = URL(string: pushURL.trimmingCharacters(in: .whitespacesAndNewlines)) {
                                pushEnabled = true
                                Task { await PlozzDebugLogStore.shared.setPushTargetURL(url) }
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                }

                Section {
                    Picker("分类", selection: $category) {
                        ForEach(categories, id: \.self) { Text($0).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: category) { _, _ in
                        Task { await refresh() }
                    }

                    HStack(spacing: 10) {
                        Button("复制全部日志") {
                            Task {
                                copy(await PlozzDebugLogStore.shared.exportText())
                                copyToast = "已复制全部脱敏日志"
                            }
                        }
                        .plozzActionButton()

                        Button("清空", role: .destructive) {
                            Task {
                                await PlozzDebugLogStore.shared.clear()
                                await refresh()
                            }
                        }
                        .buttonStyle(.bordered)
                    }

                    if entries.isEmpty {
                        Text("暂无日志，执行搜盘、登录或转存后会实时记录在这里。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(entries.reversed()) { entry in
                            VStack(alignment: .leading, spacing: 3) {
                                Text("[\(entry.seq)] [\(entry.category)/\(entry.level)] \(entry.message)")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(entry.level == "error" ? .red : .primary)
                                if !entry.meta.isEmpty {
                                    Text(entry.meta.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }.joined(separator: "  "))
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                } header: {
                    Text("实时日志（\(entries.count)）")
                }
            }
            .navigationTitle("实时远程调试")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task {
                if let savedPush = await PlozzDebugLogStore.shared.currentPushTargetURL() {
                    pushURL = savedPush.absoluteString
                    pushEnabled = true
                }
                while !Task.isCancelled {
                    await refresh()
                    try? await Task.sleep(for: .seconds(2))
                }
            }
        }
    }

    private func refresh() async {
        entries = await PlozzDebugLogStore.shared.entries(
            category: category == "全部" ? nil : category,
            limit: 200
        )
    }

    private func copy(_ value: String) {
        #if os(iOS)
        UIPasteboard.general.string = value
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        #endif
    }
}
