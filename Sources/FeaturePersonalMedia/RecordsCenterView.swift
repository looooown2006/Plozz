import SwiftUI
import CoreUI
#if canImport(UIKit)
import UIKit
#endif

/// Records tab matching ddPlayer parity (P11 + P12 + P070):
/// - Top segmented tabs: 继续观看 / 收藏 / 视频笔记
/// - Top-right menu: 搜索 / 批量管理 / 导出 Markdown / 导出 Anki 卡片 / 观影统计 / 清空最近记录
/// - Category filter pills with O(1) cached counts + pre-lowercased fast search
/// - Modular subviews preventing Xcode 26.3 type-check bloat (Codex #10)
/// - Cancellable toast timer (B083) & Quark/Baidu header forwarding on direct resume
public struct RecordsCenterView: View {
    @Environment(\.themePalette) private var palette
    public enum Segment: String, CaseIterable, Identifiable {
        case continueWatching = "继续观看"
        case favorites = "收藏"
        case videoNotes = "视频笔记"

        public var id: String { rawValue }
    }

    @ObservedObject private var store: PersonalMediaRecordsStore
    public var onSelectHistoryItem: ((WatchHistoryEntry) -> Void)?
    public var onSelectNoteJump: ((VideoNoteEntry) -> Void)?

    @State private var selectedSegment: Segment = .continueWatching
    @State private var selectedCategory: MediaRecordCategory = .all
    @State private var searchText = ""
    @State private var debouncedSearchText = ""
    @State private var isSearching = false
    @State private var isBatchEditing = false
    @State private var selectedIDs: Set<String> = []
    @State private var favoritesVideosFirst = true

    // Cached derived lists (recomputed per-segment, never inside body)
    @State private var displayedHistorySections: [HistoryDaySection] = []
    @State private var displayedFavorites: [FolderFavoriteEntry] = []
    @State private var displayedNotes: [VideoNoteEntry] = []
    @State private var selectedNoteTag: String?

    // Sheets & Alerts
    @State private var showingNewNoteSheet = false
    @State private var editingNote: VideoNoteEntry?
    @State private var noteTitleDraft = ""
    @State private var noteContentDraft = ""
    @State private var noteTagsDraft = ""
    @State private var showingClearHistoryConfirm = false
    @State private var exportedTextPreview: ExportPreviewPayload?
    @State private var statusToast: String?
    @State private var toastDismissTask: Task<Void, Never>?
    @State private var activePlaybackItem: DirectPlaybackItem?
    @State private var playbackAlertMessage: String?

    private struct ExportPreviewPayload: Identifiable {
        let id = UUID()
        let title: String
        let content: String
    }

    public init(
        store: PersonalMediaRecordsStore = .shared,
        onSelectHistoryItem: ((WatchHistoryEntry) -> Void)? = nil,
        onSelectNoteJump: ((VideoNoteEntry) -> Void)? = nil
    ) {
        self.store = store
        self.onSelectHistoryItem = onSelectHistoryItem
        self.onSelectNoteJump = onSelectNoteJump
    }

    public var body: some View {
        VStack(spacing: 0) {
            topSegmentBar
            if isSearching {
                searchBar
            }
            if let statusToast {
                toastBanner(statusToast)
            }
            activeSegmentBody
        }
        .navigationTitle("记录")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar { toolbarContent }
        .task(id: searchText) {
            if searchText.isEmpty {
                debouncedSearchText = ""
                recomputeCurrentSegment()
                return
            }
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled else { return }
            debouncedSearchText = searchText
            recomputeCurrentSegment()
        }
        .onAppear {
            store.refreshDateGrouping()
            recomputeAllSegments()
        }
        .onDisappear {
            toastDismissTask?.cancel()
            toastDismissTask = nil
        }
        .onChange(of: selectedSegment) { _, _ in recomputeCurrentSegment() }
        .onChange(of: selectedCategory) { _, _ in recomputeHistoryOnly() }
        .onChange(of: favoritesVideosFirst) { _, _ in recomputeFavoritesOnly() }
        .onChange(of: selectedNoteTag) { _, _ in recomputeNotesOnly() }
        .onChange(of: store.cachedDaySections) { _, _ in recomputeHistoryOnly() }
        .onChange(of: store.favorites) { _, _ in recomputeFavoritesOnly() }
        .onChange(of: store.notes) { _, _ in recomputeNotesOnly() }
        .sheet(isPresented: $showingNewNoteSheet) {
            noteEditorSheet(isEditing: false)
        }
        .sheet(item: $editingNote) { _ in
            noteEditorSheet(isEditing: true)
        }
        .sheet(item: $exportedTextPreview) { payload in
            exportPreviewSheet(payload)
        }
        #if os(iOS) || os(tvOS)
        .fullScreenCover(item: $activePlaybackItem) { item in
            DirectMediaPlayerSheet(item: item, recordsStore: store)
        }
        #else
        .sheet(item: $activePlaybackItem) { item in
            DirectMediaPlayerSheet(item: item, recordsStore: store)
        }
        #endif
        .alert("确认清空观看记录？", isPresented: $showingClearHistoryConfirm) {
            Button("取消", role: .cancel) {}
            Button("全部清空", role: .destructive) {
                store.clearAllHistory()
            }
        } message: {
            Text("清空后无法恢复最近观看进度。")
        }
        .alert("播放提示", isPresented: Binding(
            get: { playbackAlertMessage != nil },
            set: { if !$0 { playbackAlertMessage = nil } }
        )) {
            Button("确定", role: .cancel) { playbackAlertMessage = nil }
        } message: {
            Text(playbackAlertMessage ?? "")
        }
    }

    @ViewBuilder
    private var activeSegmentBody: some View {
        switch selectedSegment {
        case .continueWatching:
            continueWatchingBody
        case .favorites:
            favoritesBody
        case .videoNotes:
            videoNotesBody
        }
    }

    private func toastBanner(_ text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
            Text(text)
                .font(.caption)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
    }

    // MARK: - Subviews

    private var searchBar: some View {
        HStack {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(searchPlaceholder, text: $searchText)
                .autocorrectionDisabled()
            if !searchText.isEmpty {
                Button { searchText = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(10)
        .background(palette.fill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.separator, lineWidth: 0.5)
        )
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    private var searchPlaceholder: String {
        switch selectedSegment {
        case .continueWatching: return "搜索文件名或来源…"
        case .favorites: return "搜索收藏名称或路径…"
        case .videoNotes: return "搜索影片、笔记或标签…"
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if isBatchEditing {
            #if os(iOS)
            ToolbarItem(placement: .topBarLeading) {
                Button("完成") {
                    isBatchEditing = false
                    selectedIDs.removeAll()
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                HStack(spacing: 12) {
                    Button(allVisibleSelected ? "取消全选" : "全选") {
                        toggleSelectAll()
                    }
                    Button("删除（\(selectedIDs.count)）", role: .destructive) {
                        deleteSelected()
                    }
                    .disabled(selectedIDs.isEmpty)
                }
            }
            #else
            ToolbarItem(placement: .cancellationAction) {
                Button("完成") {
                    isBatchEditing = false
                    selectedIDs.removeAll()
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button("删除（\(selectedIDs.count)）", role: .destructive) {
                    deleteSelected()
                }
                .disabled(selectedIDs.isEmpty)
            }
            #endif
        } else {
            #if os(iOS)
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        isSearching.toggle()
                        if !isSearching { searchText = "" }
                    } label: {
                        Label(isSearching ? "关闭搜索" : "搜索文件名", systemImage: "magnifyingglass")
                    }
                    Button {
                        isBatchEditing = true
                        selectedIDs.removeAll()
                    } label: {
                        Label("批量管理", systemImage: "checklist")
                    }
                    if selectedSegment == .videoNotes {
                        Button {
                            exportedTextPreview = ExportPreviewPayload(
                                title: "学习笔记 Markdown",
                                content: VideoNoteFlashcardExporter.exportMarkdownStudySheet(notes: store.notes)
                            )
                        } label: {
                            Label("导出 Markdown 学习表", systemImage: "doc.plaintext")
                        }
                        Button {
                            exportedTextPreview = ExportPreviewPayload(
                                title: "Anki 卡片 TSV",
                                content: VideoNoteFlashcardExporter.exportAnkiTSV(notes: store.notes)
                            )
                        } label: {
                            Label("导出 Anki 卡片 (TSV)", systemImage: "rectangle.on.rectangle")
                        }
                    }
                    Divider()
                    Button(role: .destructive) {
                        showingClearHistoryConfirm = true
                    } label: {
                        Label("清空最近记录", systemImage: "trash")
                    }
                    .disabled(store.history.isEmpty)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
            #else
            ToolbarItem(placement: .primaryAction) {
                Button {
                    isSearching.toggle()
                    if !isSearching { searchText = "" }
                } label: {
                    Label("搜索", systemImage: "magnifyingglass")
                }
            }
            #endif
        }
    }

    private var topSegmentBar: some View {
        HStack(spacing: 20) {
            ForEach(Segment.allCases) { segment in
                Button {
                    selectedSegment = segment
                    isBatchEditing = false
                    selectedIDs.removeAll()
                } label: {
                    Text(segment.rawValue)
                        .font(.title3.weight(selectedSegment == segment ? .bold : .medium))
                        .foregroundStyle(selectedSegment == segment ? .primary : .secondary)
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var continueWatchingBody: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                categoryFilterPills
                if displayedHistorySections.isEmpty {
                    ContentUnavailableView(
                        debouncedSearchText.isEmpty ? "暂无观看记录" : "无匹配记录",
                        systemImage: "clock"
                    )
                    .padding(.top, 60)
                } else {
                    ForEach(displayedHistorySections) { group in
                        Section {
                            ForEach(group.items) { entry in
                                RecordsHistoryRowCard(
                                    entry: entry,
                                    isBatchEditing: isBatchEditing,
                                    isSelected: selectedIDs.contains(entry.id),
                                    onTap: {
                                        if isBatchEditing {
                                            toggleSelection(entry.id)
                                        } else if let onSelectHistoryItem {
                                            onSelectHistoryItem(entry)
                                        } else {
                                            playHistoryDirectly(entry)
                                        }
                                    },
                                    onDelete: {
                                        store.removeHistory(ids: [entry.id])
                                    }
                                )
                                .padding(.horizontal, 16)
                            }
                        } header: {
                            HStack(spacing: 6) {
                                Text(group.title).font(.headline)
                                Text("\(group.items.count)")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 16)
                            .padding(.top, 4)
                        }
                    }
                }
            }
            .padding(.bottom, 24)
        }
    }

    private var categoryFilterPills: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(MediaRecordCategory.allCases) { category in
                    let count = store.cachedCategoryCounts[category] ?? 0
                    Button {
                        selectedCategory = category
                    } label: {
                        Text("\(category.rawValue) \(count)")
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(
                                selectedCategory == category ? palette.accent : palette.fill,
                                in: Capsule()
                            )
                            .foregroundStyle(selectedCategory == category ? palette.onAccent : palette.primaryText)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private var favoritesBody: some View {
        List {
            Section {
                Toggle("视频排前面", isOn: $favoritesVideosFirst)
            }
            if displayedFavorites.isEmpty {
                ContentUnavailableView(
                    debouncedSearchText.isEmpty ? "暂无收藏" : "无匹配收藏",
                    systemImage: "star",
                    description: Text("长按资源库中的文件夹或影片即可加入收藏。")
                )
            } else {
                ForEach(displayedFavorites) { fav in
                    Button {
                        if isBatchEditing {
                            toggleSelection(fav.id)
                        }
                    } label: {
                        HStack(spacing: 10) {
                            if isBatchEditing {
                                Image(systemName: selectedIDs.contains(fav.id) ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selectedIDs.contains(fav.id) ? Color.accentColor : .secondary)
                            }
                            Image(systemName: fav.isFolder ? "folder.fill" : "film")
                                .foregroundStyle(.blue)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(fav.title)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text("\(fav.sourceName) · \(fav.path)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
                .onDelete { offsets in
                    let ids = Set(offsets.compactMap { idx in
                        displayedFavorites.indices.contains(idx) ? displayedFavorites[idx].id : nil
                    })
                    store.removeFavorites(ids: ids)
                }
            }
        }
    }

    private var videoNotesBody: some View {
        List {
            Section {
                HStack {
                    Button {
                        noteTitleDraft = ""
                        noteContentDraft = ""
                        noteTagsDraft = ""
                        showingNewNoteSheet = true
                    } label: {
                        Label("新建笔记", systemImage: "square.and.pencil")
                    }
                    Spacer()
                    if !store.notes.isEmpty {
                        Menu {
                            Button("导出 Markdown 学习表") {
                                exportedTextPreview = ExportPreviewPayload(
                                    title: "学习笔记 Markdown",
                                    content: VideoNoteFlashcardExporter.exportMarkdownStudySheet(notes: store.notes)
                                )
                            }
                            Button("导出 Anki 卡片 (TSV)") {
                                exportedTextPreview = ExportPreviewPayload(
                                    title: "Anki 卡片 TSV",
                                    content: VideoNoteFlashcardExporter.exportAnkiTSV(notes: store.notes)
                                )
                            }
                        } label: {
                            Label("导出", systemImage: "square.and.arrow.up")
                                .font(.subheadline)
                        }
                    }
                }
            }

            if !store.allNoteTags.isEmpty {
                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            tagChip(title: "全部标签", isSelected: selectedNoteTag == nil) {
                                selectedNoteTag = nil
                            }
                            ForEach(store.allNoteTags, id: \.self) { tag in
                                tagChip(title: "#\(tag)", isSelected: selectedNoteTag == tag) {
                                    selectedNoteTag = (selectedNoteTag == tag) ? nil : tag
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            if displayedNotes.isEmpty {
                ContentUnavailableView(
                    debouncedSearchText.isEmpty && selectedNoteTag == nil ? "暂无视频笔记" : "无匹配笔记",
                    systemImage: "note.text",
                    description: Text("播放视频时点击笔记按钮，可按时间点记录片段与想法。")
                )
            } else {
                ForEach(displayedNotes) { note in
                    RecordsVideoNoteRow(
                        note: note,
                        isBatchEditing: isBatchEditing,
                        isSelected: selectedIDs.contains(note.id),
                        onTap: {
                            if isBatchEditing {
                                toggleSelection(note.id)
                            } else if let onSelectNoteJump {
                                onSelectNoteJump(note)
                            } else {
                                playNoteDirectly(note)
                            }
                        },
                        onEdit: {
                            noteTitleDraft = note.mediaTitle
                            noteContentDraft = note.content
                            noteTagsDraft = note.tags.joined(separator: ", ")
                            editingNote = note
                        },
                        onExportMediaNotes: {
                            exportedTextPreview = ExportPreviewPayload(
                                title: "\(note.mediaTitle) 笔记",
                                content: store.exportNotesMarkdown(forMediaID: note.mediaID)
                            )
                        },
                        onDelete: {
                            store.removeNotes(ids: [note.id])
                        }
                    )
                }
                .onDelete { offsets in
                    let ids = Set(offsets.compactMap { idx in
                        displayedNotes.indices.contains(idx) ? displayedNotes[idx].id : nil
                    })
                    store.removeNotes(ids: ids)
                }
            }
        }
    }

    private func tagChip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(isSelected ? palette.accent : palette.fill, in: Capsule())
                .foregroundStyle(isSelected ? palette.onAccent : palette.primaryText)
        }
        .buttonStyle(.plain)
    }

    private func noteEditorSheet(isEditing: Bool) -> some View {
        NavigationStack {
            Form {
                if !isEditing {
                    TextField("影片名称", text: $noteTitleDraft)
                }
                Section("笔记内容") {
                    #if os(tvOS)
                    TextField("笔记内容", text: $noteContentDraft)
                    #else
                    TextEditor(text: $noteContentDraft)
                        .frame(minHeight: 120)
                    #endif
                }
                Section("标签（逗号分隔）") {
                    TextField("例如：台词, 镜头, 重点", text: $noteTagsDraft)
                }
            }
            .navigationTitle(isEditing ? "编辑视频笔记" : "新建视频笔记")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        showingNewNoteSheet = false
                        editingNote = nil
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let parsedTags = parseTags(noteTagsDraft)
                        if let existing = editingNote {
                            store.updateNote(id: existing.id, content: noteContentDraft, tags: parsedTags)
                            editingNote = nil
                        } else {
                            let resolvedTitle = noteTitleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                            store.addNote(
                                mediaID: UUID().uuidString,
                                mediaTitle: resolvedTitle.isEmpty ? "未命名视频" : resolvedTitle,
                                timestampSeconds: 0,
                                content: noteContentDraft,
                                tags: parsedTags
                            )
                            showingNewNoteSheet = false
                        }
                        noteTitleDraft = ""
                        noteContentDraft = ""
                        noteTagsDraft = ""
                    }
                    .disabled(noteContentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func exportPreviewSheet(_ payload: ExportPreviewPayload) -> some View {
        NavigationStack {
            ScrollView {
                Text(payload.content)
                    .font(.footnote.monospaced())
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                    #if os(iOS)
                    .textSelection(.enabled)
                    #endif
            }
            .navigationTitle(payload.title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { exportedTextPreview = nil }
                }
                #if os(iOS)
                ToolbarItem(placement: .primaryAction) {
                    HStack(spacing: 12) {
                        Button("复制") {
                            UIPasteboard.general.string = payload.content
                            showToast("已复制到剪贴板")
                            exportedTextPreview = nil
                        }
                        ShareLink(item: payload.content) {
                            Image(systemName: "square.and.arrow.up")
                        }
                    }
                }
                #endif
            }
        }
    }

    // MARK: - Segmented Incremental Recompute (B083)

    private func recomputeAllSegments() {
        recomputeHistoryOnly()
        recomputeFavoritesOnly()
        recomputeNotesOnly()
    }

    private func recomputeCurrentSegment() {
        switch selectedSegment {
        case .continueWatching: recomputeHistoryOnly()
        case .favorites: recomputeFavoritesOnly()
        case .videoNotes: recomputeNotesOnly()
        }
    }

    private func recomputeHistoryOnly() {
        displayedHistorySections = store.groupedHistory(
            category: selectedCategory,
            searchQuery: debouncedSearchText
        )
    }

    private func recomputeFavoritesOnly() {
        displayedFavorites = store.filteredFavorites(
            searchQuery: debouncedSearchText,
            videosFirst: favoritesVideosFirst
        )
    }

    private func recomputeNotesOnly() {
        displayedNotes = store.filteredNotes(
            searchQuery: debouncedSearchText,
            tag: selectedNoteTag
        )
    }

    private var currentVisibleIDs: Set<String> {
        switch selectedSegment {
        case .continueWatching:
            return Set(displayedHistorySections.flatMap { $0.items.map(\.id) })
        case .favorites:
            return Set(displayedFavorites.map(\.id))
        case .videoNotes:
            return Set(displayedNotes.map(\.id))
        }
    }

    private var allVisibleSelected: Bool {
        let visible = currentVisibleIDs
        return !visible.isEmpty && visible.isSubset(of: selectedIDs)
    }

    private func toggleSelectAll() {
        let visible = currentVisibleIDs
        if allVisibleSelected {
            selectedIDs.subtract(visible)
        } else {
            selectedIDs.formUnion(visible)
        }
    }

    private func toggleSelection(_ id: String) {
        if selectedIDs.contains(id) {
            selectedIDs.remove(id)
        } else {
            selectedIDs.insert(id)
        }
    }

    private func deleteSelected() {
        switch selectedSegment {
        case .continueWatching:
            store.removeHistory(ids: selectedIDs)
        case .favorites:
            store.removeFavorites(ids: selectedIDs)
        case .videoNotes:
            store.removeNotes(ids: selectedIDs)
        }
        selectedIDs.removeAll()
        isBatchEditing = false
    }

    private func parseTags(_ input: String) -> [String] {
        let separators = CharacterSet(charactersIn: ",，# ")
        return VideoNoteEntry.normalizeTags(input.components(separatedBy: separators))
    }

    private func showToast(_ text: String) {
        statusToast = text
        toastDismissTask?.cancel()
        toastDismissTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            if statusToast == text {
                statusToast = nil
            }
        }
    }

    private func playHistoryDirectly(_ entry: WatchHistoryEntry) {
        if let item = resolveDirectPlaybackItem(from: entry, overrideStartPosition: nil) {
            activePlaybackItem = item
        } else {
            playbackAlertMessage = "无法直接播放「\(entry.fileName)」，请从对应资源库重新打开。"
        }
    }

    private func playNoteDirectly(_ note: VideoNoteEntry) {
        let matched = store.historyEntry(for: note.mediaID)
            ?? store.history.first { $0.title == note.mediaTitle }
        if let entry = matched,
           let item = resolveDirectPlaybackItem(from: entry, overrideStartPosition: note.timestampSeconds) {
            activePlaybackItem = item
        } else {
            playbackAlertMessage = "未找到「\(note.mediaTitle)」的可直连播放源，请先在资源库中播放一次。"
        }
    }

    private func resolveDirectPlaybackItem(
        from entry: WatchHistoryEntry,
        overrideStartPosition: TimeInterval?
    ) -> DirectPlaybackItem? {
        let startPosition = overrideStartPosition ?? entry.positionSeconds
        let headers = entry.httpHeaders ?? [:]

        if let raw = entry.mediaURLString, let url = URL(string: raw) {
            return DirectPlaybackItem(
                id: entry.id,
                title: entry.title,
                fileName: entry.fileName,
                url: url,
                startPosition: startPosition,
                httpHeaders: headers,
                sourceName: entry.sourceName,
                sourceKind: entry.sourceKind,
                byteSize: entry.byteSize
            )
        }

        if entry.sourceKind == "local", entry.id.hasPrefix("local::") {
            let path = String(entry.id.dropFirst("local::".count))
            let url = URL(fileURLWithPath: path)
            return DirectPlaybackItem(
                id: entry.id,
                title: entry.title,
                fileName: entry.fileName,
                url: url,
                startPosition: startPosition,
                httpHeaders: headers,
                sourceName: entry.sourceName,
                sourceKind: entry.sourceKind,
                byteSize: entry.byteSize
            )
        }

        return nil
    }
}

private struct RecordsHistoryRowCard: View {
    @Environment(\.themePalette) private var palette
    let entry: WatchHistoryEntry
    let isBatchEditing: Bool
    let isSelected: Bool
    let onTap: () -> Void
    let onDelete: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                if isBatchEditing {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                }

                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(palette.fill)
                    if let thumb = entry.thumbnailURLString, let url = URL(string: thumb) {
                        AsyncImage(url: url) { image in
                            image.resizable().scaledToFill()
                        } placeholder: {
                            Image(systemName: categoryIcon)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Image(systemName: categoryIcon)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 92, height: 54)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 6) {
                    Text(entry.fileName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .foregroundStyle(.primary)

                    ProgressView(value: entry.progressRatio)
                        .tint(.primary)

                    HStack(spacing: 4) {
                        Text(entry.remainingLabel)
                        Text("·")
                        Text(entry.sourceName)
                        if entry.byteSize > 0 {
                            Text("·")
                            Text(ByteCountFormatter.string(fromByteCount: entry.byteSize, countStyle: .file))
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }

                Spacer(minLength: 0)
            }
            .padding(10)
            .background(palette.raised.fill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(palette.raised.border ?? palette.cardBorder, lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(role: .destructive, action: onDelete) {
                Label("删除记录", systemImage: "trash")
            }
        }
    }

    private var categoryIcon: String {
        switch entry.category {
        case .audio: return "music.note"
        case .image: return "photo"
        case .video, .all: return "play.fill"
        }
    }
}

private struct RecordsVideoNoteRow: View {
    let note: VideoNoteEntry
    let isBatchEditing: Bool
    let isSelected: Bool
    let onTap: () -> Void
    let onEdit: () -> Void
    let onExportMediaNotes: () -> Void
    let onDelete: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(alignment: .top, spacing: 10) {
                if isBatchEditing {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                        .padding(.top, 2)
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(note.mediaTitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Spacer()
                        Text(note.formattedTimestamp)
                            .font(.caption.monospacedDigit())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.15), in: Capsule())
                    }
                    Text(note.content)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                    if !note.tags.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(note.tags, id: \.self) { tag in
                                Text("#\(tag)")
                                    .font(.caption2)
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(action: onEdit) {
                Label("编辑笔记", systemImage: "pencil")
            }
            Button(action: onExportMediaNotes) {
                Label("导出本片笔记", systemImage: "doc.plaintext")
            }
            Button(role: .destructive, action: onDelete) {
                Label("删除笔记", systemImage: "trash")
            }
        }
    }
}

/// High-resolution photo gallery viewer with off-actor `CGImageSource` downsampling,
/// adjacent-2 prefetching cache, EXIF info badge, memory-warning eviction, and pinch-to-zoom.
public struct PhotoGalleryViewer: View {
    public let photoURLs: [URL]
    public let httpHeaders: [String: String]
    @State private var currentIndex: Int
    @State private var currentMetadata: PhotoImageMetadata?

    public init(photoURLs: [URL], initialIndex: Int = 0, httpHeaders: [String: String] = [:]) {
        self.photoURLs = photoURLs
        self.httpHeaders = httpHeaders
        _currentIndex = State(initialValue: max(0, min(initialIndex, max(0, photoURLs.count - 1))))
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            TabView(selection: $currentIndex) {
                ForEach(photoURLs.indices, id: \.self) { index in
                    DownsampledPhotoPage(url: photoURLs[index], httpHeaders: httpHeaders)
                        .id(photoURLs[index].absoluteString)
                        .tag(index)
                }
            }
            #if os(iOS)
            .tabViewStyle(.page(indexDisplayMode: .automatic))
            #endif
            .background(Color.black.ignoresSafeArea())

            HStack(spacing: 10) {
                if photoURLs.count > 1 {
                    Text("\(currentIndex + 1) / \(photoURLs.count)")
                        .font(.caption.monospacedDigit().weight(.medium))
                }
                if let meta = currentMetadata, meta.pixelWidth > 0 {
                    Text(meta.resolutionLabel)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.8))
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(.black.opacity(0.55), in: Capsule())
            .padding(.bottom, 18)
        }
        .onAppear {
            triggerPrefetch(around: currentIndex)
            refreshMetadata(at: currentIndex)
        }
        .onChange(of: currentIndex) { _, newIndex in
            triggerPrefetch(around: newIndex)
            refreshMetadata(at: newIndex)
        }
        .onDisappear {
            Task {
                await PhotoGalleryImageCache.shared.cancelAllPrefetches()
            }
        }
    }

    private func triggerPrefetch(around index: Int) {
        guard PersonalMediaPreferencesStore.shared.general.prefetchAdjacentPhotos else { return }
        let urls = photoURLs
        let headers = httpHeaders
        Task(priority: .utility) {
            await PhotoGalleryImageCache.shared.prefetchAdjacent(
                urls: urls,
                around: index,
                maxPixelSize: 1600,
                httpHeaders: headers
            )
        }
    }

    private func refreshMetadata(at index: Int) {
        guard photoURLs.indices.contains(index) else { return }
        let targetURL = photoURLs[index]
        Task {
            let meta = await PhotoGalleryImageCache.shared.cachedMetadata(for: targetURL)
            guard !Task.isCancelled else { return }
            currentMetadata = meta
        }
    }
}

private struct DownsampledPhotoPage: View {
    let url: URL
    let httpHeaders: [String: String]

    @State private var cgImage: CGImage?
    @State private var failed = false
    @State private var settledScale: CGFloat = 1.0
    @State private var gestureScale: CGFloat = 1.0
    @State private var settledOffset: CGSize = .zero
    @State private var dragOffset: CGSize = .zero

    private var effectiveScale: CGFloat {
        max(1.0, min(5.0, settledScale * gestureScale))
    }

    private var effectiveOffset: CGSize {
        CGSize(
            width: settledOffset.width + dragOffset.width,
            height: settledOffset.height + dragOffset.height
        )
    }

    var body: some View {
        Group {
            if let cgImage {
                Image(decorative: cgImage, scale: 1.0)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(effectiveScale)
                    .offset(effectiveOffset)
                    #if os(iOS)
                    .simultaneousGesture(
                        MagnifyGesture()
                            .onChanged { value in
                                gestureScale = value.magnification
                            }
                            .onEnded { value in
                                let combined = settledScale * value.magnification
                                if combined < 1.1 {
                                    settledScale = 1.0
                                    settledOffset = .zero
                                    dragOffset = .zero
                                } else {
                                    settledScale = min(5.0, combined)
                                }
                                gestureScale = 1.0
                            }
                    )
                    .gesture(
                        DragGesture()
                            .onChanged { value in
                                dragOffset = value.translation
                            }
                            .onEnded { value in
                                settledOffset = CGSize(
                                    width: settledOffset.width + value.translation.width,
                                    height: settledOffset.height + value.translation.height
                                )
                                dragOffset = .zero
                            },
                        including: settledScale > 1.05 ? .all : .none
                    )
                    .onTapGesture(count: 2) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            if settledScale > 1.1 {
                                settledScale = 1.0
                                settledOffset = .zero
                                dragOffset = .zero
                            } else {
                                settledScale = 2.5
                            }
                            gestureScale = 1.0
                        }
                    }
                    #endif
            } else if failed {
                VStack(spacing: 8) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("图片加载失败")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                ProgressView()
                    .tint(.white)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: url) {
            failed = false
            settledScale = 1.0
            gestureScale = 1.0
            settledOffset = .zero
            dragOffset = .zero
            let decoded = await PhotoGalleryImageCache.shared.loadDownsampledImage(
                from: url,
                maxPixelSize: 1600,
                httpHeaders: httpHeaders
            )
            guard !Task.isCancelled else { return }
            if let decoded {
                cgImage = decoded
            } else {
                failed = true
            }
        }
    }
}
