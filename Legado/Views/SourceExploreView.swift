import SwiftUI

// MARK: - 发现的书籍

struct ExploredBook: Identifiable, Codable {
    var id = UUID()
    let name: String
    let author: String
    let intro: String
    let bookUrl: String
    let coverUrl: String
    let lastChapter: String
    /// 结果来源书源（多源遍历时为每条结果标注出处，方便加入书架时回写 sourceId）
    let sourceId: String
    let sourceName: String

    /// 落盘（发现首页缓存）不存 id，读回时重新生成
    private enum CodingKeys: String, CodingKey {
        case name, author, intro, bookUrl, coverUrl, lastChapter, sourceId, sourceName
    }

    init(name: String, author: String, intro: String, bookUrl: String,
         coverUrl: String, lastChapter: String, sourceId: String = "", sourceName: String = "") {
        self.name = name
        self.author = author
        self.intro = intro
        self.bookUrl = bookUrl
        self.coverUrl = coverUrl
        self.lastChapter = lastChapter
        self.sourceId = sourceId
        self.sourceName = sourceName
    }
}

// MARK: - 书源发现（分类页）

/// 单个书源的发现页：解析 exploreUrl 得到分类（legado ExploreKind），以标签网格展示；
/// 点分类进入 ExploreBookListView 分页浏览书籍。
/// 分类解析（含 `@js:` / `<js>` 脚本）在后台线程执行，结果按书源缓存在内存中。
struct SourceExploreView: View {
    let source: BookSource

    @State private var kinds: [ExploreKind] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var didLoad = false
    @State private var showDetail = false
    @State private var showBrowser = false

    var body: some View {
        Group {
            if isLoading && kinds.isEmpty {
                ProgressView("正在解析发现分类…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = errorMessage, kinds.isEmpty {
                ContentUnavailableView {
                    Label("发现分类解析失败", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("重试") { load(force: true) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !ExploreKindParser.hasUsableEntries(kinds) && didLoad {
                ContentUnavailableView(
                    "该书源没有发现分类",
                    systemImage: "safari",
                    description: Text("exploreUrl 未解析出可用的「分类::地址」；可在规则中检查，或到书架用搜索找书")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    ExploreKindGrid(source: source, kinds: kinds, onRefreshKinds: { load(force: true) })
                        .padding(LGDesign.Spacing.lg)
                }
                .background(LGDesign.pageBackground)
                .refreshable { await reload() }
            }
        }
        .navigationTitle(source.bookSourceName.isEmpty ? "发现" : source.bookSourceName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                HStack(spacing: 14) {
                    if !source.siteURLs.isEmpty {
                        Button { showBrowser = true } label: {
                            Image(systemName: "safari")
                        }
                    }
                    Button("规则") {
                        showDetail = true
                    }
                }
            }
        }
        .onAppear { if !didLoad { load(force: false) } }
        .sheet(isPresented: $showDetail) {
            // 包一层 NavigationStack：详情里的「站点浏览 / 规则 / 测试台」是 NavigationLink，裸 sheet 里点不动
            NavigationStack {
                SourceDetailView(source: source, showsExploreLink: false)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { showDetail = false }
                        }
                    }
            }
        }
        .sheet(isPresented: $showBrowser) {
            if let site = source.siteURLs.first {
                SourceBrowserView(title: source.bookSourceName, initialURL: site)
            }
        }
    }

    /// 先显示缓存（内存 / 磁盘），缓存新鲜就不再请求；陈旧或没有缓存时后台解析后替换
    private func load(force: Bool) {
        guard !isLoading else { return }
        errorMessage = nil
        let source = self.source
        var needsFetch = true
        if !force, let hit = ExploreService.cachedKinds(for: source) {
            kinds = hit.kinds
            didLoad = true
            needsFetch = hit.isStale
        }
        guard needsFetch else { return }
        isLoading = true
        Task { @MainActor in
            do {
                let result = try await ExploreService.kinds(for: source, forceRefresh: true)
                kinds = result
            } catch {
                errorMessage = error.localizedDescription
            }
            isLoading = false
            didLoad = true
        }
    }

    @MainActor
    private func reload() async {
        do {
            kinds = try await ExploreService.kinds(for: source, forceRefresh: true)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        didLoad = true
    }
}

// MARK: - 分类网格

/// 发现分类：分组标题（无地址、整行的条目）另起一段；
/// - 只有普通分类时：胶囊标签自适应网格（style.layout_flexBasisPercent≈1 的独占一行）；
/// - 写了 style 或有交互控件（legado-E text / button / toggle / select）时：按 FlexboxLayout 语义弹性排布
///  （flexBasisPercent 占比、flexGrow 分配剩余、wrapBefore 换行、justifySelf 文字对齐）。
/// 控件值存于 infoMap（按书源持久化），分类地址里的 `{{infoMap['键']}}` 在打开分类时读取。
struct ExploreKindGrid: View {
    let source: BookSource
    let kinds: [ExploreKind]
    /// 控件动作调用 java.refreshExplore() 时：父视图重新解析分类
    var onRefreshKinds: (() -> Void)? = nil

    @StateObject private var controls: ExploreControlsModel

    init(source: BookSource, kinds: [ExploreKind], onRefreshKinds: (() -> Void)? = nil) {
        self.source = source
        self.kinds = kinds
        self.onRefreshKinds = onRefreshKinds
        _controls = StateObject(wrappedValue: ExploreControlsModel(source: source))
    }

    private enum Block: Identifiable {
        case grid(Int, [ExploreKind])
        case wide(ExploreKind)

        var id: String {
            switch self {
            case .grid(let i, _): return "g\(i)"
            case .wide(let k): return "w\(k.index)"
            }
        }
    }

    private var sections: [ExploreKindSection] { ExploreKindParser.sections(kinds) }
    private var useFlex: Bool { ExploreKindParser.needsFlexLayout(kinds) }

    private func blocks(_ kinds: [ExploreKind]) -> [Block] {
        var result: [Block] = []
        var pending: [ExploreKind] = []
        for kind in kinds where kind.isNavigable {
            if kind.isFullWidth {
                if !pending.isEmpty {
                    result.append(.grid(pending[0].index, pending))
                    pending = []
                }
                result.append(.wide(kind))
            } else {
                pending.append(kind)
            }
        }
        if !pending.isEmpty { result.append(.grid(pending[0].index, pending)) }
        return result
    }

    private var columns: [GridItem] { [GridItem(.adaptive(minimum: 84), spacing: LGDesign.Spacing.sm)] }

    var body: some View {
        VStack(alignment: .leading, spacing: LGDesign.Spacing.md) {
            ForEach(sections) { section in
                VStack(alignment: .leading, spacing: LGDesign.Spacing.sm) {
                    if let title = section.title, !title.isEmpty {
                        Text(title)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    if useFlex {
                        ExploreFlexLayout(spacing: LGDesign.Spacing.sm, lineSpacing: LGDesign.Spacing.sm) {
                            ForEach(section.kinds) { kind in
                                item(kind)
                                    .layoutValue(key: ExploreFlexStyleKey.self, value: kind.resolvedStyle)
                            }
                        }
                    } else {
                        ForEach(blocks(section.kinds)) { block in
                            switch block {
                            case .wide(let kind):
                                chipLink(kind)
                            case .grid(_, let items):
                                LazyVGrid(columns: columns, alignment: .leading, spacing: LGDesign.Spacing.sm) {
                                    ForEach(items) { kind in
                                        chipLink(kind)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            if let toast = controls.toast {
                Text(toast)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, LGDesign.Spacing.sm)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(LGDesign.fill))
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.easeInOut(duration: 0.2), value: controls.toast)
        .onAppear { controls.onRefresh = onRefreshKinds }
        .task(id: kinds) { controls.prime(kinds) }
    }

    // MARK: 条目

    @ViewBuilder
    private func item(_ kind: ExploreKind) -> some View {
        switch kind.type {
        case .url:
            if kind.isNavigable {
                chipLink(kind)
            } else {
                Text(controls.displayName(kind))
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: textAlignment(kind, fallback: .leading))
                    .padding(.vertical, 7)
            }
        case .text:
            ExploreTextControl(kind: kind, controls: controls)
        case .button:
            Button {
                controls.tapButton(kind)
            } label: {
                chipLabel(controls.displayName(kind), kind: kind, accent: true, busy: controls.busy.contains(kind.index))
            }
            .buttonStyle(.plain)
        case .toggle:
            Button {
                controls.toggle(kind)
            } label: {
                chipLabel(ExploreControlLogic.toggleLabel(value: controls.value(kind), name: controls.displayName(kind),
                                                          style: kind.resolvedStyle),
                          kind: kind, accent: false, busy: controls.busy.contains(kind.index))
            }
            .buttonStyle(.plain)
        case .select:
            Menu {
                ForEach(Array(kind.options.enumerated()), id: \.offset) { _, option in
                    Button {
                        controls.select(kind, option)
                    } label: {
                        if option == controls.value(kind) {
                            Label(option, systemImage: "checkmark")
                        } else {
                            Text(option)
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(controls.displayName(kind))
                        .foregroundStyle(.secondary)
                    Text(controls.value(kind))
                        .foregroundStyle(Color.primary)
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .font(.footnote)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, alignment: textAlignment(kind, fallback: .center))
                .padding(.horizontal, LGDesign.Spacing.sm)
                .padding(.vertical, 7)
                .background(Capsule().fill(LGDesign.fill))
            }
        }
    }

    private func textAlignment(_ kind: ExploreKind, fallback: Alignment) -> Alignment {
        switch kind.resolvedStyle.justifySelf {
        case "flex_start", "start", "left": return .leading
        case "flex_end", "end", "right": return .trailing
        case "center": return .center
        default: return fallback
        }
    }

    private func chipLabel(_ text: String, kind: ExploreKind, accent: Bool, busy: Bool) -> some View {
        HStack(spacing: 4) {
            if busy { ProgressView().controlSize(.mini) }
            Text(text.isEmpty ? "未命名" : text)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .font(.footnote)
        .frame(maxWidth: .infinity, alignment: textAlignment(kind, fallback: .center))
        .padding(.horizontal, LGDesign.Spacing.sm)
        .padding(.vertical, 7)
        .foregroundStyle(accent ? LGDesign.accent : Color.primary)
        .background(Capsule().fill(accent ? LGDesign.accent.opacity(0.12) : LGDesign.fill))
        .contentShape(Capsule())
    }

    private func chipLink(_ kind: ExploreKind) -> some View {
        NavigationLink {
            ExploreBookListView(source: source, kind: kind, displayTitle: controls.displayName(kind))
        } label: {
            chipLabel(controls.displayName(kind), kind: kind, accent: false, busy: false)
        }
        .buttonStyle(.plain)
    }
}

/// 发现输入框（legado-E type=text）：值实时写入 infoMap[title]，有 action 时防抖 600ms 执行
private struct ExploreTextControl: View {
    let kind: ExploreKind
    @ObservedObject var controls: ExploreControlsModel
    @State private var text = ""
    @State private var didLoad = false

    var body: some View {
        TextField(controls.displayName(kind), text: $text)
            .font(.footnote)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.done)
            .multilineTextAlignment(alignment)
            .padding(.horizontal, LGDesign.Spacing.md)
            .padding(.vertical, 7)
            .frame(minWidth: 120, maxWidth: .infinity)
            .background(Capsule().fill(LGDesign.fill))
            .onAppear {
                if !didLoad { text = controls.value(kind); didLoad = true }
            }
            .onChange(of: text) { _, newValue in
                guard didLoad, newValue != controls.value(kind) else { return }
                controls.setText(kind, newValue)
            }
            .onSubmit { controls.submitText(kind) }
    }

    private var alignment: TextAlignment {
        switch kind.resolvedStyle.justifySelf {
        case "center": return .center
        case "flex_end", "end", "right": return .trailing
        default: return .leading
        }
    }
}

// MARK: - 控件状态

/// 一个书源发现区的控件状态：infoMap（持久化）、显示名（viewName JS 求值）、动作执行与提示。
@MainActor
final class ExploreControlsModel: ObservableObject {
    let source: BookSource
    @Published private(set) var infoMap: [String: String]
    @Published private(set) var names: [Int: String] = [:]
    @Published var toast: String?
    @Published private(set) var busy: Set<Int> = []
    var onRefresh: (() -> Void)?

    private var kinds: [ExploreKind] = []
    private var debounce: [Int: Task<Void, Never>] = [:]
    private var toastTask: Task<Void, Never>?

    init(source: BookSource) {
        self.source = source
        self.infoMap = ExploreInfoMapStore.shared.get(source.bookSourceUrl)
    }

    func value(_ kind: ExploreKind) -> String { infoMap[kind.title] ?? "" }

    func displayName(_ kind: ExploreKind) -> String {
        if let n = names[kind.index], !n.isEmpty { return n }
        return ExploreControlLogic.literalViewName(kind.viewName) ?? kind.title
    }

    /// 分类（重新）加载后：读回持久化的值、补默认值、求显示名
    func prime(_ kinds: [ExploreKind]) {
        self.kinds = kinds
        let stored = ExploreInfoMapStore.shared.get(source.bookSourceUrl)
        let primed = ExploreControlLogic.primedInfoMap(stored, kinds: kinds)
        if primed != stored { ExploreInfoMapStore.shared.set(primed, for: source.bookSourceUrl) }
        infoMap = primed
        refreshNames()
    }

    private func refreshNames() {
        let dynamic = kinds.filter { k in
            guard let v = k.viewName, !v.isEmpty else { return false }
            return ExploreControlLogic.literalViewName(v) == nil
        }
        guard !dynamic.isEmpty else { return }
        let source = self.source
        let map = infoMap
        Task { @MainActor [weak self] in
            for k in dynamic {
                let name = await ExploreService.viewName(kind: k, source: source, infoMap: map)
                guard let self else { return }
                // legado：求值为空显示 null、出错显示 err；这里出错 / 为空时退回 title，更友好
                if let name, !name.isEmpty, name != "undefined", name != "null" {
                    self.names[k.index] = name
                } else {
                    self.names.removeValue(forKey: k.index)
                }
            }
        }
    }

    private func store(_ key: String, _ value: String) {
        infoMap[key] = value
        ExploreInfoMapStore.shared.set(infoMap, for: source.bookSourceUrl)
    }

    func setText(_ kind: ExploreKind, _ text: String) {
        store(kind.title, text)
        guard kind.action != nil else { return }
        debounce[kind.index]?.cancel()
        debounce[kind.index] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            await self?.run(kind)
        }
    }

    func submitText(_ kind: ExploreKind) {
        guard kind.action != nil else { return }
        debounce[kind.index]?.cancel()
        Task { @MainActor in await run(kind) }
    }

    func tapButton(_ kind: ExploreKind) {
        guard kind.action != nil else {
            showToast("该按钮没有设置动作")
            return
        }
        Task { @MainActor in await run(kind) }
    }

    func toggle(_ kind: ExploreKind) {
        store(kind.title, ExploreControlLogic.nextToggleValue(current: infoMap[kind.title], options: kind.options))
        if kind.action != nil { Task { @MainActor in await run(kind) } }
    }

    func select(_ kind: ExploreKind, _ option: String) {
        guard option != infoMap[kind.title] else { return }
        store(kind.title, option)
        if kind.action != nil { Task { @MainActor in await run(kind) } }
    }

    private func run(_ kind: ExploreKind) async {
        guard !busy.contains(kind.index) else { return }
        busy.insert(kind.index)
        let outcome = await ExploreService.runAction(kind: kind, source: source, infoMap: infoMap)
        busy.remove(kind.index)
        infoMap = outcome.infoMap
        if let err = outcome.error {
            showToast("「\(displayName(kind))」动作出错：\(err)")
        } else if let t = outcome.toasts.last, !t.isEmpty {
            showToast(t)
        }
        refreshNames()
        if outcome.refreshKinds {
            ExploreService.invalidateKinds(for: source)
            onRefresh?()
        }
    }

    func showToast(_ text: String) {
        toast = text
        toastTask?.cancel()
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }
}

// MARK: - 弹性布局（legado FlexboxLayout）

struct ExploreFlexStyleKey: LayoutValueKey {
    static let defaultValue = ExploreFlexStyle.default
}

/// 按 ExploreFlexEngine 折行：每个子项用 `.layoutValue(key: ExploreFlexStyleKey.self, …)` 声明样式
struct ExploreFlexLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 8

    private struct Computed {
        var frames: [ExploreFlexFrame]
        var lineHeights: [CGFloat]
        var itemHeights: [CGFloat]
    }

    private func compute(width: CGFloat, subviews: Subviews) -> Computed {
        let items = subviews.map { sv -> ExploreFlexItem in
            let ideal = sv.sizeThatFits(.unspecified).width
            let w = ideal.isFinite ? max(44, ideal) : width
            return ExploreFlexItem(intrinsicWidth: Double(w), style: sv[ExploreFlexStyleKey.self])
        }
        let frames = ExploreFlexEngine.layout(items, containerWidth: Double(width), spacing: Double(spacing))
        var itemHeights: [CGFloat] = []
        var lineHeights: [CGFloat] = []
        for (i, sv) in subviews.enumerated() {
            let f = frames[i]
            let h = sv.sizeThatFits(ProposedViewSize(width: CGFloat(f.width), height: nil)).height
            itemHeights.append(h)
            while lineHeights.count <= f.line { lineHeights.append(0) }
            lineHeights[f.line] = max(lineHeights[f.line], h)
        }
        return Computed(frames: frames, lineHeights: lineHeights, itemHeights: itemHeights)
    }

    private func containerWidth(_ proposal: ProposedViewSize, subviews: Subviews) -> CGFloat {
        if let w = proposal.width, w.isFinite, w > 0 { return w }
        // 无宽度约束：按全部放一行的理想宽度
        let ideal = subviews.reduce(CGFloat(0)) { $0 + $1.sizeThatFits(.unspecified).width } + spacing * CGFloat(max(0, subviews.count - 1))
        return max(1, ideal)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = containerWidth(proposal, subviews: subviews)
        guard !subviews.isEmpty else { return CGSize(width: width, height: 0) }
        let c = compute(width: width, subviews: subviews)
        let height = c.lineHeights.reduce(0, +) + lineSpacing * CGFloat(max(0, c.lineHeights.count - 1))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let c = compute(width: bounds.width, subviews: subviews)
        var lineTops: [CGFloat] = []
        var y = bounds.minY
        for h in c.lineHeights {
            lineTops.append(y)
            y += h + lineSpacing
        }
        for (i, sv) in subviews.enumerated() {
            let f = c.frames[i]
            let lineH = c.lineHeights[f.line]
            // 行内垂直居中（legado alignSelf 默认 auto → 拉伸 / 居中，这里统一居中）
            let top = lineTops[f.line] + (lineH - c.itemHeights[i]) / 2
            sv.place(at: CGPoint(x: bounds.minX + CGFloat(f.x), y: top),
                     anchor: .topLeading,
                     proposal: ProposedViewSize(width: CGFloat(f.width), height: c.itemHeights[i]))
        }
    }
}

// MARK: - 分类书籍列表（分页）

/// 某个发现分类下的书籍：地址走 AnalyzeUrl（{{page}} / <a,b> / ,{选项} / JS），
/// 列表按 ruleExplore（bookList 为空时退回 ruleSearch）解析；滚动到底自动加载下一页。
struct ExploreBookListView: View {
    let source: BookSource
    let kind: ExploreKind
    /// 分类显示名（viewName 求值后的），为空用 kind.title
    var displayTitle: String? = nil

    @EnvironmentObject private var bookStore: BookStore

    @State private var books: [ExploredBook] = []
    @State private var seenKeys: Set<String> = []
    @State private var nextPage = 1
    @State private var hasMore = true
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var didStart = false
    @State private var addedMessage: String?
    /// 行点按 → 书籍详情
    @State private var detailCandidate: Book?
    @State private var detailIntro: String?
    /// 正在显示的是磁盘缓存的首页（随后被真实结果替换）
    @State private var showingCachedFirstPage = false

    var body: some View {
        Group {
            if books.isEmpty && isLoading {
                ProgressView("正在发现书籍…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if books.isEmpty, let error = errorMessage {
                ContentUnavailableView {
                    Label("发现失败", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("重试") { reset(); loadNext() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if books.isEmpty && didStart && !hasMore {
                ContentUnavailableView(
                    "该分类没有书籍",
                    systemImage: "magnifyingglass",
                    description: Text("规则未从该分类页解析出书籍；可检查书源的 ruleExplore 规则")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(books) { book in
                        exploredRow(book)
                    }
                    footer
                }
                .listStyle(.plain)
                .refreshable { await refresh() }
            }
        }
        .navigationTitle((displayTitle ?? kind.title).isEmpty ? source.bookSourceName : (displayTitle ?? kind.title))
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: Binding(
            get: { detailCandidate != nil },
            set: { if !$0 { detailCandidate = nil } }
        )) {
            if let candidate = detailCandidate {
                BookDetailView(book: candidate, intro: detailIntro)
            }
        }
        .onAppear {
            if !didStart {
                didStart = true
                loadNext()
            }
        }
        .alert("提示", isPresented: Binding(
            get: { addedMessage != nil },
            set: { if !$0 { addedMessage = nil } }
        )) {
            Button("好") { addedMessage = nil }
        } message: {
            Text(addedMessage ?? "")
        }
    }

    @ViewBuilder
    private var footer: some View {
        if hasMore {
            HStack {
                Spacer()
                if let error = errorMessage {
                    VStack(spacing: 4) {
                        Text(error)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Button("加载失败，点此重试") { loadNext() }
                            .font(.footnote)
                            .buttonStyle(.borderless)
                    }
                } else {
                    ProgressView()
                }
                Spacer()
            }
            .listRowSeparator(.hidden)
            .onAppear {
                if errorMessage == nil { loadNext() }
            }
        } else if !books.isEmpty {
            Text("没有更多了")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .listRowSeparator(.hidden)
        }
    }

    @MainActor
    private func refresh() async {
        reset()
        loadNext()
    }

    private func reset() {
        showingCachedFirstPage = false
        books = []
        seenKeys = []
        nextPage = 1
        hasMore = true
        errorMessage = nil
    }

    private func loadNext() {
        guard !isLoading, hasMore, let url = kind.url else { return }
        isLoading = true
        errorMessage = nil
        let page = nextPage
        let source = self.source
        // 首页先显示 1 天内的缓存，请求回来后整体替换
        if page == 1, books.isEmpty, let cached = ExploreService.cachedFirstPage(source: source, kindUrl: url) {
            books = cached
            showingCachedFirstPage = true
        }
        Task { @MainActor in
            do {
                let result = try await ExploreService.books(source: source, kindUrl: url, page: page)
                if page == 1 {
                    ExploreService.saveFirstPage(result, source: source, kindUrl: url)
                    if showingCachedFirstPage {
                        books = []
                        seenKeys = []
                        showingCachedFirstPage = false
                    }
                }
                var added = 0
                var newKeys = seenKeys
                var appended: [ExploredBook] = []
                for book in result {
                    let key = book.bookUrl.isEmpty ? "name:\(book.name)" : book.bookUrl
                    if newKeys.insert(key).inserted {
                        appended.append(book)
                        added += 1
                    }
                }
                seenKeys = newKeys
                books.append(contentsOf: appended)
                nextPage = page + 1
                // 无新书（空页 / 与上一页重复）即视为到底；地址不含分页变量则只取一页
                hasMore = added > 0 && ExploreService.supportsPaging(url)
            } catch {
                errorMessage = error.localizedDescription
                if showingCachedFirstPage {
                    // 刷新失败：保留缓存内容，底部显示错误与「重试」（重试成功后整体替换）
                    errorMessage = "当前为缓存内容，刷新失败：\(error.localizedDescription)"
                } else if books.isEmpty {
                    hasMore = false
                }
            }
            isLoading = false
        }
    }

    private func exploredRow(_ book: ExploredBook) -> some View {
        HStack(alignment: .top, spacing: 12) {
            if !book.coverUrl.isEmpty, let coverURL = URL(string: book.coverUrl) {
                AsyncImage(url: coverURL) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Rectangle().fill(.quaternary)
                }
                .frame(width: 44, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            } else {
                Rectangle().fill(.quaternary)
                    .frame(width: 44, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(book.name.isEmpty ? "（无书名）" : book.name)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                if !book.author.isEmpty {
                    Text(book.author)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if !book.lastChapter.isEmpty {
                    Text("最新：\(book.lastChapter)")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                if !book.intro.isEmpty {
                    Text(book.intro)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer()
            Button {
                addToShelf(book)
            } label: {
                Image(systemName: "plus.circle.fill")
                    .foregroundStyle(.tint)
            }
            .buttonStyle(.borderless)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            // 行点按 → 书籍详情（简介 / 换源 / 加入书架 / 开始阅读）；⊕ 仍为快捷加入
            guard !book.bookUrl.isEmpty else { return }
            detailIntro = book.intro
            detailCandidate = Book.candidate(from: book,
                                             fallbackSourceId: source.bookSourceUrl,
                                             fallbackSourceName: source.bookSourceName)
        }
    }

    private func addToShelf(_ book: ExploredBook) {
        guard !book.bookUrl.isEmpty else {
            addedMessage = "该书目没有可用链接，无法加入书架"
            return
        }
        if bookStore.books.contains(where: { $0.sourceId == source.bookSourceUrl && $0.bookUrl == book.bookUrl }) {
            addedMessage = "《\(book.name)》已在书架"
            return
        }
        let newBook = Book(
            id: UUID().uuidString,
            title: book.name.isEmpty ? "未命名" : book.name,
            author: book.author.isEmpty ? "未知" : book.author,
            format: .txt,
            fileRelativePath: nil,
            remoteURL: book.bookUrl,
            addedAt: Date(),
            fileSize: nil,
            sourceId: source.bookSourceUrl,
            bookUrl: book.bookUrl,
            originName: source.bookSourceName,
            coverRemoteURL: book.coverUrl.isEmpty ? nil : book.coverUrl
        )
        var stored = newBook
        stored.originalSourceId = source.bookSourceUrl
        if !book.lastChapter.isEmpty { stored.latestChapterTitle = book.lastChapter }
        bookStore.addBook(stored)
        addedMessage = "已加入书架：《\(newBook.title)》"
    }
}
