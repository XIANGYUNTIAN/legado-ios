import SwiftUI

// MARK: - 发现（底部 Tab）
//
// 对齐 legado 的发现页：列出所有「启用 + 允许发现 + 写了 exploreUrl + 有书籍列表规则」的书源，
// 点书源卡片展开分类标签（legado ExploreKind），点分类进入分页书籍列表。
// exploreUrl 支持 `分类::地址`（多行 / && 分隔）、JSON 数组、@js: / <js> 脚本三种写法，
// 分类解析在后台线程执行；JS 型分类按书源落盘缓存 1 天（先显示缓存再刷新，书源修改即失效）。
// legado-E 交互控件（text / button / toggle / select）与 style 弹性布局见 ExploreKindGrid。
//
// 顶部筛选按内容大类（BookSource.contentCategory）：全部 / 小说 / 漫画 / 有声 / 影视 / 成人 / 其他，
// 只显示至少有 1 个书源的类别并带数量；每行仍显示书源原始分组名。上次选择的类别持久化。

struct DiscoverView: View {
    @EnvironmentObject private var sourceStore: BookSourceStore

    @State private var query = ""
    /// 上次选择的内容大类（BookSourceCategory.rawValue；空串 = 全部）
    @AppStorage("discover.selectedCategory") private var selectedCategoryRaw: String = ""
    /// 已展开的书源（bookSourceUrl）
    @State private var expanded: Set<String> = []
    /// 已解析的分类（bookSourceUrl → 分类）
    @State private var kindsBySource: [String: [ExploreKind]] = [:]
    @State private var loadingSources: Set<String> = []
    @State private var kindErrors: [String: String] = [:]
    /// 右上 🔍：搜书（与书架同一个 BookSearchView）
    @State private var showSearch = false
    @State private var showSourceImport = false
    @State private var showSourceMaker = false

    /// 可发现的书源
    private var exploreSources: [BookSource] {
        sourceStore.sources.filter { s in
            s.enabled && s.enabledExplore && s.hasUsableExploreUrl
        }
    }

    /// 写了发现地址但缺少书籍列表规则（ruleExplore / ruleSearch 的 bookList 均为空）的书源数
    private var unsupportedCount: Int {
        sourceStore.sources.filter { s in
            let raw = s.exploreUrl?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return s.enabled && s.enabledExplore && !raw.isEmpty && !s.hasExploreListRule
        }.count
    }

    private func groupName(_ s: BookSource) -> String {
        let g = (s.bookSourceGroup ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return g.isEmpty ? "未分组" : g
    }

    /// 各内容大类的书源数（基于全部可发现书源，不随搜索变化）
    private var categoryCounts: [BookSourceCategory: Int] {
        var counts: [BookSourceCategory: Int] = [:]
        for s in exploreSources { counts[s.contentCategory, default: 0] += 1 }
        return counts
    }

    /// 至少有 1 个书源的类别，按固定顺序
    private var availableCategories: [BookSourceCategory] {
        let counts = categoryCounts
        return BookSourceCategory.allCases.filter { (counts[$0] ?? 0) > 0 }
    }

    /// 实际生效的类别：持久化的选择已无书源（书源被删 / 禁用）时退回「全部」
    private var selectedCategory: BookSourceCategory? {
        guard let c = BookSourceCategory(rawValue: selectedCategoryRaw),
              (categoryCounts[c] ?? 0) > 0 else { return nil }
        return c
    }

    private var filtered: [BookSource] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let category = selectedCategory
        return exploreSources.filter { s in
            if let c = category, s.contentCategory != c { return false }
            if q.isEmpty { return true }
            return s.bookSourceName.lowercased().contains(q)
                || s.bookSourceUrl.lowercased().contains(q)
                || groupName(s).lowercased().contains(q)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: LGDesign.Spacing.md) {
                if availableCategories.count > 1 {
                    categoryChips
                }
                LazyVStack(spacing: LGDesign.Spacing.sm) {
                    ForEach(filtered) { source in
                        sourceCard(source)
                    }
                }
                if unsupportedCount > 0 {
                    Text("另有 \(unsupportedCount) 个书源写了发现地址但缺少书籍列表规则（ruleExplore / ruleSearch 的 bookList），无法发现，可在「我的 › 书源管理」中查看详情。")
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
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showSearch = true
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .accessibilityLabel("搜索书籍")
            }
        }
        .sheet(isPresented: $showSearch) {
            BookSearchView()
        }
        .sheet(isPresented: $showSourceImport) {
            ImportSourceView(extraMethods: true)
                .environmentObject(sourceStore)
        }
        .sheet(isPresented: $showSourceMaker) {
            SourceMakerView()
                .environmentObject(sourceStore)
        }
        .overlay {
            if exploreSources.isEmpty {
                ContentUnavailableView {
                    Label("暂无可发现的书源", systemImage: "safari")
                } description: {
                    Text("导入带发现规则（exploreUrl）的书源后，会在这里集中展示")
                } actions: {
                    HStack(spacing: 12) {
                        Button {
                            showSourceImport = true
                        } label: {
                            Label("导入书源", systemImage: "square.and.arrow.down.on.square")
                        }
                        .buttonStyle(.borderedProminent)
                        Button {
                            showSourceMaker = true
                        } label: {
                            Label("制作书源", systemImage: "wand.and.stars")
                        }
                        .buttonStyle(.bordered)
                    }
                }
            } else if filtered.isEmpty {
                ContentUnavailableView.search(text: query)
                    .allowsHitTesting(false)
            }
        }
    }

    // MARK: - 内容大类筛选

    private var categoryChips: some View {
        let counts = categoryCounts
        let current = selectedCategory
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: LGDesign.Spacing.sm) {
                chip("全部 \(exploreSources.count)", selected: current == nil) {
                    selectedCategoryRaw = ""
                }
                ForEach(availableCategories) { c in
                    chip("\(c.title) \(counts[c] ?? 0)", selected: current == c) {
                        selectedCategoryRaw = c.rawValue
                    }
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

    // MARK: - 书源卡片（可展开分类）

    private func sourceCard(_ source: BookSource) -> some View {
        let id = source.bookSourceUrl
        let isExpanded = expanded.contains(id)
        return VStack(alignment: .leading, spacing: LGDesign.Spacing.md) {
            Button {
                toggle(source)
            } label: {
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
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                expandedContent(source)
            }
        }
        .lgCard()
    }

    @ViewBuilder
    private func expandedContent(_ source: BookSource) -> some View {
        let id = source.bookSourceUrl
        if loadingSources.contains(id) && kindsBySource[id] == nil {
            HStack {
                Spacer()
                ProgressView("正在解析分类…")
                    .font(.footnote)
                Spacer()
            }
        } else if let error = kindErrors[id], kindsBySource[id] == nil {
            VStack(alignment: .leading, spacing: LGDesign.Spacing.sm) {
                Text("分类解析失败：\(error)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
                Button("重试") { loadKinds(source, force: true) }
                    .font(.footnote)
            }
        } else if let kinds = kindsBySource[id] {
            if ExploreKindParser.hasUsableEntries(kinds) {
                ExploreKindGrid(source: source, kinds: kinds, onRefreshKinds: { loadKinds(source, force: true) })
            } else {
                Text("没有解析出可用的分类")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: LGDesign.Spacing.lg) {
                NavigationLink {
                    SourceExploreView(source: source)
                } label: {
                    Label("单独打开", systemImage: "arrow.up.right.square")
                }
                Button {
                    loadKinds(source, force: true)
                } label: {
                    Label("刷新分类", systemImage: "arrow.clockwise")
                }
                .disabled(loadingSources.contains(id))
            }
            .font(.caption)
            .buttonStyle(.borderless)
        }
    }

    private func toggle(_ source: BookSource) {
        let id = source.bookSourceUrl
        if expanded.contains(id) {
            expanded.remove(id)
        } else {
            expanded.insert(id)
            if kindsBySource[id] == nil {
                loadKinds(source, force: false)
            }
        }
    }

    /// 先显示缓存（内存 / 磁盘，JS 分类落盘 1 天新鲜），缓存陈旧或没有时再后台解析替换
    private func loadKinds(_ source: BookSource, force: Bool) {
        let id = source.bookSourceUrl
        guard !loadingSources.contains(id) else { return }
        kindErrors[id] = nil
        if !force, let hit = ExploreService.cachedKinds(for: source) {
            kindsBySource[id] = hit.kinds
            if !hit.isStale { return }
        }
        loadingSources.insert(id)
        Task { @MainActor in
            do {
                let kinds = try await ExploreService.kinds(for: source, forceRefresh: true)
                kindsBySource[id] = kinds
            } catch {
                kindErrors[id] = error.localizedDescription
                if force { kindsBySource[id] = nil }
            }
            loadingSources.remove(id)
        }
    }

    private func icon(for source: BookSource) -> String {
        source.contentCategory.systemImage
    }
}
