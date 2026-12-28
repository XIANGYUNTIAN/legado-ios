import SwiftUI
import Combine
import Foundation

/// 搜索进度中转：让后台线程能把进度文本推到主线程 @State，
/// 规避 @Sendable 闭包直接捕获 @State 的编译/并发问题。
final class SearchProgressSink: ObservableObject {
    @Published var text: String? = nil
}

/// 搜索模式：模糊 = 关键词作为子串命中书名/作者/简介；精确 = 书名全等关键词或书名
/// 以关键词开头（覆盖《诛仙（全本）》《诛仙前传》等合法变体），或作者全等。据此剔除
/// 「开局签到诛仙神剑」这类关键词仅作书名片段的无关书，同时保留真正的热门书命中。
enum SearchMode: String, CaseIterable {
    case fuzzy
    case precise
}

/// 结果范围：全部 / 只看视频漫画 / 只看书籍。公子反馈「按名称搜视频总搜不到」，
/// 给一个显式筛选，避免视频结果被几百条小说命中淹没。
enum SearchResultKind: String, CaseIterable {
    case all = "全部"
    case media = "视频"
    case book = "书籍"
}

/// 视频类搜索结果的直达播放目标：优先解析成剧集进原生播放器，失败才回退站点浏览器。
struct SearchPlayback: Identifiable {
    let id = UUID()
    let url: URL
    let title: String
    /// v53：非空时可见浏览器会在站点首页自动填词并原生提交搜索表单。
    var autoSearchKeyword: String? = nil
    /// v53：导航到影片详情页后主动点「开始观看 / 第1集」。
    var autoPlayOnDetail: Bool = false
    /// v56：非空 = 自动找片，可见浏览器内依次试站，命中即停。
    var siteQueue: [SiteCandidate] = []
    /// v56：把某站实测结论（站点 URL → 是否命中）回写给搜索页分层。
    var onVerdict: ((String, Bool) -> Void)? = nil
}

/// 无搜索规则、但有可浏览站点的书源：规则搜索遍历不到它们，给一个
/// 「进站查找」出口，覆盖「网页里能搜到能播、搜索页却没有」的影视站点源。
struct SiteShortcut: Identifiable {
    let id: String
    let name: String
    let url: URL
    /// 带关键词的站内搜索结果页；点直达直接落在结果上，不必再手动输一次。
    let searchURL: URL?
}

/// v56：自动找片队列里的一站。纯值，避免把 BookSource 带进 sheet。
struct SiteCandidate: Identifiable {
    let id: String
    let name: String
    let url: URL
}

/// 一个 sheet item 承载两种去向，避免两个 .sheet 同时争抢 presented 状态。
enum SearchPlaybackRoute: Identifiable {
    case episodes(VodEpisodeList)
    case browser(SearchPlayback)
    /// v49：只有一集时直接进原生播放器，不再多一次选集点击
    case direct(BrowserMedia)

    var id: String {
        switch self {
        case .episodes(let l): return "episodes-" + l.id.uuidString
        case .browser(let p): return "browser-" + p.id.uuidString
        case .direct(let m): return "direct-" + m.id.uuidString
        }
    }
}

/// 书源搜索：遍历全部可搜索书源，按 ruleSearch 规则检索书籍，可加入书架；
/// 视频类书源的结果另给「▶ 直接播放」入口（对齐 legado 搜索结果点开即播）。
/// 加入书架的书籍保留 sourceId + bookUrl，阅读时走规则阅读路径。
///
/// searchUrl 三阶段流水线（对齐 legado AnalyzeUrl）：
/// ① analyzeJs —— `@js:` / `<js>` 求值（绑定 key / page / baseUrl / java / source / result）；
/// ② replaceKeyPage —— `{{key}}` / `searchKey` / `{{page}}` / `searchPage` 占位符替换；
/// ③ splitUrlOptions —— 最后按 `,{` 切分 URL 与选项（method / body / headers / charset）。
struct BookSearchView: View {
    @EnvironmentObject private var sourceStore: BookSourceStore
    @EnvironmentObject private var bookStore: BookStore
    @Environment(\.dismiss) private var dismiss

    @State private var keyword = ""
    /// 精准搜索 / 结果类型 / 搜索范围：收进右上 ⋯，并记住上次选择
    @AppStorage("legado.search.mode") private var modeRaw: String = SearchMode.fuzzy.rawValue
    @AppStorage("legado.search.resultKind") private var resultKindRaw: String = SearchResultKind.all.rawValue
    @AppStorage("legado.search.scope") private var scopeRaw: String = "all"
    @ObservedObject private var history = SearchHistoryStore.shared
    /// 同书多源：展开的合并组（组键）
    @State private var expandedGroups: Set<String> = []
    /// 单源范围选择 sheet / 书源管理 / 逐站诊断区
    @State private var showScopeSourcePicker = false
    @State private var showSourceManager = false
    @State private var showDiagnostics = false
    @State private var showClearHistoryConfirm = false
    @State private var results: [ExploredBook] = []
    @State private var isSearching = false
    @StateObject private var progressSink = SearchProgressSink()
    @State private var errorMessage: String?
    @State private var addedMessage: String?
    @State private var sourceErrors: [SourceSearchError] = []
    /// 搜索完成后的诊断摘要（命中/成功未命中/失败/超时统计）
    @State private var searchSummary: String = ""
    /// 当前搜索任务句柄，支持随时取消（停止搜索）
    @State private var searchTask: Task<Void, Never>?
    /// 视频结果直达播放（剧集 / 网页兜底二选一）
    @State private var playback: SearchPlaybackRoute?
    /// 点结果行 → 书籍详情（简介 / 换源 / 加入书架 / 开始阅读）；
    /// 同书多源时带上全部来源，详情页顶部可切换来源
    @State private var detailGroup: SearchDetailSelection?
    /// 正在做直链解析的目标，用来显示进度并防止重复点击
    @State private var resolvingTarget: URL?
    /// 影视站点通用站内搜索（不依赖书源规则），与规则搜索并行
    @State private var siteSearching = false
    @State private var siteResults: [ExploredBook] = []
    @State private var siteTask: Task<Void, Never>?
    /// v49：站内结果对应的剧集直链（纯值 Sendable，主线程再还原成 VodEpisode）
    @State private var sitePlaylists: [String: [SiteEpisode]] = [:]
    /// 逐站站内搜索诊断：哪个站命中几条、哪个站连搜索页都没拿到
    @State private var siteDiagnostics: [String] = []
    /// v56：站点实测结论（关键词|域名 → 是否命中）。只记强信号：
    /// 落到详情页 = 命中；明确空结果 / 验证码 = 未命中。
    @State private var siteVerdicts: [String: Bool] = [:]

    /// 可搜索的书源：配置了含 {{key}} 的 searchUrl 且具备 ruleSearch.bookList
    private var searchableSources: [BookSource] {
        sourceStore.sources.filter { $0.supportsSearch && $0.enabled }
    }

    private var searchKeyword: String {
        keyword.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var mode: SearchMode { SearchMode(rawValue: modeRaw) ?? .fuzzy }
    private var resultKind: SearchResultKind { SearchResultKind(rawValue: resultKindRaw) ?? .all }
    private var scope: SearchScope { SearchScope(raw: scopeRaw) }

    /// 可搜索书源里出现过的分组（搜索范围菜单用）
    private var searchableGroups: [String] {
        SourceGroupLogic.allGroups(searchableSources.map { $0.bookSourceGroup })
    }

    /// 按搜索范围筛出的书源；分组 / 单源已不存在时退回全部
    private var scopedSources: [BookSource] {
        switch scope {
        case .all:
            return searchableSources
        case .group(let g):
            let list = searchableSources.filter { SourceGroupLogic.contains($0.bookSourceGroup, group: g) }
            return list.isEmpty ? searchableSources : list
        case .source(let url):
            let list = searchableSources.filter {
                BookSource.normalizedURL($0.bookSourceUrl) == BookSource.normalizedURL(url)
            }
            return list.isEmpty ? searchableSources : list
        }
    }

    /// 范围的可读标签（无效范围显示「全部书源」）
    private var scopeLabel: String {
        switch scope {
        case .all: return "全部书源"
        case .group(let g):
            return searchableSources.contains { SourceGroupLogic.contains($0.bookSourceGroup, group: g) }
                ? "分组：\(g)" : "全部书源"
        case .source(let url):
            if let s = searchableSources.first(where: {
                BookSource.normalizedURL($0.bookSourceUrl) == BookSource.normalizedURL(url)
            }) {
                return "书源：" + (s.bookSourceName.isEmpty ? s.bookSourceUrl : s.bookSourceName)
            }
            return "全部书源"
        }
    }

    /// 没有 searchUrl / ruleSearch.bookList 的书源根本不进搜索队列。
    /// 站点类影视源（书源详情能进站、站内能搜能播）正属于这一类。
    private var siteShortcuts: [SiteShortcut] {
        guard !searchKeyword.isEmpty else { return [] }
        var out: [SiteShortcut] = []
        for s in sourceStore.sources where s.enabled && !s.supportsSearch {
            // v55：按 siteURLs 全量判采集类（v54 只看 first 会漏「终极
            // 全栖接口聚合」），并顺带查 bookSourceUrl 本身。
            let allURLs = s.siteURLs.map { $0.absoluteString.lowercased() }
                + [s.bookSourceUrl.lowercased()]
            let isCollector = allURLs.contains(where: {
                $0.contains("api.php") || $0.contains("/provide/vod")
                    || $0.contains("/api/vod")
            })
            if isCollector { continue }
            guard let u = s.siteURLs.first else { continue }
            let name = s.bookSourceName.isEmpty ? (u.host ?? u.absoluteString) : s.bookSourceName
            let target = SiteSearchService.target(source: s)
            out.append(SiteShortcut(id: s.bookSourceUrl + "|" + name, name: name, url: u,
                                    searchURL: SiteSearchService.preferredSearchURL(
                                        target: target, keyword: searchKeyword)))
        }
        // 有搜索规则的影视站点源也留一个进站出口：规则失效 / 站点改版时
        // 规则搜索会返回 0 命中，但站内仍能搜到并播放（公子实测的场景）。
        for s in sourceStore.sources where s.enabled && s.supportsSearch
            && (s.isVideoLike || BookSource.looksLikeMediaName(s.bookSourceName)) {
            let allURLs = s.siteURLs.map { $0.absoluteString.lowercased() }
                + [s.bookSourceUrl.lowercased()]
            let isCollector = allURLs.contains(where: {
                $0.contains("api.php") || $0.contains("/provide/vod")
                    || $0.contains("/api/vod")
            })
            if isCollector { continue }
            guard let u = s.siteURLs.first else { continue }
            let name = s.bookSourceName.isEmpty ? (u.host ?? u.absoluteString) : s.bookSourceName
            let key = s.bookSourceUrl + "|" + name
            if out.contains(where: { $0.id == key }) { continue }
            let target = SiteSearchService.target(source: s)
            out.append(SiteShortcut(id: key, name: name, url: u,
                                    searchURL: SiteSearchService.preferredSearchURL(
                                        target: target, keyword: searchKeyword)))
        }
        guard !out.isEmpty else { return [] }
        let k = searchKeyword.lowercased()
        return Array(out.sorted { a, b -> Bool in
            let am = BookSource.looksLikeMediaName(a.name) ? 1 : 0
            let bm = BookSource.looksLikeMediaName(b.name) ? 1 : 0
            if am != bm { return am > bm }
            let ak = a.name.lowercased().contains(k) ? 1 : 0
            let bk = b.name.lowercased().contains(k) ? 1 : 0
            if ak != bk { return ak > bk }
            return a.name < b.name
        }.prefix(12))
    }

    /// 参与通用站内搜索的影视站点。
    /// v46 缺陷：按书源名称排序取前 10，720 源里排在末尾但真正能用的影视站
    /// 从未被查；且「站点直达」列出的站与被查的站不是同一批。现在以用户可见的
    /// 站点直达列表为优先，再补其他影视源，上限 24。
    private var siteTargets: [SiteTarget] {
        let list = sourceStore.sources.filter { s in
            guard s.enabled, !s.siteURLs.isEmpty else { return false }
            // v51：v50 诊断里 16 站仍混进起点中文 / 178 漫画网 / 再漫画 / SF 漫画，
            // 原因是 isComicLike 被当成准入信号、comment 里的「视频」字样误命中。
            // 影视站内搜索只收影视类源，先按名称与分组剔除文本 / 图片站。
            let label = (s.bookSourceName + " " + (s.bookSourceGroup ?? "")
                         + " " + String(s.bookSourceComment.prefix(160))).lowercased()
            let textSite = ["小说", "漫画", "阅读", "文库", "书城", "起点",
                            "笔趣", "本子", "画集", "txt", "书库", "书屋",
                            "文章", "博客", "网文", "轻小说", "书源"]
            if textSite.contains(where: { label.contains($0) }) { return false }
            // v54：诊断里「五六书库 / 霹雳书屋 / 迷途谷 / 乐乎文章 /
            // 香蕉视频(ios.bxguwen.com)」名称不带黑名单词却占掉 16 站配额。
            let hosts = s.siteURLs.map { $0.absoluteString.lowercased() }
                                  .joined(separator: " ")
            let novelHosts = ["bxguwen", "pinshu", "lofter", "sudugu",
                              "pilisuwu", "wenku", "novel", "book.", "read."]
            if novelHosts.contains(where: { hosts.contains($0) }) { return false }
            if s.isVideoLike { return true }
            if BookSource.looksLikeMediaName(s.bookSourceName)
                || BookSource.looksLikeMediaName(s.bookSourceComment) { return true }
            guard !s.supportsSearch else { return false }
            let g = (s.bookSourceGroup ?? "").lowercased()
            return ["影视", "视频", "电影", "剧集", "采集", "资源"]
                .contains { g.contains($0) }
        }
        let visible = Set(siteShortcuts.compactMap { item -> String? in
            guard let first = item.id.split(separator: "|", maxSplits: 1).first else {
                return nil
            }
            return String(first)
        })
        let sorted = list.sorted { a, b in
            let av = visible.contains(a.bookSourceUrl) ? 1 : 0
            let bv = visible.contains(b.bookSourceUrl) ? 1 : 0
            if av != bv { return av > bv }
            let am = BookSource.looksLikeMediaName(a.bookSourceName) ? 1 : 0
            let bm = BookSource.looksLikeMediaName(b.bookSourceName) ? 1 : 0
            if am != bm { return am > bm }
            return a.bookSourceName < b.bookSourceName
        }
        return Array(sorted.prefix(16).map { SiteSearchService.target(source: $0) })
    }

    /// v55：站点直达是主路径，必须始终可见。v53 交付说明写「始终可见」，
    /// 代码却仍带 !isSearching —— 精确模式全源遍历几分钟内入口被藏，
    /// 而站内任务几秒就结束并写上了终局文案，第 10 / 12 轮真机的
    /// 「图 1 无入口 / 一分钟后图 3 有入口」就是这个时间差。
    private var hasSiteSection: Bool {
        !siteShortcuts.isEmpty
    }

    /// 无可用搜索书源时的可操作诊断：按条件逐层排查，告诉用户差在哪、怎么补
    private var searchUnavailableReason: String {
        let all = sourceStore.sources
        guard !all.isEmpty else {
            return "尚未导入任何书源。请到「我的 › 书源管理」顶部点「粘贴/网址」「本地文件」或「扫码」导入 legado 书源 JSON。"
        }
        let trimmedSearchURLCount = all.filter {
            !($0.searchUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.count
        let withPlaceholder = all.filter {
            let raw = $0.searchUrl ?? ""
            return raw.contains("{{key}}") || raw.contains("searchKey")
                || raw.lowercased().hasPrefix("@js:") || raw.hasPrefix("<js>")
        }.count
        let withRule = all.filter { !($0.ruleSearch?.bookList ?? "").isEmpty }.count
        let disabledCount = all.filter { !$0.enabled }.count

        if trimmedSearchURLCount < all.count {
            return "已导入 \(all.count) 个书源，仅 \(trimmedSearchURLCount) 个带 searchUrl 字段。缺失该字段的多为旧版本导入（当时未持久化 searchUrl）——请到「书源」页重新导入同一份书源 JSON 即可刷新。"
        }
        if withPlaceholder < trimmedSearchURLCount {
            return "书源的搜索地址均不含 {{key}} / searchKey 占位符（或 @js: 构造形式），无法拼接搜索请求。"
        }
        if withRule < withPlaceholder {
            return "书源缺少 ruleSearch.bookList 规则，无法解析搜索结果。"
        }
        if disabledCount == all.count {
            return "全部 \(all.count) 个书源均被停用。请到「书源」页开启后再搜索。"
        }
        return "已导入 \(all.count) 个书源，但均不满足搜索条件（需 searchUrl 含 {{key}}/searchKey 占位符或 @js: 构造 + ruleSearch.bookList 规则，且书源处于启用状态）。"
    }

    var body: some View {
        NavigationStack {
            Group {
                if searchableSources.isEmpty {
                    ContentUnavailableView {
                        Label("没有可搜索的书源", systemImage: "magnifyingglass")
                    } description: {
                        Text(searchUnavailableReason)
                    }
                } else {
                    searchContent
                }
            }
            .navigationTitle("搜索")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    optionsMenu
                }
            }
            .sheet(isPresented: $showScopeSourcePicker) {
                SearchScopeSourcePicker(sources: searchableSources) { picked in
                    scopeRaw = SearchScope.source(picked.bookSourceUrl).raw
                }
            }
            .navigationDestination(isPresented: $showSourceManager) {
                SourceListView()
            }
            .onAppear {
                if let d = UserDefaults.standard.dictionary(forKey: Self.verdictStoreKey)
                            as? [String: Bool] { siteVerdicts = d }
            }
            .onDisappear { searchTask?.cancel() }
            .navigationDestination(isPresented: Binding(
                get: { detailGroup != nil },
                set: { if !$0 { detailGroup = nil } }
            )) {
                if let sel = detailGroup {
                    SearchBookDetailHost(books: sel.books, initialIndex: sel.index,
                                         cleanTitle: { cleanTitle($0) })
                }
            }
            .sheet(item: $playback) { route in
                Group {
                    switch route {
                    case .episodes(let list):
                        VodEpisodeSheet(list: list)
                    case .browser(let target):
                        SourceBrowserView(title: target.title,
                                          initialURL: target.url,
                                          autoSearchKeyword: target.autoSearchKeyword,
                                          autoPlayOnDetail: target.autoPlayOnDetail,
                                          siteQueue: target.siteQueue,
                                          onVerdict: target.onVerdict)
                    case .direct(let media):
                        BrowserPlayerSheet(media: media)
                    }
                }
            }
            .confirmationDialog("清空搜索历史？", isPresented: $showClearHistoryConfirm, titleVisibility: .visible) {
                Button("清空 \(history.items.count) 条", role: .destructive) { history.clear() }
                Button("取消", role: .cancel) { }
            }
            .alert("提示", isPresented: .constant(addedMessage != nil)) {
                Button("好") { addedMessage = nil }
            } message: {
                Text(addedMessage ?? "")
            }
        }
    }

    // MARK: - 搜索界面

    private var searchContent: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                // 当前搜索条件（范围 / 精准 / 结果类型）——点开即 ⋯ 同款菜单
                Menu {
                    optionsMenuContent
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                        Text("\(scopeLabel)（\(scopedSources.count)）· \(mode == .precise ? "精准" : "模糊") · \(resultKind.rawValue)结果")
                            .lineLimit(1)
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                if siteSearching {
                    Text("正在运行逐站诊断…")
                        .font(.caption2)
                        .foregroundStyle(.tint)
                }
                if !siteResults.isEmpty {
                    Text("站内命中 \(siteResults.count) 条 · 点 ▶ 直接播放")
                        .font(.caption2)
                        .foregroundStyle(.green)
                }
                if showDiagnostics && !siteTargets.isEmpty {
                    DisclosureGroup("站内逐站诊断（手动）· " + String(siteDiagnostics.count) + " 站") {
                        if siteSearching {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("正在逐站诊断…")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Button("停止诊断") {
                                siteTask?.cancel()
                                siteTask = nil
                                siteSearching = false
                            }
                            .font(.caption2)
                        } else {
                            Button("运行逐站诊断") { runSiteDiagnostics() }
                                .font(.caption2)
                                .disabled(searchKeyword.isEmpty || siteTargets.isEmpty)
                            Text("按当前关键词逐站试搜，会创建隐藏网页并消耗流量；默认不自动运行。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(siteDiagnostics, id: \.self) { line in
                            Text(line)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.caption2)
                }

                // 关键词 + 搜索 / 停止
                HStack(spacing: 8) {
                    TextField("书名 / 视频名 / 作者", text: $keyword)
                        .textFieldStyle(.roundedBorder)
                        .submitLabel(.search)
                        .onSubmit(of: .text) { if !isSearching { runSearch() } }
                    Button {
                        if isSearching {
                            stopSearch()
                        } else {
                            runSearch()
                        }
                    } label: {
                        if isSearching {
                            Text("停止").frame(width: 56)
                        } else {
                            Text("搜索").frame(width: 56)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!isSearching && keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding()

            if let progress = progressSink.text {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(progress)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal)
                .padding(.bottom, 6)
            }

            if let error = errorMessage, !hasSiteSection, siteResults.isEmpty {
                ContentUnavailableView {
                    Label("搜索结束", systemImage: "exclamationmark.magnifyingglass")
                } description: {
                    Text(error)
                }
            } else if results.isEmpty && siteResults.isEmpty && sourceErrors.isEmpty && searchSummary.isEmpty
                        && !isSearching && progressSink.text == nil {
                if history.items.isEmpty {
                    ContentUnavailableView {
                        Label("输入关键词开始搜索", systemImage: "text.magnifyingglass")
                    } description: {
                        Text("将在「\(scopeLabel)」中按书名 / 视频名 / 作者搜索；同一本书的多个来源会合并显示")
                    }
                } else {
                    historyList
                }
            } else if displayedResults.isEmpty && !hasSiteSection
                        && !isSearching && progressSink.text == nil {
                ContentUnavailableView {
                    Label("当前范围没有结果", systemImage: "line.3.horizontal.decrease.circle")
                } description: {
                    Text("本轮共搜到 \(allResults.count) 条，切到「全部」查看")
                }
            } else {
                List {
                    if resultKind == .media && !allResults.isEmpty
                        && !allResults.contains(where: { isMediaResult($0) }) {
                        Section {
                            // v58：逐站诊断改为手动触发，siteSearching 只在用户
                            // 主动点「运行逐站诊断」时才为 true，不再把主搜索的
                            // 等待伪装成「站点还在搜」。
                            // 用 if 分支而非 Text(condition ? a : b)，避免插值字符串
                            // 在 LocalizedStringKey / String 重载间产生歧义。
                            if siteSearching {
                                Text("逐站诊断进行中…下方站点可点进去搜索")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("可在 \(siteShortcuts.count) 个影视站点进站搜索「\(searchKeyword)」· 各站片库不同，搜到才播")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    ForEach(displayedGroups) { group in
                        resultRow(group.primary, group: group)
                        if group.sourceCount > 1 && expandedGroups.contains(group.id) {
                            ForEach(group.books.dropFirst()) { alt in
                                sourceAltRow(alt, group: group)
                            }
                        }
                    }

                    if hasSiteSection && displayedResults.isEmpty {
                        Section {
                            Text("本轮规则搜索共 \(allResults.count) 条，当前范围没有匹配项。以下书源没有搜索规则，需进站查找：")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if hasSiteSection {
                        Section("影视站点 · 进站搜索") {
                            // v56：一次点、只把能播的留下。可见浏览器内串行试站，
                            // 读到明确空结果 / 验证码就自动切下一站，落到详情页即停。
                            Button {
                                startAutoFind()
                            } label: {
                                HStack {
                                    Image(systemName: "magnifyingglass")
                                        .foregroundStyle(.tint)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("自动找片")
                                            .font(.subheadline.weight(.semibold))
                                        Text("依次在 \(siteShortcuts.count) 个站点搜「\(searchKeyword)」· 搜到才停")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .buttonStyle(.plain)
                            ForEach(hitSites) { shortcut in
                                siteRow(shortcut, hit: true)
                            }
                            ForEach(untestedSites) { shortcut in
                                siteRow(shortcut, hit: false)
                            }
                            if !missedSites.isEmpty {
                                DisclosureGroup("未搜到 · " + String(missedSites.count) + " 个站点") {
                                    ForEach(missedSites) { shortcut in
                                        siteRow(shortcut, hit: false)
                                    }
                                }
                            }
                        }
                    }
                    if !sourceErrors.isEmpty {
                        Section("以下书源未返回结果或失败") {
                            ForEach(sourceErrors) { err in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(err.name)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Text(err.message)
                                        .font(.caption2)
                                        .foregroundStyle(.red)
                                }
                            }
                        }
                    }
                    if !searchSummary.isEmpty {
                        Section {
                            Text(searchSummary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: .infinity)
                        }
                    }
                }
                .listStyle(.plain)
            }

            Spacer(minLength: 0)
        }
    }


    // MARK: - 合并结果行

    /// 合并组的主行（首个来源的封面 / 简介 / 最新章节 + 来源数）
    @ViewBuilder
    private func resultRow(_ book: ExploredBook, group: SearchMergedGroup) -> some View {
        HStack(alignment: .top, spacing: 12) {
            if !book.coverUrl.isEmpty, let coverURL = URLSanitizer.sanitize(book.coverUrl) {
                AsyncImage(url: coverURL)
                    .frame(width: 44, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            } else {
                Rectangle().fill(.quaternary)
                    .frame(width: 44, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(cleanTitle(book.name))
                    .font(.body)
                    .foregroundStyle(.primary)
                if !book.author.isEmpty {
                    Text(book.author)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !book.lastChapter.isEmpty {
                    Text("最新：\(book.lastChapter)")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                if !book.intro.isEmpty {
                    Text(book.intro)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                sourceLine(book, group: group)
            }
            Spacer()
            if let target = playbackTarget(for: book) {
                Button {
                    Task { await resolvePlayback(target: target,
                                                 name: book.name,
                                                 key: book.bookUrl) }
                } label: {
                    if resolvingTarget == target {
                        ProgressView()
                    } else {
                        Image(systemName: "play.circle.fill")
                            .foregroundStyle(.tint)
                    }
                }
                .buttonStyle(.borderless)
                .disabled(resolvingTarget != nil)
            } else if book.intro.hasPrefix("站内搜索"),
                      let page = URLSanitizer.sanitize(book.bookUrl) {
                // v52：详情页结果明确标成网页入口，不再伪装成可播 ▶
                Button {
                    playback = .browser(SearchPlayback(url: page,
                                                       title: book.name))
                } label: {
                    Image(systemName: "safari")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
            }
            if !book.intro.hasPrefix("站内搜索") {
                Button {
                    addToShelf(book)
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .foregroundStyle(.tint)
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture { openDetail(group, index: 0) }
    }

    /// 来源行：单源显示书源名；多源显示「书源名 等 N 个来源」+ 展开箭头
    @ViewBuilder
    private func sourceLine(_ book: ExploredBook, group: SearchMergedGroup) -> some View {
        if group.sourceCount > 1 {
            Button {
                if expandedGroups.contains(group.id) { expandedGroups.remove(group.id) }
                else { expandedGroups.insert(group.id) }
            } label: {
                HStack(spacing: 4) {
                    Text("\(book.sourceName) 等 \(group.sourceCount) 个来源")
                    Image(systemName: expandedGroups.contains(group.id) ? "chevron.up" : "chevron.down")
                }
                .font(.caption2)
                .foregroundStyle(.tint)
            }
            .buttonStyle(.borderless)
        } else if !book.sourceName.isEmpty {
            Text("来源：\(book.sourceName)")
                .font(.caption2)
                .foregroundStyle(.tint)
        }
    }

    /// 展开后的其他来源行：点行进该来源的详情，+ 用该来源加入书架
    private func sourceAltRow(_ book: ExploredBook, group: SearchMergedGroup) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.turn.down.right")
                .font(.caption2)
                .foregroundStyle(.tertiary)
            VStack(alignment: .leading, spacing: 2) {
                Text(book.sourceName.isEmpty ? book.sourceId : book.sourceName)
                    .font(.caption)
                if !book.lastChapter.isEmpty {
                    Text("最新：\(book.lastChapter)")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            Spacer()
            if !book.intro.hasPrefix("站内搜索") {
                Button {
                    addToShelf(book)
                } label: {
                    Image(systemName: "plus.circle")
                        .foregroundStyle(.tint)
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.leading, 56)
        .contentShape(Rectangle())
        .onTapGesture {
            if let idx = group.books.firstIndex(where: { $0.id == book.id }) {
                openDetail(group, index: idx)
            }
        }
    }

    // MARK: - ⋯ 搜索选项

    private var optionsMenu: some View {
        Menu {
            optionsMenuContent
        } label: {
            Image(systemName: "ellipsis.circle")
        }
    }

    @ViewBuilder
    private var optionsMenuContent: some View {
        Toggle(isOn: Binding(
            get: { mode == .precise },
            set: { modeRaw = ($0 ? SearchMode.precise : SearchMode.fuzzy).rawValue }
        )) {
            Label("精准搜索", systemImage: "scope")
        }
        Picker(selection: $resultKindRaw) {
            ForEach(SearchResultKind.allCases, id: \.self) { kind in
                Text(kind.rawValue + "结果").tag(kind.rawValue)
            }
        } label: {
            Label("结果类型", systemImage: "square.stack")
        }
        .pickerStyle(.menu)
        Menu {
            Button {
                scopeRaw = SearchScope.all.raw
            } label: {
                if scope == .all { Label("全部书源", systemImage: "checkmark") } else { Text("全部书源") }
            }
            if !searchableGroups.isEmpty {
                Menu("按分组") {
                    ForEach(searchableGroups, id: \.self) { g in
                        Button {
                            scopeRaw = SearchScope.group(g).raw
                        } label: {
                            if scope == .group(g) { Label(g, systemImage: "checkmark") } else { Text(g) }
                        }
                    }
                }
            }
            Button("选择单个书源…") { showScopeSourcePicker = true }
        } label: {
            Label("搜索范围：" + scopeLabel, systemImage: "books.vertical")
        }
        Divider()
        Button {
            showSourceManager = true
        } label: {
            Label("书源管理", systemImage: "server.rack")
        }
        if !siteTargets.isEmpty {
            Button {
                showDiagnostics.toggle()
            } label: {
                Label(showDiagnostics ? "隐藏逐站诊断" : "逐站诊断", systemImage: "stethoscope")
            }
        }
        if !history.items.isEmpty {
            Button(role: .destructive) {
                showClearHistoryConfirm = true
            } label: {
                Label("清空搜索历史", systemImage: "trash")
            }
        }
    }

    // MARK: - 搜索历史

    private var historyList: some View {
        List {
            Section {
                ForEach(history.items, id: \.self) { item in
                    Button {
                        keyword = item
                        runSearch()
                    } label: {
                        HStack {
                            Image(systemName: "clock.arrow.circlepath")
                                .foregroundStyle(.secondary)
                            Text(item)
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "arrow.up.left")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            history.remove(item)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            } header: {
                HStack {
                    Text("搜索历史")
                    Spacer()
                    Button("清空") { showClearHistoryConfirm = true }
                        .font(.caption)
                }
            }
        }
        .listStyle(.plain)
    }

    // MARK: - 结果范围筛选

    /// 搜索结果本身不带类型字段。v45 前只靠「来源书源 isVideoLike」这一个启发式，
    /// 判错一次就全链路失效：结果被「视频」范围筛掉、精确模式剔掉、▶ 也不给。
    /// 改为「书源 + 结果文本 + 链接路径」三通道，任一命中即按媒体处理。
    /// 规则结果与站内结果合并（按详情链接去重）。两路写入不同 @State，
    /// 规则搜索的流式刷新不会把先到的站内结果冲掉。
    private var allResults: [ExploredBook] {
        var seen = Set(results.map { $0.bookUrl.lowercased() })
        var out = results
        for b in siteResults {
            let k = b.bookUrl.lowercased()
            if seen.contains(k) { continue }
            seen.insert(k)
            out.append(b)
        }
        return out
    }

    private var displayedResults: [ExploredBook] {
        var base: [ExploredBook] = []
        switch resultKind {
        case .all: base = allResults
        case .media:
            // v56：视频范围没有媒体结果时不再把全部书源结果倒出来
            //（第 13 轮真机两条空标题「来源：涨姿势」行就是这么来的）。
            // 空白由始终可见的影视站点区承接。
            base = allResults.filter { isMediaResult($0) }
        case .book: base = allResults.filter { !isMediaResult($0) }
        }
        let valid = base.filter { hasUsableTitle($0.name) }
        let k = searchKeyword.lowercased()
        guard !k.isEmpty else { return valid }
        // 全源并发的完成顺序不等于相关度；把精确命中提到最前面，免得要找的剧
        // 被几十条小说命中压在列表底部。
        return valid.sorted { relevance($0, k) > relevance($1, k) }
    }

    /// 同书多源合并（书名 + 作者规范化后相同），legado 式排序：
    /// 全等 > 包含 > 其余，档内按来源数降序。站内网页入口不参与合并。
    private var displayedGroups: [SearchMergedGroup] {
        let list = displayedResults
        let merged = SearchResultMerger.merge(
            list,
            name: { $0.intro.hasPrefix("站内搜索") ? "" : cleanTitle($0.name) },
            author: { $0.author },
            source: { $0.sourceId })
        return SearchResultMerger.ranked(merged, keyword: searchKeyword).map {
            SearchMergedGroup(id: $0.key + "#" + ($0.items.first?.bookUrl ?? ""), books: $0.items,
                              sourceCount: max(1, $0.sourceCount))
        }
    }

    private func relevance(_ book: ExploredBook, _ k: String) -> Int {
        let n = book.name.lowercased()
        if n == k { return 4 }
        if n.hasPrefix(k) { return 3 }
        if n.contains(k) { return 2 }
        if book.author.lowercased().contains(k) { return 1 }
        return 0
    }

    /// v54：部分书源把 HTML 片段塞进标题
    ///（`<span class="text">暂无专辑</span>` 会原样显示在结果行）。
    private func cleanTitle(_ raw: String) -> String {
        guard raw.contains("<") else { return raw }
        var s = raw
        if let rx = RegexCache.shared.regex("<[^>]+>", options: []) {
            let range = NSRange(location: 0, length: s.utf16.count)
            s = rx.stringByReplacingMatches(in: s, range: range, withTemplate: " ")
        }
        let entities = ["&nbsp;": " ", "&amp;": "&", "&lt;": "<",
                        "&gt;": ">", "&quot;": "\"", "&#39;": "'"]
        for (k, v) in entities { s = s.replacingOccurrences(of: k, with: v) }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// v56：书源把空标题 / HTML 残片 / 纯符号当结果返回时不进结果区。
    private func hasUsableTitle(_ raw: String) -> Bool {
        let s = cleanTitle(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.count >= 2 else { return false }
        return s.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }

    // MARK: - v56 站点实测分层

    private static let verdictStoreKey = "legado.siteVerdicts.v1"

    private func verdictKey(_ raw: String) -> String {
        let host = URL(string: raw)?.host ?? raw
        return searchKeyword.lowercased() + "|" + host.lowercased()
    }

    private func recordVerdict(_ siteURL: String, hit: Bool) {
        var d = siteVerdicts
        d[verdictKey(siteURL)] = hit
        siteVerdicts = d
        UserDefaults.standard.set(d, forKey: Self.verdictStoreKey)
    }

    private var hitSites: [SiteShortcut] {
        siteShortcuts.filter { siteVerdicts[verdictKey($0.url.absoluteString)] == true }
    }

    private var missedSites: [SiteShortcut] {
        siteShortcuts.filter { siteVerdicts[verdictKey($0.url.absoluteString)] == false }
    }

    private var untestedSites: [SiteShortcut] {
        siteShortcuts.filter { siteVerdicts[verdictKey($0.url.absoluteString)] == nil }
    }

    /// v56：按「命中 → 未测 → 未命中」排队列，命中站优先重试。
    private func startAutoFind() {
        let ordered = hitSites + untestedSites + missedSites
        guard let first = ordered.first else { return }
        let queue = ordered.map {
            SiteCandidate(id: $0.url.absoluteString, name: $0.name, url: $0.url)
        }
        playback = .browser(SearchPlayback(
            url: first.url,
            title: first.name,
            autoSearchKeyword: searchKeyword,
            autoPlayOnDetail: true,
            siteQueue: queue,
            onVerdict: { siteURL, hit in
                self.recordVerdict(siteURL, hit: hit)
            }))
    }

    @ViewBuilder
    private func siteRow(_ shortcut: SiteShortcut, hit: Bool) -> some View {
        Button {
            playback = .browser(SearchPlayback(
                url: shortcut.url,
                title: shortcut.name,
                autoSearchKeyword: searchKeyword,
                autoPlayOnDetail: true,
                onVerdict: { siteURL, ok in
                    self.recordVerdict(siteURL, hit: ok)
                }))
        } label: {
            HStack {
                if hit {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    Image(systemName: "play.rectangle")
                        .foregroundStyle(.tint)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(shortcut.name)
                        .font(.subheadline)
                    if hit {
                        Text("✓ 已搜到并播放")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("自动搜「\(searchKeyword)」· 搜到才播")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .buttonStyle(.plain)
    }

    private func isMediaResult(_ book: ExploredBook) -> Bool {
        // 通用站内搜索产出的结果本来就来自影视站点，不再走名称 / 路径启发式。
        if book.intro.hasPrefix("站内搜索") { return true }
        if sourceLooksLikeMedia(book) { return true }
        let text = "\(book.name) \(book.intro) \(book.lastChapter) \(book.sourceName)".lowercased()
        let patterns = ["第[0-9]+集", "共[0-9]+集", "全[0-9]+集", "更新至", "连载中",
                        "1080p", "720p", "2160p", "4k", "蓝光", "正片", "剧场版",
                        "预告片", "国语版", "未删减", "第[0-9]+季", "ep[0-9]+", "ova"]
        for p in patterns {
            if text.range(of: p, options: .regularExpression) != nil { return true }
        }
        let link = book.bookUrl.lowercased()
        let pathHints = ["/series/", "/vod/", "/video/", "/play/", "/movie/",
                         "/drama/", "/watch/", "/bangumi/", "m3u8", ".mp4",
                         "vod_play_url", "provide/vod"]
        return pathHints.contains { link.contains($0) }
    }

    private func sourceLooksLikeMedia(_ book: ExploredBook) -> Bool {
        guard !book.sourceId.isEmpty else { return false }
        // v54：漫画源不再作为「视频结果」的准入信号（图 4 里卡拉漫画、
        // 蜻蜓M 混进视频范围）。漫画阅读仍走 ComicPagesView，不依赖 ▶。
        return sourceStore.sources.contains {
            BookSource.normalizedURL($0.bookSourceUrl) == BookSource.normalizedURL(book.sourceId)
                && $0.isVideoLike
        }
    }

    // MARK: - 多源搜索逻辑

    /// 启动全源并发搜索：委托 SearchCoordinator 在后台线程执行（避免主线程死锁），
    /// 完成后切回主线程应用结果。
    private func runSearch() {
        let trimmedKeyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKeyword.isEmpty else { return }
        let allSources = scopedSources
        history.add(trimmedKeyword)
        expandedGroups = []
        // 视频 / 图片源优先入队：命中达标停止入队时不会被整批跳过
        let sources = allSources.filter { $0.isVideoLike || $0.isComicLike }
            + allSources.filter { !($0.isVideoLike || $0.isComicLike) }
        guard !sources.isEmpty else {
            errorMessage = "没有可搜索的书源"
            return
        }

        searchTask?.cancel()
        siteTask?.cancel()
        siteTask = nil
        // v58：逐站诊断改为诊断区手动触发。v55 起其结果已不进结果区，
        // 自动跑只是白烧 8 站并发 HTTP（峰值约 80 请求）+ 最多 16 站 /
        // 6 路并发隐藏 WKWebView（每站 11s 超时）。功能完整保留在
        // runSiteDiagnostics()，只是默认不再随每次搜索启动。
        siteSearching = false
        results = []
        siteResults = []
        siteDiagnostics = []
        sitePlaylists = [:]
        sourceErrors = []
        errorMessage = nil
        isSearching = true
        progressSink.text = "正在搜索 \(sources.count) 个书源…"
        let currentMode = mode
        let keywordCopy = trimmedKeyword
        // 搜索超时 15s：仅对「可达但偏慢」的书源生效（连接被拒等错误是亚秒级失败，
        // 不占用超时）；超时不再重试（见 NetworkService.isTransient），避免 3× 等待。
        // 全局预算 600s：720 源实测大量超时/死源会快速消耗预算，导致可达源被饿死而 0 结果；
        // 上调到 600s 让更多源被真实尝试。单源超时 20s：放行偏慢但可达的源。
        let searchTimeout: TimeInterval = 20
        let globalBudget: TimeInterval = 600

        let sink = progressSink
        searchTask = Task.detached(priority: .userInitiated) {
            // onStream：每完成一批就把当前命中/失败推上屏，结果实时可见，
            // 不再等 200+s 全跑完才一次性刷新（此前命中永远"最后一刻"才出现）。
            let outcome = await SearchCoordinator.run(
                keyword: keywordCopy,
                mode: currentMode,
                sources: sources,
                searchTimeout: searchTimeout,
                globalBudget: globalBudget,
                onProgress: { text in DispatchQueue.main.async { sink.text = text } },
                onStream: { books, errors in
                    DispatchQueue.main.async {
                        results = books
                        sourceErrors = errors
                    }
                },
                hitTarget: 50
            )
            await MainActor.run {
                results = outcome.results
                sourceErrors = outcome.errors
                searchSummary = outcome.summary
                errorMessage = outcome.errorMessage
                isSearching = false
                progressSink.text = nil
            }
        }
    }

    /// v58：逐站诊断改为手动触发。执行内容与原先自动运行的
    /// SiteSearchService.searchReport 完全一致（含 sitePlaylists 回填），
    /// 只是不再随每次搜索自动消耗 CPU / 内存 / 流量。
    private func runSiteDiagnostics() {
        guard !siteSearching else { return }
        let kw = searchKeyword
        let targets = siteTargets
        guard !kw.isEmpty, !targets.isEmpty else { return }
        siteTask?.cancel()
        siteDiagnostics = []
        sitePlaylists = [:]
        siteSearching = true
        siteTask = Task.detached(priority: .userInitiated) {
            let report = await SiteSearchService.searchReport(targets: targets,
                                                               keyword: kw)
            if Task.isCancelled { return }
            await MainActor.run {
                siteSearching = false
                siteDiagnostics = report.lines
                var seen = Set<String>()
                var added: [ExploredBook] = []
                var playlists: [String: [SiteEpisode]] = [:]
                for h in report.hits {
                    let key = h.url.lowercased()
                    if seen.contains(key) { continue }
                    seen.insert(key)
                    // 纯值结构可安全跨 actor；VodEpisode 在主线程还原
                    if !h.episodes.isEmpty { playlists[h.url] = h.episodes }
                    added.append(ExploredBook(
                        name: h.name,
                        author: "",
                        intro: "站内搜索 · 影视",
                        bookUrl: h.url,
                        coverUrl: "",
                        lastChapter: "",
                        sourceId: h.sourceId,
                        sourceName: h.sourceName
                    ))
                }
                guard !added.isEmpty else { return }
                // v55：隐藏 WebView 抽链接 → 结果行点 ▶ 这条链路十二轮
                // 在放宽（49 条假命中）与收紧（归零）之间摆动，从未稳定。
                // 降级为纯诊断，只写 siteDiagnostics / sitePlaylists，
                // 不再往结果区塞行；主路径是下方可见网页一条龙。
                sitePlaylists = playlists
                errorMessage = nil
            }
        }
    }

    /// 随时停止：取消任务 + 取消在途网络与已入队 Operation，实现「点停止马上停」
    private func stopSearch() {
        searchTask?.cancel()
        searchTask = nil
        // 立即终止搜索会话：cancelAllOperations 让未开始的源不再执行，
        // cancelActiveRequests 让在途网络请求立即抛错收尾，无需等 20s 超时。
        SearchCoordinator.stopCurrent()
        siteTask?.cancel()
        siteTask = nil
        isSearching = false
        siteSearching = false
        progressSink.text = nil
    }

    /// 结果行点按 → 书籍详情（带同书全部来源，详情顶部可切换）。站内网页入口（无书源规则可读）不进详情。
    private func openDetail(_ group: SearchMergedGroup, index: Int) {
        let usable = group.books.filter {
            !$0.intro.hasPrefix("站内搜索") && !$0.sourceId.isEmpty && !$0.bookUrl.isEmpty
        }
        guard !usable.isEmpty, !group.books.isEmpty else { return }
        let target = group.books.indices.contains(index) ? group.books[index] : group.books[0]
        let idx = usable.firstIndex(where: { $0.id == target.id }) ?? 0
        detailGroup = SearchDetailSelection(books: usable, index: idx)
    }

    private func addToShelf(_ book: ExploredBook) {
        guard !book.sourceId.isEmpty else {
            addedMessage = "该书目缺少来源书源，无法加入书架"
            return
        }
        guard !book.bookUrl.isEmpty else {
            addedMessage = "该书目没有可用链接，无法加入书架"
            return
        }
        // 去重：同一书源同一 bookUrl 已在书架则跳过
        if bookStore.books.contains(where: { $0.sourceId == book.sourceId && $0.bookUrl == book.bookUrl }) {
            addedMessage = "《\(book.name)》已在书架"
            return
        }
        let newBook = Book(
            id: UUID().uuidString,
            title: book.name,
            author: book.author.isEmpty ? "未知" : book.author,
            format: .txt,
            fileRelativePath: nil,
            remoteURL: book.bookUrl,
            addedAt: Date(),
            fileSize: nil,
            sourceId: book.sourceId,
            bookUrl: book.bookUrl,
            originName: book.sourceName,
            coverRemoteURL: book.coverUrl.isEmpty ? nil : book.coverUrl
        )
        var stored = newBook
        stored.originalSourceId = book.sourceId
        if !book.lastChapter.isEmpty { stored.latestChapterTitle = book.lastChapter }
        bookStore.addBook(stored)
        addedMessage = "已加入书架：《\(book.name)》"
    }

    // MARK: - 视频结果直达播放

    /// 采集类书源（bookSourceUrl 是「资源采集19」这类名称）同样给 ▶：
    /// 它们的 bookUrl 是 `/api.php/provide/vod/?ac=detail&ids=…`，返回的 JSON 里
    /// `vod_play_url` 已经写好 m3u8 列表，解析后能直接播，不必再进网页。
    private func playbackTarget(for book: ExploredBook) -> URL? {
        // v45：只要结果被判为媒体就给 ▶，不再要求来源书源 isVideoLike。
        // 站点名不含影视词的源此前连「点开进网页播放」这条路都没有。
        guard isMediaResult(book), !book.bookUrl.isEmpty else { return nil }
        // v48：搜索页、列表接口、空参数解析接口不是播放目标，不给 ▶。
        let low = book.bookUrl.lowercased()
        let pageOnly = ["vodsearch", "/search", "?wd=", "&wd=", "keyword=", "?url=&"]
        if pageOnly.contains(where: { low.contains($0) }) { return nil }
        // v52：站内结果只有「已拆出剧集直链」或「URL 本身就是媒体文件」才给 ▶。
        // 其余是详情页 / 导航链接，给 ▶ 只会再打开一次网页，属假播放按钮。
        if book.intro.hasPrefix("站内搜索") {
            guard let u = URLSanitizer.sanitize(book.bookUrl) else { return nil }
            let hasEpisodes = sitePlaylists[book.bookUrl]?.isEmpty == false
            let isMedia = VideoPlayAsset.parse(book.bookUrl).isExplicitMediaURL
            return (hasEpisodes || isMedia) ? u : nil
        }
        let matchedSource: BookSource? = videoSource(for: book) ?? sourceStore.sources.first(where: {
            BookSource.normalizedURL($0.bookSourceUrl) == BookSource.normalizedURL(book.sourceId)
        })
        guard let source = matchedSource else { return nil }
        if let absolute = URLSanitizer.sanitize(book.bookUrl) { return absolute }
        for base in source.siteURLs {
            if let u = URL(string: book.bookUrl, relativeTo: base)?.absoluteURL { return u }
        }
        guard let base = source.bookSourceURL else { return nil }
        return URL(string: book.bookUrl, relativeTo: base)?.absoluteURL
    }

    /// 点 ▶ 三级兜底：HTTP/JSON 直链 → 隐藏 WebView 嗅探 → 详情页网页。
    /// v48：不再把「站内搜索页」当成兜底目标，用户点结果不该再落回搜索页。
    @MainActor
    private func resolvePlayback(target: URL, name: String, key: String) async {
        guard resolvingTarget == nil else { return }
        resolvingTarget = target
        defer { resolvingTarget = nil }
        // v52：防盗链常同时校验 Referer / Origin / UA，只有 Referer 会被 CDN 拒。
        var headers: [String: String] = [
            "Referer": target.absoluteString,
            "User-Agent": NetworkService.iPhoneUA
        ]
        if let scheme = target.scheme, let host = target.host {
            headers["Origin"] = scheme + "://" + host
        }

        // ⓪ v49：站内搜索已把 vod_play_url 拆成剧集直链，点 ▶ 直接进播放器，
        // 不再二次抓网页 / 跑 WebView 嗅探。key 用结果行原始 bookUrl，
        // 避免 URL 规范化后与字典键对不上。
        if let stored = sitePlaylists[key] ?? sitePlaylists[target.absoluteString],
           !stored.isEmpty {
            let eps: [VodEpisode] = stored.compactMap { item in
                guard let u = URLSanitizer.sanitize(item.url) else { return nil }
                return VodEpisode(name: item.name, url: u)
            }
            if !eps.isEmpty {
                // 防盗链用直链所在站点根，别把 m3u8 自身当 Referer
                var playHeaders = headers
                if let scheme = target.scheme, let host = target.host {
                    playHeaders["Referer"] = scheme + "://" + host + "/"
                }
                if eps.count == 1 {
                    playback = .direct(BrowserMedia(url: eps[0].url, headers: playHeaders))
                } else {
                    playback = .episodes(VodEpisodeList(title: name, episodes: eps,
                                                        headers: playHeaders,
                                                        referer: target.absoluteString))
                }
                return
            }
        }

        // ① 采集接口 JSON / 页面明文直链
        if let text = try? await NetworkService.shared.fetchText(
            from: target, headers: headers, timeout: 12
        ) {
            let list = VodPlaylistParser.episodes(from: text, base: target)
            if !list.isEmpty {
                playback = .episodes(VodEpisodeList(title: name,
                                                    episodes: list,
                                                    headers: headers,
                                                    referer: target.absoluteString))
                return
            }
        }

        // ② JS 渲染详情页：从真实发起的媒体请求里拿直链
        let probed = await PlaybackProbe.mediaURLs(from: target,
                                                   referer: target.absoluteString)
        // v52：探针把 master.m3u8 与 /720p/index.m3u8 清晰度变体当成「2 集」
        //（截图「共 2 集」但剧名是「更新至第 10 集」），有 master 时只留它。
        let cleaned = collapseVariants(probed)
        if !cleaned.isEmpty {
            var episodes: [VodEpisode] = []
            for (idx, u) in cleaned.enumerated() {
                let label = cleaned.count == 1 ? "播放" : "第\(idx + 1)集"
                episodes.append(VodEpisode(name: label, url: u))
            }
            playback = .episodes(VodEpisodeList(title: name,
                                                episodes: episodes,
                                                headers: headers,
                                                referer: target.absoluteString))
            return
        }

        // ③ 仍拿不到直链：落到详情页本身（不是搜索页），网页里点播放即可。
        // v54：采集接口 URL 不是详情页；① 已经 fetchText 过并尝试解析，
        // 到这里说明解析失败，降级成网页只会把一屏原始 JSON 甩给用户
        //（第 11 轮真机图 5）。改给空选集面板，有明确「未解析到」提示。
        let api = target.absoluteString.lowercased()
        if api.contains("api.php") || api.contains("/provide/vod")
            || api.contains("ac=detail") || api.contains("ac=list") {
            playback = .episodes(VodEpisodeList(title: name, episodes: [],
                                                headers: headers,
                                                referer: target.absoluteString))
            return
        }
        playback = .browser(SearchPlayback(url: target, title: name))
    }

    /// v52：苹果 CMS 的 master.m3u8 与 /720p/index.m3u8 是同一部剧的主列表与
    /// 清晰度变体，不是两集。有 master 时只保留它，避免选集面板显示假集数。
    private func collapseVariants(_ urls: [URL]) -> [URL] {
        guard urls.count > 1 else { return urls }
        let lower = urls.map { $0.absoluteString.lowercased() }
        let hasVariant = lower.contains {
            $0.contains("/720p/") || $0.contains("/1080p/") || $0.contains("/480p/")
        }
        guard hasVariant else { return urls }
        if let master = urls.first(where: { $0.lastPathComponent.lowercased().contains("master") }) {
            return [master]
        }
        return urls
    }

    private func videoSource(for book: ExploredBook) -> BookSource? {
        guard !book.sourceId.isEmpty,
              let source = sourceStore.sources.first(where: {
                  BookSource.normalizedURL($0.bookSourceUrl) == BookSource.normalizedURL(book.sourceId)
              }), source.isVideoLike else { return nil }
        return source
    }

    // MARK: - 工具

    private func resolveURL(_ relative: String, base: URL?) -> URL? {
        guard !relative.isEmpty else { return nil }
        if let url = URLSanitizer.sanitize(relative) { return url }
        guard let base else { return nil }
        return URL(string: relative, relativeTo: base)?.absoluteURL
    }
}


// MARK: - 同书多源合并：视图模型与详情容器

/// 合并后的一本书（同书名 + 作者的全部来源；books[0] 为主来源）
struct SearchMergedGroup: Identifiable {
    let id: String
    let books: [ExploredBook]
    let sourceCount: Int
    var primary: ExploredBook { books[0] }
}

/// 打开详情时选中的来源
struct SearchDetailSelection {
    let books: [ExploredBook]
    let index: Int
}

/// 搜索结果详情容器：顶部「来源」切换条 + 选中来源的 BookDetailView（不改 BookDetailView 本身）。
struct SearchBookDetailHost: View {
    let books: [ExploredBook]
    let cleanTitle: (String) -> String
    @State private var index: Int

    init(books: [ExploredBook], initialIndex: Int, cleanTitle: @escaping (String) -> String) {
        self.books = books
        self.cleanTitle = cleanTitle
        _index = State(initialValue: books.indices.contains(initialIndex) ? initialIndex : 0)
    }

    private var current: ExploredBook { books[index] }

    private var candidate: Book {
        var c = Book.candidate(from: current)
        let t = cleanTitle(current.name)
        if !t.isEmpty { c.title = t }
        return c
    }

    var body: some View {
        BookDetailView(book: candidate, intro: current.intro)
            .id(current.id)
            .safeAreaInset(edge: .top, spacing: 0) {
                if books.count > 1 {
                    sourceBar
                }
            }
    }

    private var sourceBar: some View {
        Menu {
            ForEach(Array(books.enumerated()), id: \.element.id) { i, b in
                Button {
                    index = i
                } label: {
                    let name = b.sourceName.isEmpty ? b.sourceId : b.sourceName
                    let latest = b.lastChapter.isEmpty ? "" : " · " + b.lastChapter
                    if i == index {
                        Label(name + latest, systemImage: "checkmark")
                    } else {
                        Text(name + latest)
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.branch")
                Text("来源：" + (current.sourceName.isEmpty ? current.sourceId : current.sourceName))
                    .lineLimit(1)
                Text("共 \(books.count) 个")
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.down")
                    .font(.caption2)
            }
            .font(.footnote)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
        }
        .padding(.vertical, 6)
    }
}

/// 搜索范围：选择单个书源（可搜索书源较多，用可检索列表而非菜单）
struct SearchScopeSourcePicker: View {
    let sources: [BookSource]
    let onPick: (BookSource) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var filtered: [BookSource] {
        sources.filter {
            SourceGroupLogic.matches(query: query, fields: [
                $0.bookSourceName, $0.bookSourceUrl, $0.bookSourceGroup ?? ""
            ])
        }
    }

    var body: some View {
        NavigationStack {
            List(filtered) { s in
                Button {
                    onPick(s)
                    dismiss()
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.bookSourceName.isEmpty ? s.bookSourceUrl : s.bookSourceName)
                            .foregroundStyle(.primary)
                        Text(s.bookSourceGroup ?? "未分组")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .searchable(text: $query, prompt: "书源名 / 网址 / 分组")
            .navigationTitle("选择书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }
}
