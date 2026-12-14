import SwiftUI
#if canImport(Translation) && os(iOS)
import Translation
#endif

/// Settings screen for Apple on-device AI Subtitles (model downloads, target translation language,
/// layout & style presets, timing sync, text processing, and glossary overrides).
@MainActor
public struct AISubtitleSettingsView: View {
    @ObservedObject private var manager: AppleAISubtitleManager

    public init(manager: AppleAISubtitleManager? = nil) {
        self.manager = manager ?? .shared
    }

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    public var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                headerCard
                translationSection
                displayStyleSection
                processingSection
                timingSyncSection
                modelsGridSection
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .navigationTitle("AI 字幕")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear {
            manager.refreshModelAvailability()
        }
    }

    private var headerCard: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [.blue.opacity(0.25), .purple.opacity(0.25), .orange.opacity(0.25)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 48, height: 48)
                Text("AI")
                    .font(.headline.bold())
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("AI 字幕")
                    .font(.headline)
                Text("离线识别与翻译仅在本机处理。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var translationSection: some View {
        VStack(spacing: 0) {
            HStack {
                Text("将字幕翻译为")
                Spacer()
                Picker("将字幕翻译为", selection: $manager.settings.targetLanguage) {
                    ForEach(AISubtitleTargetLanguage.allCases) { lang in
                        Text(lang.displayName).tag(lang)
                    }
                }
                #if !os(tvOS)
                .labelsHidden()
                #endif
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider().padding(.leading, 16)

            Toggle("打开视频时自动开启 AI 字幕", isOn: $manager.settings.autoEnableOnPlayback)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

            Divider().padding(.leading, 16)

            Toggle("双语显示（原文 + 译文）", isOn: $manager.settings.showBilingualSubtitles)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

            Divider().padding(.leading, 16)

            Toggle("启用术语/人名词表纠正", isOn: $manager.settings.enableGlossaryOverrides)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
        }
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var displayStyleSection: some View {
        VStack(spacing: 0) {
            HStack {
                Text("双语排版")
                Spacer()
                Picker("双语排版", selection: $manager.settings.bilingualLayout) {
                    ForEach(AISubtitleBilingualLayout.allCases) { layout in
                        Text(layout.displayName).tag(layout)
                    }
                }
                #if !os(tvOS)
                .labelsHidden()
                #endif
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider().padding(.leading, 16)

            HStack {
                Text("字幕样式")
                Spacer()
                Picker("字幕样式", selection: $manager.settings.stylePreset) {
                    ForEach(AISubtitleStylePreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
                #if !os(tvOS)
                .labelsHidden()
                #endif
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var processingSection: some View {
        VStack(spacing: 0) {
            Toggle("自动规范标点与大小写", isOn: $manager.settings.enablePunctuationNormalization)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

            Divider().padding(.leading, 16)

            Toggle("标记说话人切换", isOn: $manager.settings.enableSpeakerLabeling)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

            Divider().padding(.leading, 16)

            Toggle("屏蔽敏感词与剧透词", isOn: $manager.settings.enableProfanityFilter)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

            if manager.settings.enableProfanityFilter || !manager.settings.blockedSpoilerTerms.isEmpty {
                Divider().padding(.leading, 16)
                HStack {
                    Text("屏蔽样式")
                    Spacer()
                    Picker("屏蔽样式", selection: $manager.settings.maskStyle) {
                        ForEach(AISubtitleMaskStyle.allCases) { style in
                            Text(style.displayName).tag(style)
                        }
                    }
                    #if !os(tvOS)
                    .labelsHidden()
                    #endif
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
        }
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var timingSyncSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("时间轴偏移")
                Spacer()
                Text(String(format: "%+.1fs", manager.settings.timingSync.offsetSeconds))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            #if !os(tvOS)
            Slider(
                value: Binding(
                    get: { manager.settings.timingSync.offsetSeconds },
                    set: { manager.settings.timingSync.offsetSeconds = max(-30.0, min(30.0, $0)) }
                ),
                in: -10.0...10.0,
                step: 0.1
            )
            #else
            HStack(spacing: 12) {
                Button("-0.5s") {
                    manager.settings.timingSync.offsetSeconds = max(-30.0, manager.settings.timingSync.offsetSeconds - 0.5)
                }
                Button("归零") {
                    manager.settings.timingSync.offsetSeconds = 0.0
                }
                Button("+0.5s") {
                    manager.settings.timingSync.offsetSeconds = min(30.0, manager.settings.timingSync.offsetSeconds + 0.5)
                }
            }
            #endif
        }
        .padding(16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var modelsGridSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("视频原声识别模型")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.leading, 4)

            if !AppleAISubtitleManager.isOnDeviceSpeechSupported {
                Text("当前设备不支持本地语音模型下载。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)
            } else if let msg = manager.statusMessage {
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)
            }

            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(AISubtitleSourceLanguage.allCases) { lang in
                    modelCard(for: lang)
                }
            }
        }
    }

    private func modelCard(for language: AISubtitleSourceLanguage) -> some View {
        let supported = AppleAISubtitleManager.isOnDeviceSpeechSupported
        let state = manager.modelStates[language] ?? .notDownloaded
        let statusLabel: String
        if !supported {
            statusLabel = "暂不支持"
        } else if state == .downloaded {
            statusLabel = "已下载"
        } else if state == .downloading {
            statusLabel = "下载中…"
        } else {
            statusLabel = "未下载"
        }

        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(language.displayName)
                    .font(.headline)
                Text(statusLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            modelCardFooter(for: language, state: state, supported: supported)
        }
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(state == .downloaded ? Color.green.opacity(0.45) : Color.clear, lineWidth: 1.5)
        )
    }

    @ViewBuilder
    private func modelCardFooter(
        for language: AISubtitleSourceLanguage,
        state: AIModelDownloadState,
        supported: Bool
    ) -> some View {
        HStack {
            if !supported {
                Image(systemName: "slash.circle")
                    .foregroundStyle(.secondary)
                Spacer()
            } else if state == .downloaded {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Spacer()
                Button("删除", role: .destructive) {
                    manager.deleteModel(for: language)
                }
                .font(.subheadline.weight(.medium))
            } else if state == .downloading {
                ProgressView()
                    #if !os(tvOS)
                    .controlSize(.small)
                    #endif
                Spacer()
            } else {
                Spacer()
                Button("下载") {
                    Task { await manager.downloadModel(for: language) }
                }
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Color.accentColor.opacity(0.14), in: Capsule())
            }
        }
    }
}

/// Live on-device AI subtitle overlay with style presets, bilingual layout modes, speaker badges,
/// and optional Apple Translation framework bridge.
@MainActor
public struct AISubtitleOverlayView: View {
    @ObservedObject private var manager: AppleAISubtitleManager

    public init(manager: AppleAISubtitleManager? = nil) {
        self.manager = manager ?? .shared
    }

    public var body: some View {
        VStack {
            Spacer()
            if let cue = manager.activeCue, !cue.originalText.isEmpty {
                cueContainer(cue: cue, style: manager.settings.stylePreset.spec)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 54)
            }
        }
        .allowsHitTesting(false)
        #if canImport(Translation) && os(iOS)
        .modifier(AppleTranslationBridgeModifier(manager: manager))
        #endif
    }

    @ViewBuilder
    private func cueContainer(cue: AISubtitleCue, style: AISubtitleStyleSpec) -> some View {
        let primaryColor: Color = style.useYellowPrimary ? .yellow : .white
        let layout = effectiveLayout(for: cue)

        VStack(spacing: 4) {
            if let speaker = cue.speakerLabel, !speaker.isEmpty {
                Text(speaker)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(primaryColor.opacity(0.85))
            }
            cueTextContent(cue: cue, layout: layout, style: style, primaryColor: primaryColor)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(
            Color.black.opacity(style.backgroundOpacity),
            in: RoundedRectangle(cornerRadius: style.cornerRadius, style: .continuous)
        )
        .shadow(color: .black.opacity(0.75), radius: style.shadowRadius, x: 0, y: 1)
    }

    private func effectiveLayout(for cue: AISubtitleCue) -> AISubtitleBilingualLayout {
        guard let translated = cue.translatedText, !translated.isEmpty else {
            return .sourceOnly
        }
        if !manager.settings.showBilingualSubtitles && manager.settings.bilingualLayout == .topBottom {
            return .targetOnly
        }
        return manager.settings.bilingualLayout
    }

    @ViewBuilder
    private func cueTextContent(
        cue: AISubtitleCue,
        layout: AISubtitleBilingualLayout,
        style: AISubtitleStyleSpec,
        primaryColor: Color
    ) -> some View {
        let primaryWeight: Font.Weight = style.useBoldPrimary ? .semibold : .medium
        let translated = cue.translatedText ?? ""

        switch layout {
        case .topBottom:
            Text(translated)
                .font(.system(size: style.primaryFontSize, weight: primaryWeight))
                .foregroundStyle(primaryColor)
                .multilineTextAlignment(.center)
            Text(cue.originalText)
                .font(.system(size: style.secondaryFontSize, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center)
        case .bottomTop:
            Text(cue.originalText)
                .font(.system(size: style.primaryFontSize, weight: primaryWeight))
                .foregroundStyle(primaryColor)
                .multilineTextAlignment(.center)
            Text(translated)
                .font(.system(size: style.secondaryFontSize, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center)
        case .sideBySide:
            HStack(alignment: .top, spacing: 12) {
                Text(cue.originalText)
                    .font(.system(size: style.secondaryFontSize, weight: .medium))
                    .foregroundStyle(.white.opacity(0.9))
                    .multilineTextAlignment(.leading)
                Text(translated)
                    .font(.system(size: style.secondaryFontSize, weight: primaryWeight))
                    .foregroundStyle(primaryColor)
                    .multilineTextAlignment(.leading)
            }
        case .targetOnly:
            Text(translated.isEmpty ? cue.originalText : translated)
                .font(.system(size: style.primaryFontSize, weight: primaryWeight))
                .foregroundStyle(primaryColor)
                .multilineTextAlignment(.center)
        case .sourceOnly:
            Text(cue.originalText)
                .font(.system(size: style.primaryFontSize, weight: primaryWeight))
                .foregroundStyle(primaryColor)
                .multilineTextAlignment(.center)
        }
    }
}

#if canImport(Translation) && os(iOS)
@MainActor
private struct AppleTranslationBridgeModifier: ViewModifier {
    @ObservedObject var manager: AppleAISubtitleManager
    @State private var configuration: TranslationSession.Configuration?
    @State private var debounceTask: Task<Void, Never>?
    @State private var lastFailedSourceText: String?

    func body(content: Content) -> some View {
        content
            .onAppear {
                scheduleTranslationTrigger(immediate: true)
            }
            .onDisappear {
                debounceTask?.cancel()
                debounceTask = nil
            }
            .onChange(of: manager.activeCue?.id) { _, _ in
                lastFailedSourceText = nil
                scheduleTranslationTrigger(immediate: false)
            }
            .onChange(of: manager.activeCue?.originalText) { _, _ in
                lastFailedSourceText = nil
                scheduleTranslationTrigger(immediate: false)
            }
            .onChange(of: manager.settings.targetLanguage) { _, _ in
                lastFailedSourceText = nil
                refreshConfigurationForLanguageChange()
            }
            .onChange(of: manager.effectiveSourceLanguage) { _, _ in
                lastFailedSourceText = nil
                refreshConfigurationForLanguageChange()
            }
            .translationTask(configuration) { session in
                let work: (AISubtitleCue, UInt64)? = await MainActor.run {
                    guard manager.shouldTranslateCurrentCue(), let cue = manager.activeCue else { return nil }
                    return (cue, manager.currentTranslationEpoch)
                }
                guard let (cue, epoch) = work, !Task.isCancelled else { return }
                let sourceSnapshot = cue.originalText
                do {
                    let response = try await session.translate(sourceSnapshot)
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        manager.applyTranslatedText(
                            response.targetText,
                            for: cue.id,
                            expectedEpoch: epoch,
                            expectedOriginalText: sourceSnapshot
                        )
                    }
                } catch {
                    await MainActor.run {
                        lastFailedSourceText = sourceSnapshot
                    }
                }
            }
    }

    /// Debounces rapid partial speech transcript updates (180ms) so `.translationTask` is not
    /// continuously cancelled/restarted mid-sentence, and uses script-aware same-language detection.
    private func scheduleTranslationTrigger(immediate: Bool) {
        debounceTask?.cancel()
        if immediate {
            triggerTranslationIfNeeded()
            return
        }
        debounceTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled else { return }
            triggerTranslationIfNeeded()
        }
    }

    private func triggerTranslationIfNeeded() {
        guard manager.shouldTranslateCurrentCue(),
              let currentText = manager.activeCue?.originalText,
              currentText != lastFailedSourceText else {
            return
        }
        let sourceID = manager.effectiveSourceLanguage.rawValue
        let targetID = manager.settings.targetLanguage.resolvedLocaleIdentifier
        guard !AppleAISubtitleManager.areSameLanguage(sourceLocaleID: sourceID, targetLocaleID: targetID) else {
            configuration = nil
            return
        }
        let sourceLang = Locale.Language(identifier: sourceID)
        let targetLang = Locale.Language(identifier: targetID)
        if configuration == nil || configuration?.source != sourceLang || configuration?.target != targetLang {
            configuration = TranslationSession.Configuration(source: sourceLang, target: targetLang)
        } else {
            configuration?.invalidate()
        }
    }

    private func refreshConfigurationForLanguageChange() {
        let sourceID = manager.effectiveSourceLanguage.rawValue
        let targetID = manager.settings.targetLanguage.resolvedLocaleIdentifier
        guard !AppleAISubtitleManager.areSameLanguage(sourceLocaleID: sourceID, targetLocaleID: targetID) else {
            configuration = nil
            return
        }
        guard configuration != nil || manager.shouldTranslateCurrentCue() else { return }
        let sourceLang = Locale.Language(identifier: sourceID)
        let targetLang = Locale.Language(identifier: targetID)
        configuration = TranslationSession.Configuration(source: sourceLang, target: targetLang)
    }
}
#endif
