import Foundation
import SwiftUI

/// Standard homepage sections configurable via `HomeLayoutEditorView` (N15).
public enum HomeSectionKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case hero
    case continueWatching
    case recentlyAdded
    case categories
    case movies
    case tvShows
    case documentaries

    public var id: String { rawValue }

    public var defaultTitle: String {
        switch self {
        case .hero: return "Hero 精选"
        case .continueWatching: return "继续观看"
        case .recentlyAdded: return "最近添加"
        case .categories: return "分类浏览"
        case .movies: return "电影"
        case .tvShows: return "剧集"
        case .documentaries: return "纪录片"
        }
    }

    public var systemImage: String {
        switch self {
        case .hero: return "sparkles.tv"
        case .continueWatching: return "play.circle"
        case .recentlyAdded: return "clock.badge.checkmark"
        case .categories: return "square.grid.2x2"
        case .movies: return "film"
        case .tvShows: return "tv"
        case .documentaries: return "globe.asia.australia"
        }
    }
}

/// Persisted display configuration for a single homepage section (N15).
public struct HomeSectionConfig: Codable, Hashable, Identifiable, Sendable {
    public var id: String { kind.rawValue }
    public let kind: HomeSectionKind
    public var title: String
    public var isVisible: Bool
    public var order: Int

    public init(
        kind: HomeSectionKind,
        title: String? = nil,
        isVisible: Bool = true,
        order: Int = 0
    ) {
        self.kind = kind
        self.title = title ?? kind.defaultTitle
        self.isVisible = isVisible
        self.order = order
    }

    public static var defaultSections: [HomeSectionConfig] {
        HomeSectionKind.allCases.enumerated().map { index, kind in
            HomeSectionConfig(kind: kind, title: kind.defaultTitle, isVisible: true, order: index)
        }
    }

    /// Ensures all known section kinds exist exactly once and have contiguous `order` indices.
    public static func normalized(_ input: [HomeSectionConfig]) -> [HomeSectionConfig] {
        var seen: Set<HomeSectionKind> = []
        var result: [HomeSectionConfig] = []
        for item in input.sorted(by: { $0.order < $1.order }) where !seen.contains(item.kind) {
            seen.insert(item.kind)
            result.append(item)
        }
        for kind in HomeSectionKind.allCases where !seen.contains(kind) {
            result.append(HomeSectionConfig(kind: kind, title: kind.defaultTitle, isVisible: true, order: result.count))
        }
        for idx in result.indices {
            result[idx].order = idx
        }
        return result
    }
}

/// Drag-to-reorder and visibility editor for homepage sections (N15).
public struct HomeLayoutEditorView: View {
    @ObservedObject private var prefs: PersonalMediaPreferencesStore

    public init(prefs: PersonalMediaPreferencesStore = .shared) {
        self.prefs = prefs
    }

    public var body: some View {
        List {
            Section {
                ForEach(Array(prefs.homeLayout.enumerated()), id: \.element.id) { index, section in
                    HStack(spacing: 12) {
                        Image(systemName: section.kind.systemImage)
                            .foregroundStyle(section.isVisible ? Color.accentColor : .secondary)
                            .frame(width: 24)

                        Text(section.title)
                            .foregroundStyle(section.isVisible ? .primary : .secondary)

                        Spacer()

                        #if os(tvOS)
                        HStack(spacing: 6) {
                            Button {
                                move(from: index, delta: -1)
                            } label: {
                                Image(systemName: "arrow.up")
                            }
                            .disabled(index == 0)

                            Button {
                                move(from: index, delta: 1)
                            } label: {
                                Image(systemName: "arrow.down")
                            }
                            .disabled(index >= prefs.homeLayout.count - 1)
                        }
                        #endif

                        Toggle("", isOn: Binding(
                            get: { section.isVisible },
                            set: { newValue in
                                prefs.setHomeSectionVisibility(kind: section.kind, isVisible: newValue)
                            }
                        ))
                        .labelsHidden()
                    }
                }
                .onMove { source, destination in
                    prefs.moveHomeSections(fromOffsets: source, toOffset: destination)
                }
            } header: {
                Text("首页栏目排序与显示")
            } footer: {
                #if os(iOS)
                Text("拖动右侧手柄调整显示顺序，关闭开关可隐藏对应栏目。")
                #else
                Text("使用上下按钮调整显示顺序，关闭开关可隐藏对应栏目。")
                #endif
            }

            Section {
                Button("恢复默认布局", role: .destructive) {
                    prefs.resetHomeLayoutToDefault()
                }
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .navigationTitle("首页布局")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .environment(\.editMode, .constant(.active))
        #endif
    }

    #if os(tvOS)
    private func move(from index: Int, delta: Int) {
        let target = index + delta
        guard prefs.homeLayout.indices.contains(index),
              prefs.homeLayout.indices.contains(target) else { return }
        let dest = delta > 0 ? target + 1 : target
        prefs.moveHomeSections(fromOffsets: IndexSet(integer: index), toOffset: dest)
    }
    #endif
}
