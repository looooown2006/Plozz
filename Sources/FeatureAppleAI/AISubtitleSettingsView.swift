import SwiftUI
#if canImport(Translation) && os(iOS)
import Translation
#endif

/// Settings screen for Apple on-device AI Subtitles (model downloads, target translation language, auto-enable, glossary).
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
                Text("下载识别与翻译模型后，可在播放器中开启 AI 字幕。模型由系统管理，仅在本机处理。")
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
                .labelsHidden()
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

    private var modelsGridSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("视频原声识别模型")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.leading, 4)

            if let msg = manager.statusMessage {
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
        let state = manager.modelStates[language] ?? .notDownloaded
        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(language.displayName)
                    .font(.headline)
                Text(state == .downloaded ? "已下载" : (state == .downloading ? "下载中…" : "未下载"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                if state == .downloaded {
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
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(state == .downloaded ? Color.green.opacity(0.45) : Color.clear, lineWidth: 1.5)
        )
    }
}

/// Live on-device AI subtitle overlay with optional Apple Translation framework bridge.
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
                VStack(spacing: 4) {
                    if let translated = cue.translatedText, !translated.isEmpty {
                        Text(translated)
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                    }
                    if manager.settings.showBilingualSubtitles || cue.translatedText == nil {
                        Text(cue.originalText)
                            .font(.system(size: cue.translatedText == nil ? 17 : 14, weight: .medium))
                            .foregroundStyle(.white.opacity(cue.translatedText == nil ? 1.0 : 0.85))
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(.horizontal, 24)
                .padding(.bottom, 54)
            }
        }
        .allowsHitTesting(false)
        #if canImport(Translation) && os(iOS)
        .modifier(AppleTranslationBridgeModifier(manager: manager))
        #endif
    }
}

#if canImport(Translation) && os(iOS)
private struct AppleTranslationBridgeModifier: ViewModifier {
    @ObservedObject var manager: AppleAISubtitleManager
    @State private var configuration: TranslationSession.Configuration?
    @State private var debounceTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .onAppear {
                scheduleTranslationTrigger(immediate: true)
            }
            .onDisappear {
                debounceTask?.cancel()
                debounceTask = nil
            }
            .onChange(of: manager.activeCue?.originalText) { _, _ in
                scheduleTranslationTrigger(immediate: false)
            }
            .onChange(of: manager.settings.targetLanguage) { _, _ in
                refreshConfigurationForLanguageChange()
            }
            .onChange(of: manager.effectiveSourceLanguage) { _, _ in
                refreshConfigurationForLanguageChange()
            }
            .translationTask(configuration) { session in
                let work: (AISubtitleCue, UInt64)? = await MainActor.run {
                    guard manager.shouldTranslateCurrentCue(), let cue = manager.activeCue else { return nil }
                    return (cue, manager.currentTranslationEpoch)
                }
                guard let (cue, epoch) = work, !Task.isCancelled else { return }
                if let response = try? await session.translate(cue.originalText), !Task.isCancelled {
                    await MainActor.run {
                        manager.applyTranslatedText(response.targetText, for: cue.id, expectedEpoch: epoch)
                    }
                }
            }
    }

    /// Debounces rapid partial speech transcript updates (180ms) so `.translationTask` is not
    /// continuously cancelled/restarted mid-sentence, and skips same-language pairs.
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
        guard manager.shouldTranslateCurrentCue() else { return }
        let sourceID = manager.effectiveSourceLanguage.rawValue
        let targetID = manager.settings.targetLanguage.resolvedLocaleIdentifier
        guard sourceID.prefix(2).lowercased() != targetID.prefix(2).lowercased() else {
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
        guard sourceID.prefix(2).lowercased() != targetID.prefix(2).lowercased() else {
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
