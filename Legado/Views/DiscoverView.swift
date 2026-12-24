import SwiftUI

// MARK: - 发现（底部 Tab）
//
// 参考小浣熊阅读的「发现」Tab：把所有配置了发现规则的书源集中在一处，
// 点进去即复用 SourceExploreView 抓取该书源的发现页。
// 只列出「启用 + 允许发现 + exploreUrl 可直接请求 + 有 ruleExplore」的书源；
// exploreUrl 是 @js: / 多行 / 带 {{}} 的规则串暂不能直接发现，单独计数提示。

struct DiscoverView: View {
    @EnvironmentObject private var sourceStore: BookSourceStore

    @State private var query = ""
    @State private var selectedGroup: String? = nil

    /// 可直接发现的书源
    private var exploreSources: [BookSource] {
        sourceStore.sources.filter { s in
            s.enabled && s.enabledExplore && s.ruleExplore != nil && s.hasUsableExploreUrl
        }
    }

    /// 写了发现地址但暂不支持（JS / 模板型 exploreUrl）的书源数
    private var unsupportedCount: Int {
        sourceStore.sources.filter { s in
            let raw = s.exploreUrl?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return s.enabled && s.enabledExplore && !raw.isEmpty
                && !(s.ruleExplore != nil && s.hasUsableExploreUrl)
        }.count
    }

    private func groupName(_ s: BookSource) -> String {
        let g = (s.bookSourceGroup ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return g.isEmpty ? "未分组" : g
    }

    private var groups: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for s in exploreSources {
            let g = groupName(s)
            if !seen.contains(g) {
                seen.insert(g)
                result.append(g)
            }
        }
        return result
    }

    private var filtered: [BookSource] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return exploreSources.filter { s in
            if let g = selectedGroup, groupName(s) != g { return false }
            if q.isEmpty { return true }
            return s.bookSourceName.lowercased().contains(q)
                || s.bookSourceUrl.lowercased().contains(q)
                || groupName(s).lowercased().contains(q)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: LGDesign.Spacing.md) {
                if groups.count > 1 {
                    groupChips
                }
                LazyVStack(spacing: LGDesign.Spacing.sm) {
                    ForEach(filtered) { source in
                        NavigationLink {
                            SourceExploreView(source: source)
                        } label: {
                            sourceCard(source)
                        }
                        .buttonStyle(.plain)
                    }
                }
                if unsupportedCount > 0 {
                    Text("另有 \(unsupportedCount) 个书源的发现地址为 JS / 模板规则，暂不支持直接发现，可在「我的 › 书源管理」中查看详情。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, LGDesign.Spacing.sm)
                }
            }
            .padding(LGDesign.Spacing.lg)
        }
        .background(LGDesign.pageBackground)
        .navigationTitle("发现")
        .searchable(text: $query, prompt: "筛选书源")
        .overlay {
            if exploreSources.isEmpty {
                ContentUnavailableView(
                    "暂无可发现的书源",
                    systemImage: "safari",
                    description: Text("导入带发现规则（exploreUrl + ruleExplore）的书源后，会在这里集中展示。可在「我的 › 导入书源」添加。")
                )
                .allowsHitTesting(false)
            } else if filtered.isEmpty {
                ContentUnavailableView.search(text: query)
                    .allowsHitTesting(false)
            }
        }
    }

    // MARK: - 分组筛选

    private var groupChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: LGDesign.Spacing.sm) {
                chip("全部", selected: selectedGroup == nil) { selectedGroup = nil }
                ForEach(groups, id: \.self) { g in
                    chip(g, selected: selectedGroup == g) { selectedGroup = g }
                }
            }
        }
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.footnote.weight(selected ? .semibold : .regular))
                .padding(.horizontal, LGDesign.Spacing.md)
                .padding(.vertical, 6)
                .foregroundStyle(selected ? Color.white : Color.primary)
                .background(
                    Capsule().fill(selected ? LGDesign.accent : LGDesign.cardBackground)
                )
        }
        .buttonStyle(.plain)
    }

    // MARK: - 书源卡片

    private func sourceCard(_ source: BookSource) -> some View {
        HStack(spacing: LGDesign.Spacing.md) {
            Image(systemName: icon(for: source))
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(LGDesign.accent)
                .frame(width: 36, height: 36)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(LGDesign.accent.opacity(0.12))
                )
            VStack(alignment: .leading, spacing: 3) {
                Text(source.bookSourceName.isEmpty ? source.bookSourceUrl : source.bookSourceName)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(groupName(source))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            LGTag(text: source.typeName)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .lgCard()
    }

    private func icon(for source: BookSource) -> String {
        if source.isVideoLike { return "play.rectangle" }
        if source.isComicLike { return "photo.on.rectangle" }
        switch source.bookSourceType {
        case .audio: return "headphones"
        case .file: return "doc"
        default: return "book"
        }
    }
}
