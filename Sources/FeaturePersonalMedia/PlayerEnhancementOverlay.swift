import SwiftUI
import FeatureAppleAI
import FeatureDanmaku
#if canImport(UIKit)
import UIKit
#endif

/// Composable, gesture-safe overlay attached to `PlozziOSPlayerView` and `DirectMediaPlayerSheet` (P13):
/// - Danmaku rendering (`DanmakuOverlayView`) with cancellation-safe reload
/// - Apple on-device AI subtitles (`AISubtitleOverlayView`)
/// - Smoothly mounted opening animation transition (透明 / 影院渐显 / 极简)
/// - Non-conflicting gesture HUD (double-tap skip/pause, vertical swipe brightness/volume, long-press temp speed)
/// - Screen lock, aspect ratio switcher (fit / fill / 16:9 / 21:9), quick video note with tags
/// - SleepTimer countdown pill (N11), AB Loop trigger (N12), Intro/Outro skip floating button (N14)
/// - Safe brightness memory & restore across disappear and background transitions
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

    // Brightness & speed session state (guarded against transient re-appear clobbering)
    @State private var originalSystemBrightness: CGFloat?
    @State private var appliedDefaultSpeedMediaID: String?
    @State private var currentAppliedSpeed: Double = 1.0
    @State private var isLongPressBoosting = false

    // Opening animation state (stays mounted while fading)
    @State private var isShowingOpeningVeil = false
    @State private var openingVeilOpacity: Double = 0.0

    // HUD feedback state
    @State private var hudIcon: String?
    @State private var hudText: String?
    @State private var hudProgress: Double?
    @State private var hudHideTask: Task<Void, Never>?

    // Gesture tracking
    #if os(iOS)
    @State private var activeVerticalDragSide: VerticalDragSide?
    @State private var dragStartValue: Double = 0.5
    @State private var simulatedVolume: Double = 0.7
    #endif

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
            // 1. Danmaku layer (non-interactive)
            DanmakuOverlayView(
                comments: danmakuComments,
                currentTime: currentTime,
                isPaused: isPaused,
                store: danmakuStore
            )
            .allowsHitTesting(false)

            // 2. Apple on-device AI subtitle layer (non-interactive)
            AISubtitleOverlayView(manager: aiSubtitleManager)
                .allowsHitTesting(false)

            // 3. Touch gesture layer (only on iOS when unlocked and enabled)
            #if os(iOS)
            if enableTouchGestures && !isScreenLocked {
                gestureLayer
            }
            #endif

            // 4. Opening animation veil (kept mounted for full opacity fade)
            if isShowingOpeningVeil {
                openingAnimationVeil
                    .opacity(openingVeilOpacity)
                    .allowsHitTesting(false)
            }

            // 5. Center HUD indicator (skip, brightness, volume, speed boost, aspect ratio)
            if let hudText {
                hudFeedbackBadge(icon: hudIcon, text: hudText, progress: hudProgress)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }

            // 6. Long-press boost badge (top center)
            if isLongPressBoosting {
                VStack {
                    HStack(spacing: 6) {
                        Image(systemName: "forward.fill")
                        Text(String(format: "%.1fx 倍速中", prefs.playback.longPressBoostSpeed))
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

            // 7. Screen lock shield or floating controls
            if isScreenLocked {
                lockedOverlay
            } else {
                controlsLayer
            }
        }
        .onAppear {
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
        .onDisappear {
            hudHideTask?.cancel()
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
        .onChange(of: scenePhase) { _, newPhase in
            #if canImport(UIKit) && os(iOS)
            if newPhase == .background || newPhase == .inactive {
                restoreBrightnessTemporarily()
            } else if newPhase == .active {
                applyBrightnessOnEnter()
            }
            #endif
        }
        .onChange(of: currentTime) { _, newTime in
            evaluatePlaybackAutomation(at: newTime)
        }
        .task(id: mediaID) {
            danmakuComments = []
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

                    if abLoopStore.isLoopEnabled,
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
                .padding(.leading, 64)
                .padding(.top, 16)

                Spacer()

                HStack(spacing: 8) {
                    if danmakuStore.settings.showDanmakuButton,
                       prefs.playback.enabledPlayerButtons.contains(.danmaku) {
                        quickActionButton(
                            icon: danmakuStore.settings.isOverlayActive ? "captions.bubble.fill" : "captions.bubble",
                            active: danmakuStore.settings.isOverlayActive,
                            label: "弹幕"
                        ) {
                            danmakuStore.settings.isOverlayActive.toggle()
                        }
                    }

                    if prefs.playback.enabledPlayerButtons.contains(.aiSubtitle) {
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

                    if prefs.playback.enabledPlayerButtons.contains(.frameInterpolation) {
                        quickActionButton(
                            icon: "wand.and.stars",
                            active: prefs.playback.aiFrameInterpolationEnabled,
                            label: "AI 插帧"
                        ) {
                            prefs.playback.aiFrameInterpolationEnabled.toggle()
                        }
                    }

                    if prefs.playback.enabledPlayerButtons.contains(.aspectRatio) {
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

                    if prefs.playback.enabledPlayerButtons.contains(.sleepTimer) {
                        quickActionButton(
                            icon: sleepTimer.isActive ? "moon.zzz.fill" : "moon.zzz",
                            active: sleepTimer.isActive,
                            label: "睡眠定时"
                        ) {
                            showingSleepTimerSheet = true
                        }
                    }

                    if prefs.playback.enabledPlayerButtons.contains(.abLoop) {
                        quickActionButton(
                            icon: "repeat",
                            active: abLoopStore.isLoopEnabled,
                            label: "AB 循环"
                        ) {
                            showingABLoopSheet = true
                        }
                    }

                    if prefs.playback.enabledPlayerButtons.contains(.videoNote) {
                        quickActionButton(
                            icon: "note.text.badge.plus",
                            active: false,
                            label: "视频笔记"
                        ) {
                            showingQuickNoteSheet = true
                        }
                    }

                    if prefs.playback.enabledPlayerButtons.contains(.screenLock) {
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

    // MARK: - iOS Non-Conflicting Gesture HUD

    #if os(iOS)
    private var gestureLayer: some View {
        GeometryReader { geo in
            Color.clear
                .contentShape(Rectangle())
                .simultaneousGesture(
                    SpatialTapGesture(count: 2)
                        .onEnded { value in
                            let width = max(1, geo.size.width)
                            let ratio = value.location.x / width
                            if ratio < 0.33 {
                                let delta = -TimeInterval(prefs.playback.rewindSeconds)
                                onSeekBy?(delta)
                                showHUD(icon: "gobackward.\(prefs.playback.rewindSeconds)", text: "快退 \(prefs.playback.rewindSeconds) 秒")
                            } else if ratio > 0.67 {
                                let delta = TimeInterval(prefs.playback.forwardSeconds)
                                onSeekBy?(delta)
                                showHUD(icon: "goforward.\(prefs.playback.forwardSeconds)", text: "快进 \(prefs.playback.forwardSeconds) 秒")
                            } else if let onTogglePlayPause {
                                onTogglePlayPause()
                                showHUD(icon: isPaused ? "play.fill" : "pause.fill", text: isPaused ? "继续播放" : "已暂停")
                            }
                        }
                )
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.35)
                        .sequenced(before: DragGesture(minimumDistance: 0))
                        .onChanged { value in
                            switch value {
                            case .second(true, _):
                                if !isLongPressBoosting {
                                    isLongPressBoosting = true
                                    onSetPlaybackSpeed(prefs.playback.longPressBoostSpeed)
                                }
                            default:
                                break
                            }
                        }
                        .onEnded { _ in
                            if isLongPressBoosting {
                                isLongPressBoosting = false
                                onSetPlaybackSpeed(currentAppliedSpeed)
                            }
                        }
                )
                .simultaneousGesture(
                    DragGesture(minimumDistance: 18)
                        .onChanged { value in
                            guard !isLongPressBoosting else { return }
                            let dx = abs(value.translation.width)
                            let dy = abs(value.translation.height)
                            if activeVerticalDragSide == nil {
                                // Only claim clearly vertical drags so horizontal scrubbing/swipes stay free.
                                guard dy > dx * 1.35 else { return }
                                let isLeft = value.startLocation.x < geo.size.width * 0.5
                                activeVerticalDragSide = isLeft ? .leftBrightness : .rightVolume
                                if isLeft {
                                    dragStartValue = Double(currentScreen()?.brightness ?? 0.5)
                                } else {
                                    dragStartValue = simulatedVolume
                                }
                            }
                            guard let side = activeVerticalDragSide else { return }
                            let sensitivity = max(140.0, geo.size.height * 0.65)
                            let delta = Double(-value.translation.height / sensitivity)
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
                )
        }
    }
    #endif

    // MARK: - Sheets & Helpers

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
        guard prefs.playback.openingAnimationEnabled, !isShowingOpeningVeil else { return }
        isShowingOpeningVeil = true
        openingVeilOpacity = 1.0
        Task { @MainActor in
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
        let safeSeconds = seconds.isFinite ? seconds : 0
        let total = max(0, Int(safeSeconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}
