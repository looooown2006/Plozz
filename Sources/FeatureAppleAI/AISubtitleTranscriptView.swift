import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Live searchable AI subtitle transcript drawer with keyword highlighting, find-and-replace,
/// timestamped quote bookmarking, tap-to-seek callback, and one-tap SRT / WebVTT / ASS export.
@MainActor
public struct AISubtitleTranscriptView: View {
    @ObservedObject private var manager: AppleAISubtitleManager
    @ObservedObject private var bookmarkStore: AISubtitleQuoteBookmarkStore
    public let currentTime: TimeInterval
    public let onSeek: (TimeInterval) -> Void
    public let onExport: ((AISubtitleExportFormat, String) -> Void)?

    @State private var searchQuery: String = ""
    @State private var replaceQuery: String = ""
    @State private var showReplaceBar: Bool = false
    @State private var showBookmarkedOnly: Bool = false
    @State private var selectedExportFormat: AISubtitleExportFormat = .srt
    @State private var exportFeedback: String?

    public init(
        manager: AppleAISubtitleManager? = nil,
        currentTime: TimeInterval = 0,
        onSeek: @escaping (TimeInterval) -> Void = { _ in },
        onExport: ((AISubtitleExportFormat, String) -> Void)? = nil
    ) {
        self.manager = manager ?? .shared
        self.bookmarkStore = .shared
        self.currentTime = currentTime
        self.onSeek = onSeek
        self.onExport = onExport
    }

    private var activeCueID: UUID? {
        if let active = manager.activeCue {
            return active.id
        }
        return manager.lookupCue(at: currentTime)?.id
    }

    private func computeVisibleCues() -> [AISubtitleCue] {
        let base = manager.searchCues(query: searchQuery)
        guard showBookmarkedOnly else { return base }
        let ids = Set(bookmarkStore.bookmarks.map(\.cueID))
        return base.filter { ids.contains($0.id) }
    }

    public var body: some View {
        let visibleCues = computeVisibleCues()
        VStack(spacing: 0) {
            headerToolbar(cueCount: visibleCues.count)
            Divider()
            searchBar
            if showReplaceBar {
                replaceBar
            }
            Divider()
            transcriptList(cues: visibleCues)
        }
        .navigationTitle("AI 字幕文稿")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private func headerToolbar(cueCount: Int) -> some View {
        HStack(spacing: 10) {
            Text("\(cueCount) 条字幕")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            Spacer()

            Button {
                showBookmarkedOnly.toggle()
            } label: {
                Image(systemName: showBookmarkedOnly ? "bookmark.fill" : "bookmark")
                    .font(.caption.weight(.semibold))
            }
            .accessibilityLabel("仅看收藏金句")

            Button {
                showReplaceBar.toggle()
            } label: {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.caption.weight(.semibold))
            }
            .accessibilityLabel("查找并替换")

            Picker("导出格式", selection: $selectedExportFormat) {
                ForEach(AISubtitleExportFormat.allCases) { format in
                    Text(format.fileExtension.uppercased()).tag(format)
                }
            }
            .labelsHidden()
            #if !os(tvOS)
            .pickerStyle(.segmented)
            .frame(maxWidth: 165)
            #endif
            .onChange(of: selectedExportFormat) { _, _ in
                exportFeedback = nil
            }

            Button {
                performExport(format: selectedExportFormat)
            } label: {
                Label("导出", systemImage: "square.and.arrow.up")
                    .font(.caption.weight(.semibold))
            }
            .disabled(manager.cueHistory.isEmpty)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var searchBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("搜索台词关键词…", text: $searchQuery)
                    .autocorrectionDisabled()
                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            if let feedback = exportFeedback {
                Text(feedback)
                    .font(.caption2)
                    .foregroundStyle(.green)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var replaceBar: some View {
        HStack(spacing: 8) {
            TextField("替换为…", text: $replaceQuery)
                .autocorrectionDisabled()
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            Button("全部替换") {
                let count = manager.replaceInTranscript(find: searchQuery, replaceWith: replaceQuery)
                exportFeedback = count > 0 ? "已替换 \(count) 条字幕" : "未匹配到可替换内容"
            }
            .font(.caption.weight(.semibold))
            .disabled(searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }

    private func transcriptList(cues: [AISubtitleCue]) -> some View {
        Group {
            if cues.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "captions.bubble")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text(emptyStateText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(24)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(cues) { cue in
                                cueRow(cue, isHighlighted: cue.id == activeCueID)
                                    .id(cue.id)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                    }
                    .onChange(of: activeCueID) { _, newID in
                        guard searchQuery.isEmpty, !showBookmarkedOnly, let newID else { return }
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(newID, anchor: .center)
                        }
                    }
                }
            }
        }
    }

    private var emptyStateText: String {
        if showBookmarkedOnly {
            return "暂无收藏的字幕金句"
        }
        if searchQuery.isEmpty {
            return "暂无已识别的 AI 字幕记录"
        }
        return "未找到包含“\(searchQuery)”的台词"
    }

    private func cueRow(_ cue: AISubtitleCue, isHighlighted: Bool) -> some View {
        let isBookmarked = bookmarkStore.isBookmarked(cueID: cue.id)
        return HStack(alignment: .top, spacing: 10) {
            Button {
                if cue.timestamp.isFinite && cue.timestamp >= 0 {
                    onSeek(cue.timestamp)
                }
            } label: {
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Self.formatTimestamp(cue.timestamp))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(isHighlighted ? Color.accentColor : .secondary)
                        if let speaker = cue.speakerLabel, !speaker.isEmpty {
                            Text(speaker)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.top, 2)
                    .frame(width: 60, alignment: .leading)

                    VStack(alignment: .leading, spacing: 4) {
                        if let translated = cue.translatedText, !translated.isEmpty {
                            Text(Self.highlightedAttributedText(translated, query: searchQuery))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                        }
                        Text(Self.highlightedAttributedText(cue.originalText, query: searchQuery))
                            .font(.footnote)
                            .foregroundStyle(cue.translatedText == nil ? .primary : .secondary)
                            .multilineTextAlignment(.leading)
                    }
                    Spacer(minLength: 0)
                }
            }
            .buttonStyle(.plain)

            Button {
                bookmarkStore.toggleBookmark(for: cue, speakerLabel: cue.speakerLabel)
            } label: {
                Image(systemName: isBookmarked ? "bookmark.fill" : "bookmark")
                    .font(.caption)
                    .foregroundStyle(isBookmarked ? Color.accentColor : .secondary)
                    .padding(.top, 3)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isBookmarked ? "取消收藏金句" : "收藏金句")
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isHighlighted ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.08))
        )
    }

    private func performExport(format: AISubtitleExportFormat) {
        let content = manager.export(format: format)
        guard !content.isEmpty else { return }
        if let onExport {
            onExport(format, content)
            exportFeedback = "已生成 \(format.displayName) 字幕文本"
        } else {
            #if canImport(UIKit) && !os(tvOS)
            UIPasteboard.general.string = content
            exportFeedback = "已复制 \(format.displayName) 到剪贴板（\(content.count) 字符）"
            #else
            exportFeedback = "已生成 \(format.displayName)（\(content.count) 字符）"
            #endif
        }
    }

    /// Builds an `AttributedString` highlighting all case-insensitive occurrences of `query`
    /// with strict forward progress and Unicode scalar index safety.
    nonisolated public static func highlightedAttributedText(_ text: String, query: String) -> AttributedString {
        var attributed = AttributedString(text)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !text.isEmpty else { return attributed }

        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let range = text.range(of: trimmed, options: [.caseInsensitive], range: searchStart..<text.endIndex) {
            guard range.upperBound > searchStart else { break }
            if let attrStart = AttributedString.Index(range.lowerBound, within: attributed),
               let attrEnd = AttributedString.Index(range.upperBound, within: attributed),
               attrStart < attrEnd {
                attributed[attrStart..<attrEnd].backgroundColor = .yellow.opacity(0.35)
                attributed[attrStart..<attrEnd].foregroundColor = .primary
            }
            searchStart = range.upperBound
        }
        return attributed
    }

    nonisolated public static func formatTimestamp(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        // Epoch wall-clock timestamps fall back to HH:mm:ss time-of-day formatting.
        let total = Int(seconds.rounded(.towardZero))
        if total >= 86_400 {
            let daySec = total % 86_400
            let h = daySec / 3600
            let m = (daySec % 3600) / 60
            let s = daySec % 60
            return String(format: "%02d:%02d:%02d", h, m, s)
        }
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}
