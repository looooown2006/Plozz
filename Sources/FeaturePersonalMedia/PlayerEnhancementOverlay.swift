import SwiftUI
import FeatureAppleAI
import FeatureDanmaku
#if canImport(UIKit)
import UIKit
#endif

/// Composable, gesture-safe overlay attached to `PlozziOSPlayerView` and `DirectMediaPlayerSheet` (P13 / P072):
/// - Danmaku rendering (`DanmakuOverlayView`) with cancellation-safe reload
/// - Apple on-device AI subtitles (`AISubtitleOverlayView`)
/// - Smoothly mounted opening animation with cancellable handle (B076 / Codex #6)
/// - Cancellation-safe `@GestureState` long-press speed boost (B078 / Codex #5)
/// - Configurable gesture sensitivity & double-tap seconds (`GestureCustomizationStore`, N076)
/// - One-tap timestamped bookmark capture (`QuickBookmarkClipCapture`, N083)
/// - Screen lock, aspect ratio switcher, sleep timer pill, AB loop trigger, intro/outro skip
public struct PlayerEnhancementOverlay: View {
    public let mediaID: String
    public let mediaTitle: String
    public let currentTime: TimeInterval
    public let duration: TimeInterval
    public let isPaused: Bool
    public let seriesID: String?
    public let enableTouchGestures: Bool

    public let onSetPlaybackSpeed: (Double) -> Void
    public let onSeekBy: ((TimeInterval) -> Void)?
    public let onSeekTo: ((TimeInterval) -> Void)?
    public let onTogglePlayPause: (() -> Void)?
    public let onAspectRatioChange: ((PlayerAspectRatioMode) -> Void)?
    public let onVolumeChange: ((Float) -> Void)?

    @ObservedObject private var prefs = PersonalMediaPreferencesStore.shared
    @ObservedObject private var gestureStore = GestureCustomizationStore.shared
    @ObservedObject private var danmakuStore = DanmakuSettingsStore.shared
    @ObservedObject private var aiSubtitleManager = AppleAISubtitleManager.shared
    @ObservedObject private var sleepTimer: SleepTimerController
    @ObservedObject private var abLoopStore: ABLoopAndClipsStore
    @ObservedObject private var introOutroEngine: IntroOutroSkipEngine
    @Environment(\.scenePhase) private var scenePhase

    @State private var danmakuComments: [DanmakuComment] = []
    @State private var showingQuickNoteSheet = false
    @State private var showingSleepTimerSheet = false
    @State private var showingABLoopSheet = false
    @State private var quickNoteText = ""
    @State private var quickNoteTags = ""
    @State private var isScreenLocked = false
    @State private var aspectRatioMode: PlayerAspectRatioMode = .fit

    // Brightness & speed session state
    @State private var originalSystemBrightness: CGFloat?
    @State private var appliedDefaultSpeedMediaID: String?
    @State private var currentAppliedSpeed: Double = 1.0
    @State private var isLongPressBoosting = false
    #if os(iOS)
    @GestureState private var gestureLongPressActive = false
    @State private var activeVerticalDragSide: VerticalDragSide?
    @State private var dragStartValue: Double = 0.5
    @State private var simulatedVolume: Double = 0.7
    #endif

    // Opening animation & HUD task handles (B076 / Codex #6)
    @State private var openingAnimationMediaID: String?
    @State private var isShowingOpeningVeil = false
    @State private var openingVeilOpacity: Double = 0.0
    @State private var openingVeilTask: Task<Void, Never>?
    @State private var hudIcon: String?
    @State private var hudText: String?
    @State private var hudProgress: Double?
    @State private var hudHideTask: Task<Void, Never>?

    private enum VerticalDragSide {
        case leftBrightness
        case rightVolume
    }

    public init(
        mediaID: String,
        mediaTitle: String,
        currentTime: TimeInterval,
        isPaused: Bool,
        onSetPlaybackSpeed: @escaping (Double) -> Void = { _ in },
        duration: TimeInterval = 0,
        seriesID: String? = nil,
        enableTouchGestures: Bool = true,
        sleepTimer: SleepTimerController = .shared,
        abLoopStore: ABLoopAndClipsStore = .shared,
        introOutroEngine: IntroOutroSkipEngine = .shared,
        onSeekBy: ((TimeInterval) -> Void)? = nil,
        onSeekTo: ((TimeInterval) -> Void)? = nil,
        onTogglePlayPause: (() -> Void)? = nil,
        onAspectRatioChange: ((PlayerAspectRatioMode) -> Void)? = nil,
        onVolumeChange: ((Float) -> Void)? = nil
    ) {
        self.mediaID = mediaID
        self.mediaTitle = mediaTitle
        self.currentTime = currentTime
        self.duration = duration
        self.isPaused = isPaused
        self.seriesID = seriesID
        self.enableTouchGestures = enableTouchGestures
        self.onSetPlaybackSpeed = onSetPlaybackSpeed
        self.sleepTimer = sleepTimer
        self.abLoopStore = abLoopStore
        self.introOutroEngine = introOutroEngine
        self.onSeekBy = onSeekBy
        self.onSeekTo = onSeekTo
        self.onTogglePlayPause = onTogglePlayPause
        self.onAspectRatioChange = onAspectRatioChange
        self.onVolumeChange = onVolumeChange
    }

    public var body: some View {
        ZStack {
            nonInteractiveMediaLayers
            #if os(iOS)
            if enableTouchGestures && !isScreenLocked {
                gestureLayer
            }
            #endif
            feedbackOverlays
            if isScreenLocked {
                lockedOverlay
            } else {
                controlsLayer
            }
        }
        .onAppear(perform: handleAppear)
        .onDisappear(perform: handleDisappear)
        .onChange(of: scenePhase) { _, newPhase in
            #if canImport(UIKit) && os(iOS)
            if newPhase == .background || newPhase == .inactive {
                restoreBrightnessTemporarily()
            } else if newPhase == .active {
                applyBrightnessOnEnter()
                sleepTimer.syncWithWallClock()
            }
            #endif
        }
        #if os(iOS)
        .onChange(of: gestureLongPressActive) { _, isActive in
            syncLongPressBoost(active: isActive)
        }
        #endif
        .onChange(of: currentTime) { _, newTime in
            evaluatePlaybackAutomation(at: newTime)
        }
        .task(id: mediaID) {
            await loadEpisodeOverlays()
        }
        .sheet(isPresented: $showingQuickNoteSheet) {
            quickNoteSheet
        }
        .sheet(isPresented: $showingSleepTimerSheet) {
            SleepTimerSheetView(controller: sleepTimer)
        }
        .sheet(isPresented: $showingABLoopSheet) {
            ABLoopControlsView(
                mediaID: mediaID,
                currentTime: currentTime,
                store: abLoopStore,
                onSeekTo: { target in
                    onSeekTo?(target)
                }
            )
        }
    }

    // MARK: - Sub-layers (Xcode 26.3 Fast Type-Checking)

    @ViewBuilder
    private var nonInteractiveMediaLayers: some View {
        DanmakuOverlayView(
            comments: danmakuComments,
            currentTime: currentTime,
            isPaused: isPaused,
            store: danmakuStore
        )
        .allowsHitTesting(false)

        AISubtitleOverlayView(manager: aiSubtitleManager)
            .allowsHitTesting(false)

        if isShowingOpeningVeil {
            openingAnimationVeil
                .opacity(openingVeilOpacity)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var feedbackOverlays: some View {
        if let hudText {
            hudFeedbackBadge(icon: hudIcon, text: hudText, progress: hudProgress)
                .allowsHitTesting(false)
                .transition(.opacity)
        }

        if isLongPressBoosting {
            let activeBoost = max(prefs.playback.longPressBoostSpeed, gestureStore.config.longPressHoldSpeed)
            VStack {
                HStack(spacing: 6) {
                    Image(systemName: "forward.fill")
                    Text(String(format: "%.1fx 倍速中", activeBoost))
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.black.opacity(0.65), in: Capsule())
                .padding(.top, 20)
                Spacer()
            }
            .allowsHitTesting(false)
        }
    }

    // MARK: - Controls & Lock Layers

    private var lockedOverlay: some View {
        ZStack(alignment: .leading) {
            Color.black.opacity(0.001)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                #if os(iOS)
                .onTapGesture {
                    showHUD(icon: "lock.fill", text: "屏幕已锁定")
                }
                #endif

            Button {
                isScreenLocked = false
                showHUD(icon: "lock.open.fill", text: "已解锁")
            } label: {
                Image(systemName: "lock.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(12)
                    .background(.black.opacity(0.6), in: Circle())
            }
            .buttonStyle(.plain)
            .padding(.leading, 20)
            .accessibilityLabel("解除锁屏")
        }
    }

    private var controlsLayer: some View {
        VStack {
            HStack(alignment: .top) {
                statusPillsColumn
                    .padding(.leading, 64)
                    .padding(.top, 16)

                Spacer()

                quickActionsPillBar
                    .padding(.trailing, 16)
                    .padding(.top, 16)
            }

            Spacer()

            if let prompt = introOutroEngine.activePrompt {
                HStack {
                    Spacer()
                    IntroOutroSkipButtonView(
                        prompt: prompt,
                        onSkip: { target in
                            introOutroEngine.markSkipped(prompt.kind)
                            onSeekTo?(target)
                            showHUD(icon: "forward.end.fill", text: prompt.kind.buttonTitle)
                        },
                        onDismiss: {
                            introOutroEngine.dismissPrompt()
                        }
                    )
                    .padding(.trailing, 20)
                    .padding(.bottom, 76)
                }
            }
        }
    }

    private var statusPillsColumn: some View {
        VStack(alignment: .leading, spacing: 6) {
            if prefs.playback.aiFrameInterpolationEnabled &&
                AppleFrameInterpolationSession.shouldThrottleForThermalOrPower() {
                Label("已省电暂停插帧", systemImage: "thermometer.medium")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.black.opacity(0.55), in: Capsule())
            }

            SleepTimerCountdownPill(controller: sleepTimer) {
                showingSleepTimerSheet = true
            }

            if abLoopStore.isLoopActive(for: mediaID),
               let a = abLoopStore.pointA,
               let b = abLoopStore.pointB {
                Button {
                    showingABLoopSheet = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "repeat")
                        Text("AB \(MediaClipMarker.formatTime(a))-\(MediaClipMarker.formatTime(b)) · \(abLoopStore.currentRepeatCount)")
                    }
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.yellow)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.black.opacity(0.55), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var quickActionsPillBar: some View {
        let enabled = prefs.playback.enabledPlayerButtons
        return HStack(spacing: 8) {
            if danmakuStore.settings.showDanmakuButton, enabled.contains(.danmaku) {
                quickActionButton(
                    icon: danmakuStore.settings.isOverlayActive ? "captions.bubble.fill" : "captions.bubble",
                    active: danmakuStore.settings.isOverlayActive,
                    label: "弹幕"
                ) {
                    danmakuStore.settings.isOverlayActive.toggle()
                }
            }

            if enabled.contains(.aiSubtitle) {
                quickActionButton(
                    icon: "sparkles.rectangle.stack",
                    active: aiSubtitleManager.isRecognizing,
                    label: "AI 字幕"
                ) {
                    if aiSubtitleManager.isRecognizing {
                        aiSubtitleManager.stopLiveRecognition()
                    } else {
                        aiSubtitleManager.startLiveRecognition()
                    }
                }
            }

            if enabled.contains(.frameInterpolation) {
                quickActionButton(
                    icon: "wand.and.stars",
                    active: prefs.playback.aiFrameInterpolationEnabled,
                    label: "AI 插帧"
                ) {
                    prefs.playback.aiFrameInterpolationEnabled.toggle()
                }
            }

            if enabled.contains(.aspectRatio) {
                quickActionButton(
                    icon: "aspectratio",
                    active: aspectRatioMode != .fit,
                    label: "画面比例"
                ) {
                    aspectRatioMode = aspectRatioMode.next
                    onAspectRatioChange?(aspectRatioMode)
                    showHUD(icon: "aspectratio", text: "比例：\(aspectRatioMode.rawValue)")
                }
            }

            if enabled.contains(.sleepTimer) {
                quickActionButton(
                    icon: sleepTimer.isActive ? "moon.zzz.fill" : "moon.zzz",
                    active: sleepTimer.isActive,
                    label: "睡眠定时"
                ) {
                    showingSleepTimerSheet = true
                }
            }

            if enabled.contains(.abLoop) {
                quickActionButton(
                    icon: "repeat",
                    active: abLoopStore.isLoopActive(for: mediaID),
                    label: "AB 循环"
                ) {
                    showingABLoopSheet = true
                }
            }

            if enabled.contains(.videoNote) {
                quickActionButton(
                    icon: "note.text.badge.plus",
                    active: false,
                    label: "视频笔记"
                ) {
                    showingQuickNoteSheet = true
                }
            }

            if enabled.contains(.screenLock) {
                quickActionButton(
                    icon: "lock",
                    active: isScreenLocked,
                    label: "锁屏"
                ) {
                    isScreenLocked = true
                    showHUD(icon: "lock.fill", text: "已锁屏")
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.black.opacity(0.45), in: Capsule())
    }

    // MARK: - iOS Non-Conflicting Gesture HUD

    #if os(iOS)
    private var gestureLayer: some View {
        GeometryReader { geo in
            Color.clear
                .contentShape(Rectangle())
                .simultaneousGesture(doubleTapGesture(width: geo.size.width))
                .simultaneousGesture(longPressSpeedGesture)
                .simultaneousGesture(verticalControlDragGesture(size: geo.size))
        }
    }

    private func doubleTapGesture(width: CGFloat) -> some Gesture {
        SpatialTapGesture(count: 2)
            .onEnded { value in
                let safeWidth = max(1, width)
                let ratio = value.location.x / safeWidth
                let rewindSec = prefs.playback.rewindSeconds
                let forwardSec = prefs.playback.forwardSeconds
                if ratio < 0.33 {
                    onSeekBy?(-TimeInterval(rewindSec))
                    showHUD(icon: Self.skipSymbolName(seconds: rewindSec, isForward: false), text: "快退 \(rewindSec) 秒")
                } else if ratio > 0.67 {
                    onSeekBy?(TimeInterval(forwardSec))
                    showHUD(icon: Self.skipSymbolName(seconds: forwardSec, isForward: true), text: "快进 \(forwardSec) 秒")
                } else if let onTogglePlayPause {
                    onTogglePlayPause()
                    showHUD(icon: isPaused ? "play.fill" : "pause.fill", text: isPaused ? "继续播放" : "已暂停")
                }
            }
    }

    private var longPressSpeedGesture: some Gesture {
        // Using @GestureState guarantees automatic reset on system gesture cancellation (B078 / Codex #5).
        LongPressGesture(minimumDuration: 0.35)
            .sequenced(before: DragGesture(minimumDistance: 0))
            .updating($gestureLongPressActive) { value, state, _ in
                if case .second(true, _) = value {
                    state = true
                }
            }
    }

    private func verticalControlDragGesture(size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 18)
            .onChanged { value in
                guard !isLongPressBoosting else { return }
                let dx = abs(value.translation.width)
                let dy = abs(value.translation.height)
                if activeVerticalDragSide == nil {
                    guard dy > dx * 1.35 else { return }
                    let isLeft = value.startLocation.x < size.width * 0.5
                    if isLeft && !gestureStore.config.verticalSwipeBrightnessEnabled { return }
                    if !isLeft && !gestureStore.config.verticalSwipeVolumeEnabled { return }
                    activeVerticalDragSide = isLeft ? .leftBrightness : .rightVolume
                    dragStartValue = isLeft ? Double(currentScreen()?.brightness ?? 0.5) : simulatedVolume
                }
                guard let side = activeVerticalDragSide else { return }
                let sensitivityFactor = max(0.5, min(2.0, gestureStore.config.edgeSwipeSensitivity))
                let baseSpan = max(140.0, size.height * 0.65) / sensitivityFactor
                let delta = Double(-value.translation.height / baseSpan)
                let clamped = max(0.0, min(1.0, dragStartValue + delta))
                switch side {
                case .leftBrightness:
                    currentScreen()?.brightness = CGFloat(clamped)
                    showHUD(icon: "sun.max.fill", text: "亮度 \(Int(clamped * 100))%", progress: clamped)
                case .rightVolume:
                    simulatedVolume = clamped
                    onVolumeChange?(Float(clamped))
                    showHUD(
                        icon: clamped <= 0.01 ? "speaker.slash.fill" : "speaker.wave.2.fill",
                        text: "音量 \(Int(clamped * 100))%",
                        progress: clamped
                    )
                }
            }
            .onEnded { _ in
                activeVerticalDragSide = nil
            }
    }

    private func syncLongPressBoost(active: Bool) {
        if active && !isLongPressBoosting {
            isLongPressBoosting = true
            let speed = max(prefs.playback.longPressBoostSpeed, gestureStore.config.longPressHoldSpeed)
            onSetPlaybackSpeed(speed)
        } else if !active && isLongPressBoosting {
            isLongPressBoosting = false
            onSetPlaybackSpeed(currentAppliedSpeed)
        }
    }
    #endif

    // MARK: - Lifecycle & Helpers

    private func handleAppear() {
        triggerOpeningAnimationIfEnabled()
        applyBrightnessOnEnter()
        if aiSubtitleManager.settings.autoEnableOnPlayback && !aiSubtitleManager.isRecognizing {
            aiSubtitleManager.startLiveRecognition()
        }
        if appliedDefaultSpeedMediaID != mediaID {
            appliedDefaultSpeedMediaID = mediaID
            currentAppliedSpeed = prefs.playback.defaultPlaybackSpeed
            if prefs.playback.defaultPlaybackSpeed != 1.0 {
                onSetPlaybackSpeed(prefs.playback.defaultPlaybackSpeed)
            }
        }
        introOutroEngine.beginEpisode(episodeID: mediaID)
    }

    private func handleDisappear() {
        hudHideTask?.cancel()
        hudHideTask = nil
        openingVeilTask?.cancel()
        openingVeilTask = nil
        isShowingOpeningVeil = false
        if isLongPressBoosting {
            isLongPressBoosting = false
            onSetPlaybackSpeed(currentAppliedSpeed)
        }
        restoreBrightnessOnExit()
        if aiSubtitleManager.isRecognizing {
            aiSubtitleManager.stopLiveRecognition()
        }
        if prefs.playback.clearVideoCacheOnClose {
            Task(priority: .utility) {
                await CacheManagementService.shared.clear(categories: [.videoPrecache])
            }
        }
    }

    private func loadEpisodeOverlays() async {
        danmakuComments = []
        if isLongPressBoosting {
            isLongPressBoosting = false
            onSetPlaybackSpeed(currentAppliedSpeed)
        }
        introOutroEngine.beginEpisode(episodeID: mediaID)
        let service = DanmakuService()
        let loaded = await service.loadDanmaku(
            title: mediaTitle,
            fileName: mediaTitle,
            settings: danmakuStore.settings
        )
        guard !Task.isCancelled else { return }
        danmakuComments = loaded

        let resolvedSeries = seriesID ?? mediaID
        _ = await introOutroEngine.fetchCloudMarkersIfNeeded(
            seriesID: resolvedSeries,
            episodeID: mediaID,
            cloudRecognitionEnabled: prefs.playback.cloudIntroOutroRecognition
        )
    }

    private var quickNoteSheet: some View {
        NavigationStack {
            Form {
                Section("当前时间点：\(formatTime(currentTime))") {
                    #if os(tvOS)
                    TextField("输入笔记内容", text: $quickNoteText)
                    #else
                    TextEditor(text: $quickNoteText)
                        .frame(minHeight: 120)
                    #endif
                }
                Section("标签（可选，逗号分隔）") {
                    TextField("例如：台词, 伏笔", text: $quickNoteTags)
                }
                Section {
                    Button {
                        _ = QuickBookmarkClipCapture.capture(
                            mediaID: mediaID,
                            mediaTitle: mediaTitle,
                            timestampSeconds: currentTime,
                            durationSeconds: duration,
                            alsoSaveClip: true
                        )
                        showingQuickNoteSheet = false
                        showHUD(icon: "bookmark.fill", text: "已保存瞬间书签")
                    } label: {
                        Label("一键保存瞬间书签（±5秒片段）", systemImage: "bookmark.circle")
                    }
                }
            }
            .navigationTitle("记录视频笔记")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showingQuickNoteSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let tags = quickNoteTags
                            .components(separatedBy: CharacterSet(charactersIn: ",，# "))
                        PersonalMediaRecordsStore.shared.addNote(
                            mediaID: mediaID,
                            mediaTitle: mediaTitle,
                            timestampSeconds: currentTime,
                            content: quickNoteText,
                            tags: tags
                        )
                        quickNoteText = ""
                        quickNoteTags = ""
                        showingQuickNoteSheet = false
                        showHUD(icon: "checkmark.circle.fill", text: "已保存笔记")
                    }
                    .disabled(quickNoteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func hudFeedbackBadge(icon: String?, text: String, progress: Double?) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                if let icon {
                    Image(systemName: icon)
                        .font(.subheadline.weight(.semibold))
                }
                Text(text)
                    .font(.subheadline.weight(.semibold).monospacedDigit())
            }
            if let progress {
                ProgressView(value: progress)
                    .tint(.white)
                    .frame(width: 120)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    @ViewBuilder
    private var openingAnimationVeil: some View {
        switch prefs.playback.openingAnimationStyle {
        case .transparent:
            Rectangle().fill(.ultraThinMaterial).ignoresSafeArea()
        case .cinemaFade:
            Color.black.ignoresSafeArea()
        case .minimal:
            Color.black.opacity(0.45).ignoresSafeArea()
        }
    }

    private func triggerOpeningAnimationIfEnabled() {
        guard prefs.playback.openingAnimationEnabled,
              openingAnimationMediaID != mediaID else { return }
        openingAnimationMediaID = mediaID
        openingVeilTask?.cancel()
        isShowingOpeningVeil = true
        openingVeilOpacity = 1.0
        openingVeilTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 30_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.45)) {
                openingVeilOpacity = 0.0
            }
            try? await Task.sleep(nanoseconds: 480_000_000)
            guard !Task.isCancelled else { return }
            isShowingOpeningVeil = false
        }
    }

    private func evaluatePlaybackAutomation(at time: TimeInterval) {
        if let loopTarget = abLoopStore.evaluatePlaybackTime(time, mediaID: mediaID) {
            onSeekTo?(loopTarget)
            return
        }

        let resolvedSeries = seriesID ?? mediaID
        let action = introOutroEngine.evaluate(
            seriesID: resolvedSeries,
            currentTime: time,
            duration: duration,
            style: prefs.playback.skipSegmentStyle
        )
        if case .autoSkip(let target, let kind) = action {
            onSeekTo?(target)
            showHUD(icon: "forward.end.fill", text: "已自动\(kind.buttonTitle)")
        }
    }

    private func showHUD(icon: String?, text: String, progress: Double? = nil) {
        hudIcon = icon
        hudText = text
        hudProgress = progress
        hudHideTask?.cancel()
        hudHideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                hudText = nil
                hudIcon = nil
                hudProgress = nil
            }
        }
    }

    private func quickActionButton(icon: String, active: Bool, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(active ? Color.yellow : Color.white)
                .frame(width: 28, height: 28)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    /// Safe SF Symbol resolver for skip intervals (B077).
    internal static func skipSymbolName(seconds: Int, isForward: Bool) -> String {
        let supported: Set<Int> = [5, 10, 15, 30, 45, 60, 75, 90]
        let prefix = isForward ? "goforward" : "gobackward"
        return supported.contains(seconds) ? "\(prefix).\(seconds)" : prefix
    }

    #if canImport(UIKit) && os(iOS)
    private func currentScreen() -> UIScreen? {
        let activeScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        return activeScene?.screen ?? UIScreen.main
    }
    #endif

    private func applyBrightnessOnEnter() {
        #if canImport(UIKit) && os(iOS)
        guard let screen = currentScreen() else { return }
        if originalSystemBrightness == nil {
            originalSystemBrightness = screen.brightness
        }
        if prefs.playback.rememberLastPlaybackBrightness {
            screen.brightness = CGFloat(max(0.05, min(1.0, prefs.playback.savedPlaybackBrightness)))
        }
        #endif
    }

    private func restoreBrightnessTemporarily() {
        #if canImport(UIKit) && os(iOS)
        guard let screen = currentScreen() else { return }
        if prefs.playback.rememberLastPlaybackBrightness {
            prefs.playback.savedPlaybackBrightness = Double(screen.brightness)
        }
        if prefs.playback.restoreSystemBrightnessOnExit, let original = originalSystemBrightness {
            screen.brightness = original
        }
        #endif
    }

    private func restoreBrightnessOnExit() {
        restoreBrightnessTemporarily()
        originalSystemBrightness = nil
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let safeSeconds = seconds.isFinite ? max(0, seconds) : 0
        let total = Int(exactly: safeSeconds.rounded(.towardZero)) ?? 0
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}
