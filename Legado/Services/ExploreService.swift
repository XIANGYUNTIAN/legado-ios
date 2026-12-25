import Foundation

// MARK: - 发现分类（legado ExploreKind）

/// 书源发现分类：对应 legado `ExploreKind(title, url, style)`。
///
/// exploreUrl 的三种写法（legado BookSource.exploreKinds）都解析成这个结构：
/// - 多行 / `&&` 分隔的 `分类名::地址`；
/// - JSON 数组 `[{"title":"…","url":"…","style":{…}}]`；
/// - `@js:` / `<js>…</js>` 脚本，返回值为上面两种之一。
/// url 为空（或 type 为 title）的条目是分组标题，不可点击。
struct ExploreKind: Identifiable, Hashable {
    /// 在分类列表中的序号（同名分类可能重复出现，序号保证 id 唯一）
    let index: Int
    let title: String
    /// 分类地址规则（交给 AnalyzeUrl：{{page}} / <a,b> / ,{选项} / JS 均支持）
    let url: String?
    /// legado style.layout_flexBasisPercent（0~1），用于判断是否独占一行
    let flexBasisPercent: Double?

    var id: Int { index }

    /// 可点击进入书籍列表
    var isNavigable: Bool {
        guard let url else { return false }
        return !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 是否独占一行（legado 用 flexBasisPercent=1 表示整行）
    var isFullWidth: Bool { (flexBasisPercent ?? 0) >= 0.95 }
}

/// 分组后的分类：标题（可为空）+ 可点击的分类
struct ExploreKindSection: Identifiable {
    let id: Int
    let title: String?
    let kinds: [ExploreKind]
}

// MARK: - 分类解析

enum ExploreKindParser {

    /// 解析非 JS 的分类文本（JSON 数组或 `分类::地址` 列表）
    static func parse(_ text: String) -> [ExploreKind] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if trimmed.hasPrefix("["), let kinds = parseJSONArray(trimmed) {
            return kinds
        }
        return parseLines(trimmed)
    }

    /// legado：`ruleStr.split("(&&|\n)+")`，每段按第一个 `::` 拆成「名称 / 地址」。
    /// 只取第一个 `::`，地址中再出现的 `::`（如 JS 里的写法）原样保留。
    static func parseLines(_ text: String) -> [ExploreKind] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "&&", with: "\n")
        var result: [ExploreKind] = []
        for rawLine in normalized.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let title: String
            let url: String?
            if let range = line.range(of: "::") {
                title = String(line[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                let rest = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                url = rest.isEmpty ? nil : rest
            } else {
                title = line
                url = nil
            }
            guard !title.isEmpty || url != nil else { continue }
            result.append(ExploreKind(index: result.count, title: title, url: url, flexBasisPercent: nil))
        }
        return result
    }

    /// JSON 数组（宽松：允许 JSON5 写法、数字 / 布尔值强转字符串）。返回 nil 表示不是合法 JSON 数组
    static func parseJSONArray(_ text: String) -> [ExploreKind]? {
        let data = Data(text.utf8)
        var object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        if object == nil {
            object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed, .json5Allowed])
        }
        guard let array = object as? [Any] else { return nil }
        var result: [ExploreKind] = []
        for element in array {
            guard let dict = element as? [String: Any] else { continue }
            let title = stringValue(dict["title"]) ?? ""
            var url = stringValue(dict["url"])?.trimmingCharacters(in: .whitespacesAndNewlines)
            if url?.isEmpty == true { url = nil }
            // legado 新版 type：url（默认）/ title；text / select / button / toggle 为交互控件，暂不支持
            let type = (stringValue(dict["type"]) ?? "url").lowercased()
            if type == "title" {
                url = nil
            } else if type != "url" && !type.isEmpty {
                continue
            }
            guard !title.isEmpty || url != nil else { continue }
            var basis: Double?
            if let style = dict["style"] as? [String: Any] {
                basis = doubleValue(style["layout_flexBasisPercent"])
            }
            result.append(ExploreKind(index: result.count, title: title, url: url, flexBasisPercent: basis))
        }
        return result
    }

    /// 按分组标题切分为若干段：每个标题开启新段，标题前的分类归入无标题段
    static func sections(_ kinds: [ExploreKind]) -> [ExploreKindSection] {
        var sections: [ExploreKindSection] = []
        var currentTitle: String?
        var current: [ExploreKind] = []
        var hasHeader = false
        func flush() {
            if !current.isEmpty || (hasHeader && !(currentTitle ?? "").isEmpty) {
                sections.append(ExploreKindSection(id: sections.count, title: currentTitle, kinds: current))
            }
        }
        for kind in kinds {
            if kind.isNavigable {
                current.append(kind)
            } else {
                flush()
                currentTitle = kind.title
                hasHeader = true
                current = []
            }
        }
        flush()
        return sections
    }

    private static func stringValue(_ value: Any?) -> String? {
        switch value {
        case let s as String: return s
        case let n as NSNumber:
            // NSNumber 可能是布尔
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "true" : "false" }
            let d = n.doubleValue
            if d.isFinite, d == d.rounded(), abs(d) < 1e15 { return String(Int64(d)) }
            return n.stringValue
        default: return nil
        }
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        switch value {
        case let n as NSNumber: return n.doubleValue
        case let s as String: return Double(s.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }
}

// MARK: - 分类缓存（内存）

/// 每个书源解析出的分类列表缓存在内存中（键：书源地址 + exploreUrl 原文，书源改了规则自动失效）。
/// JS 型 exploreUrl 往往要发网络请求，缓存避免每次展开都重跑。
final class ExploreKindCache: @unchecked Sendable {
    static let shared = ExploreKindCache()

    private var storage: [String: [ExploreKind]] = [:]
    private let lock = NSLock()

    static func key(for source: BookSource) -> String {
        source.bookSourceUrl + "\u{0}" + (source.exploreUrl ?? "")
    }

    func get(_ source: BookSource) -> [ExploreKind]? {
        lock.lock(); defer { lock.unlock() }
        return storage[Self.key(for: source)]
    }

    func set(_ kinds: [ExploreKind], for source: BookSource) {
        lock.lock(); defer { lock.unlock() }
        storage[Self.key(for: source)] = kinds
    }

    func remove(_ source: BookSource) {
        lock.lock(); defer { lock.unlock() }
        storage.removeValue(forKey: Self.key(for: source))
    }
}

// MARK: - 发现服务

/// 发现页的数据层：解析分类（含 JS）、按分类地址分页抓取书籍列表。
/// 所有 RuleEngine 求值都在全局并发队列上同步执行（JS 桥的同步网络会阻塞线程，
/// 不能占用 Swift 协作线程池，也不能在主线程上跑）。
enum ExploreService {

    // MARK: 分类

    /// 取书源的发现分类（优先内存缓存）
    static func kinds(for source: BookSource, forceRefresh: Bool = false) async throws -> [ExploreKind] {
        if !forceRefresh, let cached = ExploreKindCache.shared.get(source) {
            return cached
        }
        let raw = (source.exploreUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return [] }

        let ruleText: String
        if let script = jsBody(of: raw) {
            ruleText = try await ExploreService.onBackground { () throws -> String in
                let engine = RuleEngine()
                engine.setSource(source)
                engine.setBaseUrl(source.bookSourceUrl)
                return try ExploreService.evaluateExploreJS(script, engine: engine)
            }
        } else {
            ruleText = raw
        }
        let kinds = ExploreKindParser.parse(ruleText)
        ExploreKindCache.shared.set(kinds, for: source)
        return kinds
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

        let request: AnalyzedUrl = try await ExploreService.onBackground { () throws -> AnalyzedUrl in
            let headers = AnalyzeUrl.sourceHeaders(for: source, engine: engine)
            return try AnalyzeUrl.analyze(kindUrl, key: nil, page: page,
                                          baseUrl: source.bookSourceUrl,
                                          headers: headers, engine: engine)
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
