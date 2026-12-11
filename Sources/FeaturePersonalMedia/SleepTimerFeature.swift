import Foundation
import SwiftUI

/// Preset durations for the playback sleep timer (N11).
public enum SleepTimerPreset: Hashable, Codable, Identifiable, Sendable {
    case minutes15
    case minutes30
    case minutes45
    case minutes60
    case endOfEpisode
    case custom(minutes: Int)

    public static let standardPresets: [SleepTimerPreset] = [
        .minutes15, .minutes30, .minutes45, .minutes60, .endOfEpisode
    ]

    public var id: String {
        switch self {
        case .minutes15: return "15m"
        case .minutes30: return "30m"
        case .minutes45: return "45m"
        case .minutes60: return "60m"
        case .endOfEpisode: return "end_of_episode"
        case .custom(let m): return "custom_\(m)"
        }
    }

    public var displayName: String {
        switch self {
        case .minutes15: return "15 分钟"
        case .minutes30: return "30 分钟"
        case .minutes45: return "45 分钟"
        case .minutes60: return "60 分钟"
        case .endOfEpisode: return "播完当前集"
        case .custom(let m): return "\(max(1, m)) 分钟"
        }
    }

    public var durationSeconds: TimeInterval? {
        switch self {
        case .minutes15: return 15 * 60
        case .minutes30: return 30 * 60
        case .minutes45: return 45 * 60
        case .minutes60: return 60 * 60
        case .endOfEpisode: return nil
        case .custom(let m): return TimeInterval(max(1, m) * 60)
        }
    }
}

/// Thread-safe box to cancel a Task safely from `deinit` under Swift 6 strict concurrency.
internal final class CancellableTaskHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    func replace(with newTask: Task<Void, Never>?) {
        lock.lock()
        let old = task
        task = newTask
        lock.unlock()
        old?.cancel()
    }

    func cancel() {
        replace(with: nil)
    }

    deinit {
        cancel()
    }
}

/// Sleep timer controller supporting fixed presets, end-of-episode stop, and smooth audio fade-out (N11).
@MainActor
public final class SleepTimerController: ObservableObject {
    public static let shared = SleepTimerController()

    @Published public private(set) var activePreset: SleepTimerPreset?
    @Published public private(set) var remainingSeconds: TimeInterval = 0
    @Published public private(set) var isWaitingForEpisodeEnd: Bool = false
    @Published public private(set) var currentVolumeFactor: Float = 1.0

    public var fadeOutDurationSeconds: TimeInterval = 15.0
    public var onVolumeFactorChange: ((Float) -> Void)?
    public var onTimerExpired: (() -> Void)?

    private let tickHandle = CancellableTaskHandle()

    public init() {}

    public var isActive: Bool {
        activePreset != nil
    }

    public var formattedRemaining: String {
        if isWaitingForEpisodeEnd {
            return "播完本集"
        }
        let total = max(0, Int(remainingSeconds.rounded(.up)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    /// Starts the sleep timer with the chosen preset.
    public func start(preset: SleepTimerPreset) {
        tickHandle.cancel()
        activePreset = preset
        currentVolumeFactor = 1.0
        onVolumeFactorChange?(1.0)

        if let seconds = preset.durationSeconds {
            isWaitingForEpisodeEnd = false
            remainingSeconds = seconds
            startCountdownLoop()
        } else {
            isWaitingForEpisodeEnd = true
            remainingSeconds = 0
        }
    }

    /// Extends an active countdown timer by `minutes` (or starts a custom timer if inactive).
    public func extend(minutes: Int) {
        let added = TimeInterval(max(1, minutes) * 60)
        if isActive && !isWaitingForEpisodeEnd {
            remainingSeconds += added
            if currentVolumeFactor < 1.0 && remainingSeconds > fadeOutDurationSeconds {
                currentVolumeFactor = 1.0
                onVolumeFactorChange?(1.0)
            }
        } else {
            start(preset: .custom(minutes: max(1, minutes)))
        }
    }

    /// Cancels the active sleep timer and restores full audio volume factor.
    public func cancel() {
        tickHandle.cancel()
        activePreset = nil
        remainingSeconds = 0
        isWaitingForEpisodeEnd = false
        if currentVolumeFactor != 1.0 {
            currentVolumeFactor = 1.0
            onVolumeFactorChange?(1.0)
        }
    }

    /// Call when the active episode finishes playback; triggers expiration when in `.endOfEpisode` mode.
    public func notifyEpisodeEnded() {
        guard isWaitingForEpisodeEnd else { return }
        expireTimer()
    }

    /// Advances the countdown deterministically by `elapsedSeconds` (used by ticker and unit tests).
    public func tick(elapsedSeconds: TimeInterval = 1.0) {
        guard isActive, !isWaitingForEpisodeEnd, elapsedSeconds.isFinite, elapsedSeconds > 0 else { return }
        remainingSeconds = max(0, remainingSeconds - elapsedSeconds)

        if remainingSeconds <= 0 {
            expireTimer()
            return
        }

        let fadeWindow = max(0, fadeOutDurationSeconds)
        if fadeWindow > 0 && remainingSeconds <= fadeWindow {
            let linear = Float(max(0.0, min(1.0, remainingSeconds / fadeWindow)))
            // Gentle ease-in-out curve for smooth perceived loudness fade.
            let smooth = linear * linear * (3.0 - 2.0 * linear)
            if abs(smooth - currentVolumeFactor) > 0.005 {
                currentVolumeFactor = smooth
                onVolumeFactorChange?(smooth)
            }
        } else if currentVolumeFactor != 1.0 {
            currentVolumeFactor = 1.0
            onVolumeFactorChange?(1.0)
        }
    }

    private func startCountdownLoop() {
        let task = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    self?.tick(elapsedSeconds: 1.0)
                }
            }
        }
        tickHandle.replace(with: task)
    }

    private func expireTimer() {
        tickHandle.cancel()
        currentVolumeFactor = 0.0
        onVolumeFactorChange?(0.0)
        activePreset = nil
        remainingSeconds = 0
        isWaitingForEpisodeEnd = false
        onTimerExpired?()
    }
}

/// Compact floating pill showing live sleep timer countdown in the player HUD.
public struct SleepTimerCountdownPill: View {
    @ObservedObject private var controller: SleepTimerController
    public var onTap: () -> Void

    public init(controller: SleepTimerController = .shared, onTap: @escaping () -> Void = {}) {
        self.controller = controller
        self.onTap = onTap
    }

    public var body: some View {
        if controller.isActive {
            Button(action: onTap) {
                HStack(spacing: 5) {
                    Image(systemName: "moon.zzz.fill")
                        .font(.caption2)
                    Text(controller.formattedRemaining)
                        .font(.caption2.monospacedDigit().weight(.semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.black.opacity(0.55), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("睡眠定时：\(controller.formattedRemaining)")
        }
    }
}

/// Configuration sheet for selecting sleep timer presets or custom durations (N11).
public struct SleepTimerSheetView: View {
    @ObservedObject private var controller: SleepTimerController
    @Environment(\.dismiss) private var dismiss
    @State private var customMinutes: Int = 20

    public init(controller: SleepTimerController = .shared) {
        self.controller = controller
    }

    public var body: some View {
        NavigationStack {
            List {
                if controller.isActive {
                    Section("当前定时") {
                        HStack {
                            Label("剩余时间", systemImage: "moon.zzz.fill")
                            Spacer()
                            Text(controller.formattedRemaining)
                                .font(.headline.monospacedDigit())
                                .foregroundStyle(Color.accentColor)
                        }
                        if !controller.isWaitingForEpisodeEnd {
                            Button {
                                controller.extend(minutes: 15)
                            } label: {
                                Label("延长 15 分钟", systemImage: "plus.circle")
                            }
                        }
                        Button(role: .destructive) {
                            controller.cancel()
                            dismiss()
                        } label: {
                            Label("取消定时", systemImage: "xmark.circle")
                        }
                    }
                }

                Section("定时关闭") {
                    ForEach(SleepTimerPreset.standardPresets) { preset in
                        Button {
                            controller.start(preset: preset)
                            dismiss()
                        } label: {
                            HStack {
                                Text(preset.displayName)
                                    .foregroundStyle(.primary)
                                Spacer()
                                if controller.activePreset == preset {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                    }
                }

                Section("自定义时长") {
                    #if !os(tvOS)
                    Stepper("定时 \(customMinutes) 分钟", value: $customMinutes, in: 5...180, step: 5)
                    #else
                    HStack {
                        Text("定时 \(customMinutes) 分钟")
                        Spacer()
                        Button("-5 分") { customMinutes = max(5, customMinutes - 5) }
                        Button("+5 分") { customMinutes = min(180, customMinutes + 5) }
                    }
                    #endif
                    Button("开始 \(customMinutes) 分钟定时") {
                        controller.start(preset: .custom(minutes: customMinutes))
                        dismiss()
                    }
                }
            }
            .navigationTitle("睡眠定时")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}
