import Foundation

// 分类模型 / 解析 / 布局 / 缓存等纯逻辑见 ExploreKindCore.swift（CI 逻辑测试覆盖）。

// MARK: - 分类缓存（内存 + 磁盘）

/// 每个书源解析出的分类缓存：内存一份；JS 生成的分类文本另落盘（ExploreDiskCache，1 天新鲜、7 天内先显示再刷新）。
/// 键含书源地址 + exploreUrl + jsLib + header + 更新时间：书源一改即失效。
final class ExploreKindCache: @unchecked Sendable {
    static let shared = ExploreKindCache()

    private struct Item { var kinds: [ExploreKind]; var savedAt: Date }
    private var storage: [String: Item] = [:]
    private let lock = NSLock()

    static func key(for source: BookSource) -> String {
        ExploreCacheKey.kinds(sourceUrl: source.bookSourceUrl, exploreUrl: source.exploreUrl,
                              jsLib: source.jsLib, header: source.header, lastUpdateTime: source.lastUpdateTime)
    }

    func get(_ source: BookSource) -> (kinds: [ExploreKind], savedAt: Date)? {
        lock.lock(); defer { lock.unlock() }
        return storage[Self.key(for: source)].map { ($0.kinds, $0.savedAt) }
    }

    func set(_ kinds: [ExploreKind], for source: BookSource, savedAt: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        storage[Self.key(for: source)] = Item(kinds: kinds, savedAt: savedAt)
    }

    func remove(_ source: BookSource) {
        lock.lock(); defer { lock.unlock() }
        storage.removeValue(forKey: Self.key(for: source))
    }
}

/// 缓存命中：分类 + 是否需要后台刷新
struct ExploreKindsCacheHit {
    var kinds: [ExploreKind]
    var isStale: Bool
}

/// 发现控件动作结果
struct ExploreActionOutcome {
    var infoMap: [String: String]
    var refreshKinds: Bool
    var toasts: [String]
    var error: String?
}

// MARK: - 发现服务

/// 发现页的数据层：解析分类（含 JS）、按分类地址分页抓取书籍列表。
/// 所有 RuleEngine 求值都在全局并发队列上同步执行（JS 桥的同步网络会阻塞线程，
/// 不能占用 Swift 协作线程池，也不能在主线程上跑）。
enum ExploreService {

    // MARK: 分类

    /// 已有的分类缓存（内存 → 磁盘），不发请求；供界面「先显示缓存再刷新」
    static func cachedKinds(for source: BookSource, now: Date = Date()) -> ExploreKindsCacheHit? {
        let raw = (source.exploreUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        if let mem = ExploreKindCache.shared.get(source) {
            let f = ExploreCacheKey.freshness(savedAt: mem.savedAt, now: now,
                                              ttl: ExploreDiskCache.kindsTTL, maxAge: ExploreDiskCache.kindsMaxAge)
            if f != .expired { return ExploreKindsCacheHit(kinds: mem.kinds, isStale: f == .stale) }
        }
        // 非脚本：解析是纯文本处理，直接算（不必落盘）
        guard jsBody(of: raw) != nil else {
            let kinds = ExploreKindParser.parse(raw)
            ExploreKindCache.shared.set(kinds, for: source, savedAt: now)
            return ExploreKindsCacheHit(kinds: kinds, isStale: false)
        }
        let key = ExploreKindCache.key(for: source)
        guard let entry = ExploreDiskCache.shared.read(key) else { return nil }
        let f = ExploreCacheKey.freshness(savedAt: entry.savedAt, now: now,
                                          ttl: ExploreDiskCache.kindsTTL, maxAge: ExploreDiskCache.kindsMaxAge)
        guard f != .expired else { return nil }
        let kinds = ExploreKindParser.parse(entry.payload)
        ExploreKindCache.shared.set(kinds, for: source, savedAt: entry.savedAt)
        return ExploreKindsCacheHit(kinds: kinds, isStale: f == .stale)
    }

    /// 取书源的发现分类：缓存新鲜（1 天内）直接用；forceRefresh 或过期时重新解析（JS 型落盘）
    static func kinds(for source: BookSource, forceRefresh: Bool = false) async throws -> [ExploreKind] {
        if !forceRefresh, let hit = cachedKinds(for: source), !hit.isStale {
            return hit.kinds
        }
        let raw = (source.exploreUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return [] }

        let ruleText: String
        if let script = jsBody(of: raw) {
            let sourceId = source.bookSourceUrl
            let original = ExploreInfoMapStore.shared.get(sourceId)
            ruleText = try await ExploreService.onBackground { () throws -> String in
                let engine = RuleEngine()
                engine.setSource(source)
                engine.setBaseUrl(source.bookSourceUrl)
                engine.setExploreInfoMap(original)
                let text = try ExploreService.evaluateExploreJS(script, engine: engine)
                ExploreService.persistInfoMap(engine, sourceId: sourceId, original: original, byDefault: false)
                return text
            }
            if !ruleText.isEmpty {
                ExploreDiskCache.shared.write(ExploreKindCache.key(for: source), payload: ruleText)
            }
        } else {
            ruleText = raw
        }
        let kinds = ExploreKindParser.parse(ruleText)
        ExploreKindCache.shared.set(kinds, for: source)
        // toggle / select 缺值时写入默认值（legado 同）
        let stored = ExploreInfoMapStore.shared.get(source.bookSourceUrl)
        let primed = ExploreControlLogic.primedInfoMap(stored, kinds: kinds)
        if primed != stored { ExploreInfoMapStore.shared.set(primed, for: source.bookSourceUrl) }
        return kinds
    }

    /// 清掉某书源的分类缓存（java.refreshExplore / 手动刷新）
    static func invalidateKinds(for source: BookSource) {
        ExploreKindCache.shared.remove(source)
        ExploreDiskCache.shared.remove(ExploreKindCache.key(for: source))
    }

    // MARK: 控件（infoMap）

    /// 求值结束后按 legado InfoMap 语义持久化（saveNow 快照 / save(秒, need) / byDefault）
    static func persistInfoMap(_ engine: RuleEngine, sourceId: String, original: [String: String], byDefault: Bool) {
        guard let state = engine.exploreInfoMapState(),
              let map = state.mapToPersist(original: original, byDefault: byDefault) else { return }
        ExploreInfoMapStore.shared.set(map, for: sourceId, seconds: state.saveSeconds)
    }

    /// 脚本正文（`@js:` / `<js>` 前缀可有可无，legado 的 action / viewName 直接写 JS）
    private static func scriptBody(_ raw: String) -> String {
        jsBody(of: raw) ?? raw
    }

    /// 执行控件动作（button 点击、text 输入防抖、toggle / select 改值后）：
    /// result = infoMap[title]，绑定 infoMap / java / source；java.refreshExplore() → 重新解析分类；java.toast 收集提示。
    static func runAction(kind: ExploreKind, source: BookSource, infoMap: [String: String]) async -> ExploreActionOutcome {
        guard let action = kind.action, !action.isEmpty else {
            return ExploreActionOutcome(infoMap: infoMap, refreshKinds: false, toasts: [], error: nil)
        }
        let sourceId = source.bookSourceUrl
        let script = scriptBody(action)
        let current = infoMap[kind.title] ?? ""
        do {
            return try await onBackground { () throws -> ExploreActionOutcome in
                let engine = RuleEngine()
                engine.setSource(source)
                engine.setBaseUrl(source.bookSourceUrl)
                var toasts: [String] = []
                let lock = NSLock()
                engine.setToastHandler { msg in lock.lock(); toasts.append(msg); lock.unlock() }
                engine.setExploreInfoMap(infoMap)
                var thrown: String?
                do {
                    _ = try engine.evalUrlJS(RuleEngine.rewriteJavaIdioms(script), result: current, key: nil, page: 1)
                } catch {
                    thrown = error.localizedDescription
                }
                let state = engine.exploreInfoMapState()
                let finalMap = state?.map ?? infoMap
                if let state, let map = state.mapToPersist(original: infoMap, byDefault: true) {
                    ExploreInfoMapStore.shared.set(map, for: sourceId, seconds: state.saveSeconds)
                }
                let refresh = engine.takeExploreRefreshRequest()
                engine.setToastHandler(nil)
                lock.lock(); let collected = toasts; lock.unlock()
                return ExploreActionOutcome(infoMap: finalMap, refreshKinds: refresh && thrown == nil,
                                            toasts: collected, error: thrown)
            }
        } catch {
            return ExploreActionOutcome(infoMap: infoMap, refreshKinds: false, toasts: [], error: error.localizedDescription)
        }
    }

    /// 控件显示名：`'别名'` 字面量直接用；否则 JS 求值（绑定 infoMap，result = infoMap[title]）。失败返回 nil
    static func viewName(kind: ExploreKind, source: BookSource, infoMap: [String: String]) async -> String? {
        guard let raw = kind.viewName?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if let literal = ExploreControlLogic.literalViewName(raw) { return literal }
        let script = scriptBody(raw)
        let current = infoMap[kind.title] ?? ""
        return try? await onBackground { () throws -> String in
            let engine = RuleEngine()
            engine.setSource(source)
            engine.setBaseUrl(source.bookSourceUrl)
            engine.setExploreInfoMap(infoMap)
            return try engine.evalUrlJS(RuleEngine.rewriteJavaIdioms(script), result: current, key: nil, page: 1)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    // MARK: 书籍列表首页缓存

    static func booksCacheKey(source: BookSource, kindUrl: String) -> String {
        ExploreCacheKey.books(sourceUrl: source.bookSourceUrl, kindUrl: kindUrl,
                              infoMap: ExploreInfoMapStore.shared.get(source.bookSourceUrl),
                              lastUpdateTime: source.lastUpdateTime)
    }

    /// 1 天内的首页结果（先显示，随后总会刷新）
    static func cachedFirstPage(source: BookSource, kindUrl: String, now: Date = Date()) -> [ExploredBook]? {
        guard let entry = ExploreDiskCache.shared.read(booksCacheKey(source: source, kindUrl: kindUrl)),
              now.timeIntervalSince(entry.savedAt) <= ExploreDiskCache.booksMaxAge,
              let data = entry.payload.data(using: .utf8),
              let books = try? JSONDecoder().decode([ExploredBook].self, from: data),
              !books.isEmpty else { return nil }
        return books
    }

    static func saveFirstPage(_ books: [ExploredBook], source: BookSource, kindUrl: String) {
        guard !books.isEmpty, let data = try? JSONEncoder().encode(books),
              let text = String(data: data, encoding: .utf8) else { return }
        ExploreDiskCache.shared.write(booksCacheKey(source: source, kindUrl: kindUrl), payload: text)
    }

    /// exploreUrl 为脚本时取出脚本正文（legado：`@js:` 取其后全部；`<js>` 取到最后一个 `<`）
    static func jsBody(of raw: String) -> String? {
        let lower = raw.lowercased()
        if lower.hasPrefix("@js:") {
            return String(raw.dropFirst(4))
        }
        if lower.hasPrefix("<js>") {
            let body = raw.dropFirst(4)
            if let close = body.range(of: "</js>", options: [.caseInsensitive, .backwards]) {
                return String(body[..<close.lowerBound])
            }
            if let lastLT = body.lastIndex(of: "<") {
                return String(body[..<lastLT])
            }
            return String(body)
        }
        return nil
    }

    /// 求值发现分类脚本，返回分类文本。
    /// 用 `eval` 包一层：既保留脚本「完成值」语义（legado evalJS），又能在脚本直接返回
    /// 数组 / 对象时 JSON.stringify（否则 JSValue.toString 只得到 `[object Object]`）。
    /// 顶层写了 `return` 的脚本 eval 会抛 SyntaxError，退回 Function 包装执行。
    static func evaluateExploreJS(_ script: String, engine: RuleEngine) throws -> String {
        let code = RuleEngine.rewriteJavaIdioms(script)
        guard let literalData = try? JSONEncoder().encode(code),
              let literal = String(data: literalData, encoding: .utf8) else {
            return try engine.evalUrlJS(code, result: "", key: nil, page: 1)
        }
        let wrapper = """
        (function(){
          var __exploreCode = \(literal);
          var __exploreValue;
          try {
            __exploreValue = eval(__exploreCode);
          } catch (__exploreErr) {
            if (__exploreErr instanceof SyntaxError) {
              __exploreValue = (new Function(__exploreCode))();
            } else {
              throw __exploreErr;
            }
          }
          if (__exploreValue !== null && typeof __exploreValue === 'object') {
            try { var __s = JSON.stringify(__exploreValue); if (typeof __s === 'string') { return __s; } } catch (__e2) {}
          }
          return (__exploreValue === undefined || __exploreValue === null) ? '' : String(__exploreValue);
        })()
        """
        return try engine.evalUrlJS(wrapper, result: "", key: nil, page: 1)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: 书籍列表

    /// 发现用的书籍列表规则：legado BookList——ruleExplore.bookList 为空时整体退回 ruleSearch
    static func listRules(for source: BookSource) -> SourceRuleSet? {
        if let explore = source.ruleExplore,
           !(explore.bookList ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return explore
        }
        if let search = source.ruleSearch,
           !(search.bookList ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return search
        }
        return nil
    }

    /// 分类地址是否可能分页（含 page 变量 / `<a,b>` 分页标记 / JS）。不分页的地址只请求第一页。
    static func supportsPaging(_ url: String) -> Bool {
        let lower = url.lowercased()
        if lower.contains("page") || lower.contains("<js>") || lower.contains("@js:") { return true }
        return url.range(of: #"<[^<>]*,[^<>]*>"#, options: .regularExpression) != nil
    }

    /// 抓取某分类第 page 页的书籍
    static func books(source: BookSource, kindUrl: String, page: Int) async throws -> [ExploredBook] {
        guard let rules = listRules(for: source) else {
            throw RuleError.ruleFailed("书源没有发现规则（ruleExplore / ruleSearch 的 bookList 均为空）")
        }
        let engine = RuleEngine()
        engine.setSource(source)
        engine.setBaseUrl(source.bookSourceUrl)
        engine.setChapter(title: nil, nextUrl: nil)
        // 发现控件值：分类地址 / header / 列表规则里的 {{infoMap['键']}}、infoMap.get(…) 都能读到
        let sourceId = source.bookSourceUrl
        let infoMap = ExploreInfoMapStore.shared.get(sourceId)
        engine.setExploreInfoMap(infoMap)

        let request: AnalyzedUrl = try await ExploreService.onBackground { () throws -> AnalyzedUrl in
            let headers = AnalyzeUrl.sourceHeaders(for: source, engine: engine)
            let analyzed = try AnalyzeUrl.analyze(kindUrl, key: nil, page: page,
                                                  baseUrl: source.bookSourceUrl,
                                                  headers: headers, engine: engine)
            ExploreService.persistInfoMap(engine, sourceId: sourceId, original: infoMap, byDefault: false)
            return analyzed
        }
        var finalRequest = request
        if !finalRequest.headers.keys.contains(where: { $0.caseInsensitiveCompare("Referer") == .orderedSame }),
           let base = URLSanitizer.sanitize(source.bookSourceUrl) {
            finalRequest.headers["Referer"] = base.absoluteString
        }
        let (html, pageURL) = try await ExploreService.fetch(finalRequest)
        if Task.isCancelled { return [] }

        let firstError: Error
        var originalWasEmpty = false
        do {
            let books = try await ExploreService.onBackground { () throws -> [ExploredBook] in
                engine.setBaseUrl(pageURL.absoluteString)
                return try ExploreService.extract(html: html, rules: rules, source: source, base: pageURL, engine: engine)
            }
            if !books.isEmpty || page > 1 || finalRequest.useWebView { return books }
            firstError = RuleError.emptyResult
            originalWasEmpty = true
        } catch {
            // 只有「选择器没命中 / 没条目」才值得渲染重试；JS 语法错误等换 WebView 也不会好
            guard page == 1, !finalRequest.useWebView, Self.isNoMatch(error) else { throw error }
            firstError = error
        }

        // 渲染兜底：不少影视站列表由 JS 渲染，或首访先下发 JS 验证页（种 Cookie 后刷新），
        // 直连拿到的 HTML 里没有列表 → CSS 选择器零命中。用隐藏 WKWebView 真实加载一次
        //（共享 App Cookie、执行页面 JS），拿渲染后的 DOM 再按同一规则解析。
        if Task.isCancelled { return [] }
        let rendered = await WebViewHtmlFetcher.html(
            url: finalRequest.url, method: finalRequest.method, body: finalRequest.body,
            headers: finalRequest.headers, webJs: nil, timeout: 15
        )
        if Task.isCancelled { return [] }
        guard !rendered.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            if originalWasEmpty { return [] }
            throw firstError
        }
        let retried = try? await ExploreService.onBackground { () throws -> [ExploredBook] in
            engine.setBaseUrl(finalRequest.url.absoluteString)
            return try ExploreService.extract(html: rendered, rules: rules, source: source,
                                              base: finalRequest.url, engine: engine)
        }
        if let retried, !retried.isEmpty { return retried }
        if originalWasEmpty && !ChallengeDetector.looksLikeChallenge(html) { return [] }
        if ChallengeDetector.looksLikeChallenge(html) || ChallengeDetector.looksLikeChallenge(rendered) {
            throw RuleError.ruleFailed("站点返回了验证 / 反爬页面（需在浏览器里先打开一次站点通过验证）。\n原错误：\(firstError.localizedDescription)")
        }
        throw firstError
    }

    /// 是否属于「规则没命中」类错误（可用 WebView 渲染重试）
    private static func isNoMatch(_ error: Error) -> Bool {
        guard let rule = error as? RuleError else { return false }
        switch rule {
        case .emptyResult: return true
        case .ruleFailed(let reason):
            return reason.contains("未匹配") || reason.contains("没有") || reason.contains("未返回")
        default: return false
        }
    }

    /// per-element 抽取（与搜索同一套 BookListAnalyzer）
    private static func extract(html: String, rules: SourceRuleSet, source: BookSource,
                                base: URL, engine: RuleEngine) throws -> [ExploredBook] {
        let listRule = rules.bookList ?? ""
        var ruleError: String?
        let items = BookListAnalyzer.items(rule: listRule, html: html, engine: engine, ruleError: &ruleError)
        if items.isEmpty {
            if let ruleError { throw RuleError.ruleFailed(ruleError) }
            return []
        }
        let sourceName = source.bookSourceName.isEmpty ? source.bookSourceUrl : source.bookSourceName
        var result: [ExploredBook] = []
        for item in items {
            let name = BookListAnalyzer.field(rules.name, item: item, engine: engine)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let bookUrlRaw = BookListAnalyzer.field(rules.bookUrl, item: item, engine: engine)
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first(where: { !$0.isEmpty }) ?? ""
            guard !(name.isEmpty && bookUrlRaw.isEmpty) else { continue }
            let bookUrl = resolveBookUrl(bookUrlRaw, page: base, source: source)
            // 发现阶段 @put 的变量按 bookUrl 持久化，详情 / 目录阶段可 @get（与搜索一致）
            let snapshot = engine.variableSnapshot
            if !snapshot.isEmpty, let varKey = BookVariableStore.key(for: bookUrl) {
                BookVariableStore.shared.merge(snapshot, book: varKey)
            }
            let coverRaw = BookListAnalyzer.field(rules.coverUrl, item: item, engine: engine)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let cover: String
            if coverRaw.isEmpty {
                cover = ""
            } else {
                let (coverPart, _) = AnalyzeUrl.splitOptions(coverRaw)
                cover = AnalyzeUrl.absoluteURL(base: base.absoluteString, relative: coverPart)
            }
            result.append(ExploredBook(
                name: name,
                author: BookListAnalyzer.field(rules.author, item: item, engine: engine)
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                intro: BookListAnalyzer.field(rules.intro, item: item, engine: engine)
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                bookUrl: bookUrl,
                coverUrl: cover,
                lastChapter: BookListAnalyzer.field(rules.lastChapter, item: item, engine: engine)
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                sourceId: source.bookSourceUrl,
                sourceName: sourceName
            ))
        }
        return result
    }

    /// 详情地址：优先相对列表页解析，书源根兜底；带 `,{选项}` 的只绝对化地址部分
    private static func resolveBookUrl(_ raw: String, page: URL, source: BookSource) -> String {
        guard !raw.isEmpty else { return page.absoluteString }
        let (urlPart, option) = AnalyzeUrl.splitOptions(raw)
        if let option, !option.isEmpty {
            return AnalyzeUrl.absoluteURL(base: page.absoluteString, relative: urlPart) + "," + option
        }
        if let url = URLSanitizer.sanitize(raw) { return url.absoluteString }
        if let url = URL(string: raw, relativeTo: page)?.absoluteURL { return url.absoluteString }
        if let base = source.bookSourceURL, let url = URL(string: raw, relativeTo: base)?.absoluteURL {
            return url.absoluteString
        }
        return raw
    }

    // MARK: 网络

    /// 按 AnalyzedUrl 发请求：webView 先走隐藏浏览器；POST / GET；charset（gbk 家族走 GB18030）；retry。
    /// 返回 (文本, 最终地址)。
    static func fetch(_ request: AnalyzedUrl, timeout: TimeInterval = 20) async throws -> (String, URL) {
        let gb18030 = NetworkService.encoding(named: "gb18030") ?? .utf8
        let declared = request.charset?.lowercased()

        func decode(_ data: Data, _ response: HTTPURLResponse) throws -> String {
            if let declared, declared != "escape" {
                if declared.contains("gb"), let s = String(data: data, encoding: gb18030), !s.isEmpty {
                    return s
                }
                if let s = try? NetworkService.decodeText(data, charset: declared), !s.isEmpty { return s }
            }
            return try NetworkService.decodeText(data, charset: response.textEncodingName)
        }

        func once() async throws -> (String, URL) {
            if request.useWebView {
                let rendered = await WebViewHtmlFetcher.html(
                    url: request.url, method: request.method, body: request.body,
                    headers: request.headers, webJs: request.webJs, timeout: min(timeout, 20)
                )
                if !rendered.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return (rendered, request.url)
                }
            }
            let fetched: (Data, HTTPURLResponse)
            if request.method == "POST" {
                fetched = try await NetworkService.shared.fetchDataWithBody(
                    from: request.url, method: "POST", body: request.body ?? Data(),
                    headers: request.headers, timeout: timeout
                )
            } else {
                fetched = try await NetworkService.shared.fetchDataWithResponse(
                    from: request.url, headers: request.headers, timeout: timeout
                )
            }
            let (data, response) = fetched
            return (try decode(data, response), response.url ?? request.url)
        }

        var attempt = 0
        while true {
            do {
                return try await once()
            } catch {
                if attempt >= request.retry || Task.isCancelled { throw error }
                attempt += 1
            }
        }
    }

    // MARK: 线程

    /// 在全局并发队列上同步执行（RuleEngine / JS 桥可能同步阻塞等网络）
    static func onBackground<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do { cont.resume(returning: try body()) } catch { cont.resume(throwing: error) }
            }
        }
    }
}
