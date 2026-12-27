import Foundation

// MARK: - 结果类型

/// 目录项（ChapterLoader 产出，BookReaderView 再映射成 ReaderChapter）
struct TocEntry {
    let title: String
    /// 章节地址规则：已绝对化，保留 legado `,{选项}`（POST / charset / webView / headers）
    let url: String?
    /// 备选地址（多行 chapterUrl 的其他候选 / 相对书源根解析的结果），403 / 404 时依次重试
    let altUrls: [String]
    let isVolume: Bool
}

/// 一章正文的抓取结果。失败与正文严格区分：失败**不**进任何缓存、不写进下载的 TXT（审计 #8）。
enum ChapterContent {
    case text(String)
    case comic(images: [URL], headers: [String: String], referer: String)
    case video
    case failure(String)
}

// MARK: - 章节加载器

/// 阅读链路的后台加载器（审计 #1 / #7 / #19）。
///
/// 背景：BookReaderView 是 SwiftUI View（iOS 18 SDK 下为 @MainActor），旧实现把目录 / 正文的
/// 「抓取 + 规则解析 + JS」全写在 View 方法里，于是全部跑在主线程：java.ajax 的同步信号量
/// 等待最多冻结 UI 20s，startBrowserAwait 在主线程等 30s 必然超时，3000 章目录的 SwiftSoup
/// 解析也在主线程。
///
/// 现在（与 SearchCoordinator 同一思路）：
/// - 规则求值 / JS 全部在私有**串行队列** engineQueue 上同步执行——队列线程可以安全阻塞
///   （JS 桥的 semaphore.wait 不占主线程、也不占 Swift 协作线程池），且 JSContext 不会被并发访问；
/// - 网络请求用 async/await 在后台并发进行；
/// - 一本书只持有**一个** RuleEngine / JSContext（审计 #19），jsLib、垫片只注入一次，
///   每章只更新 baseUrl / chapter；@put 变量随引擎跨章共享，并经 BookVariableStore 持久化（审计 #6）；
/// - 地址一律走 AnalyzeUrl（`,{"method":"POST","charset":"gbk","webView":true,"headers":…}`），
///   支持 ruleBookInfo.tocUrl、nextTocUrl / nextContentUrl 多页拼接（去重 + 上限）、
///   ruleContent.replaceRegex（审计 #7）。
///
/// View 只 `await` 结果并在主线程写 @State。
final class ChapterLoader: @unchecked Sendable {

    let book: Book
    let source: BookSource

    /// 多页目录 / 正文的页数上限（防止 nextUrl 循环或站点无限翻页）
    static let maxPages = 20

    private let engine: RuleEngine
    private let engineQueue = DispatchQueue(label: "legado.chapterLoader.engine", qos: .userInitiated)

    private let lock = NSLock()
    /// 同一章节地址的在途请求（预取 / 翻页占位 / 听书同时要同一章时只抓一次）
    private var inflight: [String: Task<ChapterContent, Never>] = [:]
    /// 目录页地址：正文相对地址的解析基准（legado：章节 url 相对目录页）
    private var tocBase: String
    /// 书籍详情页地址（绝对化，Referer 兜底）
    private let bookAbsolute: String
    /// 书源 header（可能含 @js，只在 engineQueue 上求值一次）
    private var cachedHeaders: [String: String]?

    init(book: Book, source: BookSource) {
        self.book = book
        self.source = source
        let rawBookUrl = book.bookUrl ?? ""
        let bookPart = AnalyzeUrl.splitOptions(rawBookUrl).0
        let absolute = AnalyzeUrl.absoluteURL(base: source.bookSourceUrl, relative: bookPart)
        self.bookAbsolute = absolute
        self.tocBase = absolute
        self.engine = Self.makeEngine(source: source, book: book)
    }

    /// 阅读链路统一的引擎配置：书源（jsLib / header / 登录 Cookie / java.* 桥）+ 书（@put 变量持久化）。
    /// 视频阅读器、规则测试台与文本阅读器都经这里创建引擎，保证同一书源规则求值结果一致。
    static func makeEngine(source: BookSource?, book: Book?) -> RuleEngine {
        let engine = RuleEngine()
        engine.setSource(source)
        engine.setBook(book)
        return engine
    }

    // MARK: - 引擎队列

    /// 在 engineQueue 上同步执行规则求值（可阻塞），以 async 形式返回
    private func onEngine<T>(_ body: @escaping (RuleEngine) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
            engineQueue.async { [engine] in
                do { cont.resume(returning: try body(engine)) } catch { cont.resume(throwing: error) }
            }
        }
    }

    /// 书源 header（仅 engineQueue 上调用）
    private func baseHeaders(_ e: RuleEngine) -> [String: String] {
        if let cachedHeaders { return cachedHeaders }
        let headers = AnalyzeUrl.sourceHeaders(for: source, engine: e)
        cachedHeaders = headers
        return headers
    }

    private func currentTocBase() -> String {
        lock.lock(); defer { lock.unlock() }
        return tocBase
    }

    private func setTocBase(_ value: String) {
        lock.lock(); tocBase = value; lock.unlock()
    }

    /// 地址规则 → 请求（JS / {{}} / 选项 / charset 编码 / 相对地址），Referer 缺省时补上
    private func analyze(_ rule: String, baseUrl: String, referer: String?) async throws -> AnalyzedUrl {
        try await onEngine { [weak self] e in
            guard let self else { throw RuleError.emptyResult }
            e.resetTransientState()
            e.setBaseUrl(baseUrl)
            var headers = self.baseHeaders(e)
            if let referer, !referer.isEmpty,
               !headers.keys.contains(where: { $0.caseInsensitiveCompare("Referer") == .orderedSame }) {
                headers["Referer"] = referer
            }
            return try AnalyzeUrl.analyze(rule, key: nil, page: nil, baseUrl: baseUrl,
                                          headers: headers, engine: e)
        }
    }

    // MARK: - 网络

    /// 按 AnalyzedUrl 发请求：webView 先走隐藏浏览器；POST / GET；charset（gbk 家族走 GB18030）；retry。
    /// 返回 (文本, 最终地址)——重定向后的地址作为解析阶段的 baseUrl（legado setRedirectUrl）。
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

    // MARK: - 目录

    /// 抓取目录（legado BookInfo.tocUrl → BookChapterList）。
    /// - 有 ruleBookInfo.tocUrl：先抓详情页（可经 init 规则预处理），求出目录页地址；
    ///   目录页与详情页相同时复用已抓取的页面；
    /// - 目录页按 nextTocUrl 翻页：单个 next 顺链跟进，多个 next 一次性全抓（legado 语义），
    ///   已访问地址去重，最多 maxPages 页；
    /// - chapterList 以 `-` 开头时整体倒序（legado 规则约定）。
    /// 返回空数组表示书源没有可用的目录规则（调用方降级为单章）。
    func loadToc() async throws -> [TocEntry] {
        guard let bookRule = book.bookUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bookRule.isEmpty else {
            throw RuleError.unsupportedMode("书籍缺少 bookUrl")
        }
        guard let rules = source.ruleToc,
              var listRule = rules.chapterList?.trimmingCharacters(in: .whitespacesAndNewlines),
              !listRule.isEmpty else {
            return []
        }
        var reverse = false
        if listRule.hasPrefix("-") {
            reverse = true
            listRule.removeFirst()
        } else if listRule.hasPrefix("+") {
            listRule.removeFirst()
        }
        let finalListRule = listRule

        // ① 详情页 → tocUrl
        var firstPage: (html: String, url: URL)? = nil
        var tocRule = bookRule
        let bookRequest = try await analyze(bookRule, baseUrl: source.bookSourceUrl, referer: bookAbsolute)
        if let tocUrlRule = source.ruleBookInfo?.tocUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
           !tocUrlRule.isEmpty {
            let (html, finalURL) = try await Self.fetch(bookRequest)
            let initRule = source.ruleBookInfo?.initRule
            let resolved: String = try await onEngine { e in
                e.resetTransientState()
                e.setBaseUrl(finalURL.absoluteString)
                var content = html
                if let initRule, !initRule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   let value = try? e.getString(initRule, content: html), !value.isEmpty {
                    content = value
                }
                let raw = (try? e.getString(tocUrlRule, content: content)) ?? ""
                return Self.firstLine(raw)
            }
            let tocAbs = resolved.isEmpty ? "" : Self.absolutize(resolved, base: finalURL.absoluteString)
            if tocAbs.isEmpty || Self.sameURL(tocAbs, finalURL.absoluteString)
                || Self.sameURL(tocAbs, bookRequest.url.absoluteString) {
                firstPage = (html, finalURL)
            } else {
                tocRule = tocAbs
            }
        }

        // ② 目录页（含 nextTocUrl 翻页）
        var entries: [TocEntry] = []
        var seenChapterUrls = Set<String>()
        var visited = Set<String>()
        var pending: [String] = [tocRule]
        var chain = true
        var pages = 0
        while !pending.isEmpty, pages < Self.maxPages {
            let rule = pending.removeFirst()
            let html: String
            let pageURL: URL
            if pages == 0, let firstPage {
                html = firstPage.html
                pageURL = firstPage.url
                visited.insert(bookRequest.url.absoluteString)
            } else {
                let base = pages == 0 ? source.bookSourceUrl : currentTocBase()
                let request: AnalyzedUrl
                do {
                    request = try await analyze(rule, baseUrl: base, referer: bookAbsolute)
                } catch {
                    if pages == 0 { throw error }
                    continue
                }
                if visited.contains(request.url.absoluteString) { continue }
                visited.insert(request.url.absoluteString)
                do {
                    (html, pageURL) = try await Self.fetch(request)
                } catch {
                    if pages == 0 { throw error }
                    break   // 后续页失败：保留已取到的章节
                }
            }
            visited.insert(pageURL.absoluteString)
            if pages == 0 { setTocBase(pageURL.absoluteString) }
            let isFirst = pages == 0
            pages += 1

            let parsed: (entries: [TocEntry], nexts: [String]) = try await onEngine { [weak self] e in
                guard let self else { return ([], []) }
                return try self.parseTocPage(e, html: html, pageURL: pageURL, listRule: finalListRule,
                                             rules: rules, isFirstPage: isFirst)
            }
            for entry in parsed.entries {
                if let url = entry.url {
                    if seenChapterUrls.contains(url) { continue }
                    seenChapterUrls.insert(url)
                }
                entries.append(entry)
            }
            let nexts = parsed.nexts.filter { !visited.contains(AnalyzeUrl.splitOptions($0).0) && !visited.contains($0) }
            if isFirst, nexts.count > 1 {
                // 多个下一页：一次性全抓，不再顺链（legado BookChapterList 并发分支）
                pending = nexts
                chain = false
            } else if chain, let next = nexts.first {
                pending = [next]
            }
        }
        if reverse { entries.reverse() }
        return entries
    }

    /// 解析单个目录页（仅 engineQueue 上调用）
    private func parseTocPage(_ e: RuleEngine, html: String, pageURL: URL, listRule: String,
                              rules: SourceRuleSet, isFirstPage: Bool) throws -> ([TocEntry], [String]) {
        e.resetTransientState()
        e.setBaseUrl(pageURL.absoluteString)
        e.setChapter(title: nil, nextUrl: nil)
        var ruleError: String?
        let items = BookListAnalyzer.items(rule: listRule, html: html, engine: e, ruleError: &ruleError)
        if items.isEmpty, isFirstPage, let ruleError {
            throw RuleError.ruleFailed(ruleError)
        }
        let sourceBase = source.bookSourceURL
        var result: [TocEntry] = []
        result.reserveCapacity(items.count)
        for item in items {
            let rawName = BookListAnalyzer.field(rules.chapterName, item: item, engine: e)
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            let urlRaw = BookListAnalyzer.field(rules.chapterUrl, item: item, engine: e)
            let isVolumeText = BookListAnalyzer.field(rules.isVolume, item: item, engine: e)
            let isVolume = isVolumeText == "true" || isVolumeText == "1"
            var (primary, alts) = Self.resolveChapterURL(urlRaw, page: pageURL, sourceBase: sourceBase)
            if primary == nil, !isVolume, urlRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // legado TocAnalyzer：章节 url 为空时用目录页地址
                primary = pageURL.absoluteString
                alts = []
            }
            result.append(TocEntry(title: name, url: primary, altUrls: alts, isVolume: isVolume))
        }
        var nexts: [String] = []
        if let nextRule = rules.nextTocUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !nextRule.isEmpty {
            let list = (try? e.getStringList(nextRule, content: html)) ?? []
            for raw in list {
                let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty else { continue }
                let abs = Self.absolutize(line, base: pageURL.absoluteString)
                if Self.sameURL(abs, pageURL.absoluteString) || nexts.contains(abs) { continue }
                nexts.append(abs)
            }
        }
        return (result, nexts)
    }

    // MARK: - 正文

    /// 抓取一章正文（同一地址的并发请求合并为一次）。永不抛错：失败以 `.failure` 返回。
    ///
    /// 章节磁盘缓存（审计 #26）：传入 `index` 时先查 `ChapterCache`（命中则不联网），
    /// 联网成功且非空的**原文**（替换规则之前）写回缓存；失败 / 漫画 / 视频一律不缓存。
    /// 返回的 `.text` 已应用当前替换规则（在后台执行，不占主线程）。
    func loadContent(index: Int? = nil, title: String, url: String, altUrls: [String] = [],
                     nextChapterUrl: String?) async -> ChapterContent {
        let task: Task<ChapterContent, Never>
        lock.lock()
        if let existing = inflight[url] {
            task = existing
        } else {
            task = Task.detached { [weak self] in
                guard let self else { return .failure("阅读器已关闭") }
                if let index, let cached = ChapterCache.shared.read(book: self.book, index: index, url: url) {
                    return .text(self.displayText(fromRaw: cached))
                }
                let result = await self.performContent(title: title, url: url, altUrls: altUrls,
                                                       nextChapterUrl: nextChapterUrl)
                if case .text(let raw) = result {
                    if let index, !raw.isEmpty {
                        ChapterCache.shared.write(book: self.book, index: index, url: url, text: raw)
                    }
                    return .text(self.displayText(fromRaw: raw))
                }
                return result
            }
            inflight[url] = task
        }
        lock.unlock()
        let result = await task.value
        lock.lock()
        if inflight[url] == task { inflight[url] = nil }
        lock.unlock()
        return result
    }

    private func performContent(title: String, url: String, altUrls: [String],
                                nextChapterUrl: String?) async -> ChapterContent {
        let candidates = [url] + altUrls.filter { $0 != url }
        var lastError: Error?
        var lastURL = url
        for (index, rule) in candidates.enumerated() {
            lastURL = rule
            do {
                return try await loadContentPages(rule: rule, title: title, nextChapterUrl: nextChapterUrl)
            } catch let netError as NetworkError {
                lastError = netError
                // 403 / 404 常见于章节地址拼错或防盗链：换候选地址重试（v44 起 403 也纳入）
                if case .badStatus(let status) = netError, status == 403 || status == 404,
                   index + 1 < candidates.count {
                    continue
                }
                break
            } catch {
                lastError = error
                break
            }
        }
        let shown = AnalyzeUrl.splitOptions(lastURL).0
        let reason = lastError?.localizedDescription ?? "未知错误"
        return .failure("\(reason)（\(shown)）")
    }

    private struct ContentPage {
        var raw: String
        var nexts: [String]
        var video: Bool
    }

    /// 有声书一集的抓取结果：正文规则的**原文**（不清洗、不拼多页），以及页面本身。
    /// 音频地址可能是规则直接返回的一条 URL，也可能藏在页面 HTML / JS 里，
    /// 所以把 raw、html、pageURL、headers 一起交给 AudioSession 决定下一步（必要时嗅探）。
    struct MediaPayload {
        var raw: String
        var html: String
        var pageURL: URL
        var headers: [String: String]
    }

    /// 抓取一集「正文」原文（有声书专用）。与 loadContentPages 的区别：
    /// 不做文本清洗、不拼 nextContentUrl、不写章节文本缓存——音频地址不是正文。
    func loadMediaPayload(title: String, url: String, nextChapterUrl: String?) async throws -> MediaPayload {
        let contentRule = source.ruleContent?.content ?? ""
        let base = currentTocBase()
        let request = try await analyze(url, baseUrl: base, referer: bookAbsolute)
        let (html, pageURL) = try await Self.fetch(request)
        let raw: String = try await onEngine { [weak self] e -> String in
            guard let self else { return "" }
            e.resetTransientState()
            e.setBaseUrl(pageURL.absoluteString)
            e.setChapter(title: title, nextUrl: nextChapterUrl)
            return (try? e.getString(contentRule, content: html)) ?? ""
        }
        return MediaPayload(raw: raw.trimmingCharacters(in: .whitespacesAndNewlines),
                            html: html, pageURL: pageURL, headers: request.headers)
    }

    /// 书源请求头（含 `@js:` 动态 header，在引擎队列上求值一次并缓存）。不含 Referer。
    func sourceHeaders() async -> [String: String] {
        (try? await onEngine { [weak self] e -> [String: String] in
            guard let self else { return [:] }
            return self.baseHeaders(e)
        }) ?? [:]
    }

    /// 对已抓取的正文页再求值一次正文规则（视频源「请刷新」占位：第二次求值才 startBrowser / 返回地址）。
    /// 与 loadMediaPayload 用同一引擎（同一 JSContext、同一 @put 变量 / cache）。
    func evaluateContentRule(html: String, pageURL: URL, title: String, nextChapterUrl: String?) async -> String {
        let contentRule = source.ruleContent?.content ?? ""
        return (try? await onEngine { e -> String in
            e.resetTransientState()
            e.setBaseUrl(pageURL.absoluteString)
            e.setChapter(title: title, nextUrl: nextChapterUrl)
            return (try? e.getString(contentRule, content: html)) ?? ""
        }) ?? ""
    }

    /// 正文多页抓取：首页 → 视频 / 漫画判定 → nextContentUrl 拼接 → 清洗 → replaceRegex → 替换规则
    private func loadContentPages(rule: String, title: String, nextChapterUrl: String?) async throws -> ChapterContent {
        let contentRule = source.ruleContent?.content ?? ""
        let nextRule = source.ruleContent?.nextContentUrl?.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = currentTocBase()

        let firstRequest = try await analyze(rule, baseUrl: base, referer: bookAbsolute)
        let (firstHTML, firstURL) = try await Self.fetch(firstRequest)
        let first = try await onEngine { [weak self] e -> ContentPage in
            guard let self else { return ContentPage(raw: "", nexts: [], video: false) }
            return self.parseContentPage(e, html: firstHTML, pageURL: firstURL, title: title,
                                         contentRule: contentRule, nextRule: nextRule,
                                         nextChapterUrl: nextChapterUrl)
        }
        // 视频书源的「正文」可能是播放地址，也可能只是一段提示 HTML——后者靠
        // java.startBrowser 的副作用声明播放意图。任一命中即切到视频阅读器。
        if first.video { return .video }

        if let comic = await detectComic(raw: first.raw, html: firstHTML, url: firstURL,
                                         title: title, headers: firstRequest.headers) {
            return comic
        }

        // 多页正文（「本章未完，点击下一页」）
        var raws = [first.raw]
        var visited: Set<String> = [firstRequest.url.absoluteString, firstURL.absoluteString]
        let nextChapterKey = nextChapterUrl.map { AnalyzeUrl.splitOptions($0).0 }
        var queue = first.nexts
        let chain = first.nexts.count == 1
        var pages = 1
        while !queue.isEmpty, pages < Self.maxPages {
            let next = queue.removeFirst()
            let key = AnalyzeUrl.splitOptions(next).0
            // legado：下一页地址等于下一章地址时说明本章已完
            if let nextChapterKey, Self.sameURL(key, nextChapterKey) { break }
            if visited.contains(key) { continue }
            let request: AnalyzedUrl
            let html: String
            let pageURL: URL
            do {
                request = try await analyze(next, baseUrl: firstURL.absoluteString, referer: firstURL.absoluteString)
                if visited.contains(request.url.absoluteString) { continue }
                visited.insert(request.url.absoluteString)
                visited.insert(key)
                (html, pageURL) = try await Self.fetch(request)
            } catch {
                break   // 后续页失败：保留已取到的部分（与 legado 一致，不整章报错）
            }
            visited.insert(pageURL.absoluteString)
            let page = try await onEngine { [weak self] e -> ContentPage in
                guard let self else { return ContentPage(raw: "", nexts: [], video: false) }
                return self.parseContentPage(e, html: html, pageURL: pageURL, title: title,
                                             contentRule: contentRule, nextRule: nextRule,
                                             nextChapterUrl: nextChapterUrl)
            }
            raws.append(page.raw)
            pages += 1
            if chain, let follow = page.nexts.first(where: { !visited.contains(AnalyzeUrl.splitOptions($0).0) }) {
                queue = [follow]
            }
        }

        // 内容清洗：ruleContent 抽到的可能是原始 HTML（<div> / <script> / <p>），
        // 对齐 legado HtmlFormatter——去 script/style、块标签转换行、去残余标签、解码实体。
        var text = raws.map { Self.cleanChapterContent($0) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")

        // ruleContent.replaceRegex（legado：逐行 trim 后按规则替换，如 `##广告.*##`）
        if let replaceRegex = source.ruleContent?.replaceRegex?.trimmingCharacters(in: .whitespacesAndNewlines),
           !replaceRegex.isEmpty, !text.isEmpty {
            let normalized = text.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .joined(separator: "\n")
            let pageBase = firstURL.absoluteString
            text = (try? await onEngine { e -> String in
                e.resetTransientState()
                e.setBaseUrl(pageBase)
                return (try? e.getString(replaceRegex, content: normalized)) ?? normalized
            }) ?? normalized
        }

        // 返回**原文**（替换规则之前）：由 loadContent 写磁盘缓存，再按当前替换规则生成显示文本（审计 #26）
        return .text(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: - 替换规则（显示时应用）

    /// 原文 → 显示文本：按当前替换规则净化（对齐 legado ReplaceRule）。任意线程可调用。
    func displayText(fromRaw raw: String) -> String {
        let replaced = ReplaceRuleStore.shared.applyContent(
            raw, bookName: book.title,
            sourceName: source.bookSourceName, sourceUrl: source.bookSourceUrl
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        return replaced.isEmpty ? "（本章无内容）" : replaced
    }

    /// 替换规则变化后，用磁盘缓存的原文重新生成显示文本（后台执行）。
    /// 返回 nil 表示该章没有缓存（调用方需要重新抓取）。
    func redisplay(index: Int, url: String) async -> String? {
        await Task.detached(priority: .userInitiated) { [weak self] () -> String? in
            guard let self,
                  let raw = ChapterCache.shared.read(book: self.book, index: index, url: url) else { return nil }
            return self.displayText(fromRaw: raw)
        }.value
    }

    /// 章节标题按当前替换规则（勾选「作用于标题」）净化。任意线程可调用。
    func displayTitle(fromRaw raw: String) -> String {
        ReplaceRuleStore.shared.applyTitle(raw, bookName: book.title,
                                           sourceName: source.bookSourceName,
                                           sourceUrl: source.bookSourceUrl)
    }

    /// 单页正文求值（仅 engineQueue 上调用）
    private func parseContentPage(_ e: RuleEngine, html: String, pageURL: URL, title: String,
                                  contentRule: String, nextRule: String?,
                                  nextChapterUrl: String?) -> ContentPage {
        let page = pageURL.absoluteString
        e.resetTransientState()
        // baseUrl 必须是当前章节页地址：影视书源正文 JS 普遍写 `java.startBrowser(baseUrl,title)`
        e.setBaseUrl(page)
        e.setChapter(title: title, nextUrl: nextChapterUrl)
        VideoIntentStore.shared.clear(page: page)
        let raw: String
        do {
            raw = try e.getString(contentRule, content: html)
        } catch {
            print("[ChapterLoader] 正文规则求值失败 \(page): \(error.localizedDescription)")
            raw = ""
        }
        let video = Self.isVideoPayload(raw) || VideoIntentStore.shared.peek(page: page) != nil
        var nexts: [String] = []
        if let nextRule, !nextRule.isEmpty {
            let list = (try? e.getStringList(nextRule, content: html)) ?? []
            for item in list {
                let line = item.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty else { continue }
                let abs = Self.absolutize(line, base: page)
                if Self.sameURL(abs, page) || nexts.contains(abs) { continue }
                nexts.append(abs)
            }
        }
        return ContentPage(raw: raw, nexts: nexts, video: video)
    }

    /// 漫画 / 图片书源三级兜底（v44）：① ruleContent 结果；② 章节页原始 HTML；
    /// ③ 隐藏 WebView 执行页面 JS 后的 DOM（图片地址被 JS 解密后才插入 <img> 的站点）。
    private func detectComic(raw: String, html: String, url: URL, title: String,
                             headers: [String: String]) async -> ChapterContent? {
        var images = ComicPageDetector.imageURLs(from: raw, base: url)
        let textOnlyRule = raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let comicChapter = Self.looksLikeComicChapter(title: title, raw: raw)
        if images.count < 2 {
            let fromHTML = ComicPageDetector.imageURLs(from: html, base: url)
            if fromHTML.count > images.count { images = fromHTML }
        }
        if images.count < 2 && (textOnlyRule || comicChapter) {
            let probed = await ComicPageProbe.imageURLStrings(from: url, headers: headers)
            if !probed.isEmpty {
                let fromDOM = ComicPageDetector.imageURLs(
                    from: probed.joined(separator: "\n"), base: url, looseLines: true)
                if fromDOM.count > images.count { images = fromDOM }
            }
        }
        let imageOnly = !images.isEmpty && ComicPageDetector.isImageOnlyPayload(raw)
        let comicSignal = imageOnly || textOnlyRule || comicChapter
        let manyImages = images.count >= 2 && (comicSignal || ComicPageDetector.isImageOnlyPayload(html))
        let singleLongImage = images.count == 1 && comicSignal
        guard manyImages || singleLongImage else { return nil }
        return .comic(images: images, headers: headers, referer: url.absoluteString)
    }

    // MARK: - 地址工具

    /// 取多行结果的第一行非空值
    static func firstLine(_ raw: String) -> String {
        raw.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""
    }

    /// 地址规则绝对化，保留 `,{选项}`
    static func absolutize(_ rule: String, base: String) -> String {
        let (urlPart, option) = AnalyzeUrl.splitOptions(rule)
        let absolute = AnalyzeUrl.absoluteURL(base: base, relative: urlPart)
        if let option, !option.isEmpty { return absolute + "," + option }
        return absolute
    }

    /// 忽略末尾斜杠 / 片段的地址比较
    static func sameURL(_ a: String, _ b: String) -> Bool {
        func norm(_ s: String) -> String {
            var t = AnalyzeUrl.splitOptions(s).0.trimmingCharacters(in: .whitespacesAndNewlines)
            if let hash = t.firstIndex(of: "#") { t = String(t[..<hash]) }
            while t.hasSuffix("/") { t.removeLast() }
            return t
        }
        return norm(a) == norm(b)
    }

    /// 章节地址解析：多行候选按「像章节链接」优先排序；每个候选先相对目录页、再相对书源根解析；
    /// `,{选项}` 原样保留（旧实现把整串交给 URLSanitizer，带选项的地址直接变成 nil）。
    static func resolveChapterURL(_ raw: String, page: URL, sourceBase: URL?) -> (String?, [String]) {
        var results: [String] = []
        for candidate in urlFieldCandidates(raw, avoiding: page.absoluteString) {
            let (urlPart, option) = AnalyzeUrl.splitOptions(candidate)
            let suffix = (option?.isEmpty == false) ? "," + option! : ""
            for base in [page, sourceBase] {
                guard let resolved = resolveURL(urlPart, base: base) else { continue }
                let value = resolved.absoluteString + suffix
                if !results.contains(value) { results.append(value) }
            }
        }
        return (results.first, Array(results.dropFirst().prefix(4)))
    }

    /// 规则求值可能把多个候选值用换行拼成一个字符串（数组 join("\n")）。整串交给 URL(string:)
    /// 会把换行编码成 %0A，请求畸形路径 → HTTP 403（公子 11-06 截图实证）。
    /// 按行拆开，优先挑「不是目录页」的章节链接。
    static func urlFieldCandidates(_ raw: String, avoiding page: String?) -> [String] {
        let lines = raw.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var seen = Set<String>()
        var unique: [String] = []
        for line in lines where !seen.contains(line) {
            seen.insert(line)
            unique.append(line)
        }
        guard unique.count > 1, let page else { return unique }
        let chapterMarks = ["chapter", "/read", "read/", "/page", "episode",
                            "-1-", "-2-", "话", "卷", "页", "/p/"]
        func score(_ s: String) -> Int {
            let lower = s.lowercased()
            var v = 0
            if chapterMarks.contains(where: { lower.contains($0) }) { v += 2 }
            if lower == page.lowercased() || lower.hasSuffix(page.lowercased()) { v -= 3 }
            if lower.contains("/comic/") && !lower.contains("chapter") { v -= 1 }
            return v
        }
        return unique.enumerated()
            .sorted { a, b in
                let sa = score(a.element), sb = score(b.element)
                return sa == sb ? a.offset < b.offset : sa > sb
            }
            .map { $0.element }
    }

    static func resolveURL(_ relative: String, base: URL?) -> URL? {
        let trimmed = relative.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URLSanitizer.sanitize(trimmed) { return url }
        guard let base else { return nil }
        if let url = URL(string: trimmed, relativeTo: base)?.absoluteURL { return url }
        let absolute = AnalyzeUrl.absoluteURL(base: base.absoluteString, relative: trimmed)
        return AnalyzeUrl.makeURL(absolute)
    }

    // MARK: - 内容判定 / 清洗

    /// 章节名 / 正文是否呈现漫画特征（卷、话、页、p、集、chapter…），
    /// 用于放宽「只有一张图也切图片页」的条件，覆盖长图 / 单页章节。
    static func looksLikeComicChapter(title: String, raw: String) -> Bool {
        let t = title.lowercased()
        let marks = ["卷", "话", "页", "p)", "p）", "集", "chapter", "episode", "page"]
        if marks.contains(where: { t.contains($0) }) { return true }
        let r = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !r.isEmpty, r.count < 800 {
            let lower = r.lowercased()
            if lower.contains("<img") || lower.contains("data-original") { return true }
        }
        return false
    }

    /// 判断正文规则结果是否为「视频载荷」（播放地址而非可读正文）。
    /// 必须含媒体特征，且主体是单个 / 少量 URL 或 JSON 行，避免长篇正文里偶然出现 "m3u8" 被误判。
    /// 支持 legado 的 URL + ##$##,{选项} 与 URL + ,{"webView":true} 两种写法。
    static func isVideoPayload(_ raw: String) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, s.count <= 8192 else { return false }
        if s.uppercased().hasPrefix("#EXTM3U") { return true }
        let lower = s.lowercased()
        let mediaMarks = [".m3u8", ".mp4", ".mpd", ".flv", ".m4v", ".mkv",
                          ".webm", "m3u8", "webview\":true", "webview\": true",
                          "/play/", "/vodplay/", "/vod/", "/video/", "/player/", "/watch/"]
        guard mediaMarks.contains(where: { lower.contains($0) }) else { return false }
        let lines = s.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard lines.count <= 8 else { return false }
        for line in lines {
            let body = line.components(separatedBy: "##$##").first ?? line
            let urlPart = (body.components(separatedBy: ",{").first ?? body)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if urlPart.hasPrefix("{") { continue }
            guard urlPart.hasPrefix("http://") || urlPart.hasPrefix("https://")
                    || urlPart.hasPrefix("//") else { return false }
            if urlPart.contains(" ") { return false }
        }
        return true
    }

    /// 章节正文 HTML 清洗（对齐 legado BookContent / HtmlFormatter）：
    /// 1) 去除 <script>/<style>；2) 块级标签 / <br> 转换行；3) 去残余标签；4) 解码实体；5) 折叠空行。
    static func cleanChapterContent(_ raw: String) -> String {
        guard !raw.isEmpty else { return raw }
        var s = raw
        s = s.replacingOccurrences(of: #"(?is)<script[\s\S]*?</script>"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?is)<style[\s\S]*?</style>"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?i)</(p|div|h[1-6]|li|tr|blockquote|br)>|<br\s*/?>"#, with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?i)<(p|div|h[1-6]|li|tr|blockquote)[^>]*>"#, with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: #"<[^>]*>"#, with: "", options: .regularExpression)
        s = decodeHtmlEntities(s)
        s = s.replacingOccurrences(of: #"\n[ \t]*\n[ \t]*\n+"#, with: "\n\n", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let namedEntities: [String: String] = [
        "nbsp": " ", "amp": "&", "lt": "<", "gt": ">", "quot": "\"",
        "apos": "'", "hellip": "…", "ldquo": "“", "rdquo": "”",
        "lsquo": "‘", "rsquo": "’", "mdash": "—", "ndash": "–",
        "middot": "·", "bull": "•", "copy": "©", "reg": "®"
    ]

    private static let entityRegex = try? NSRegularExpression(pattern: #"&(#[xX]?[0-9a-fA-F]+|[a-zA-Z]+);"#)

    /// 解码常见 HTML 实体（命名 + 十进制 / 十六进制数字实体）。
    /// 单次线性扫描拼接（旧实现每个实体都 replacingCharacters 复制整串，整章实体编码时是平方复杂度）。
    static func decodeHtmlEntities(_ s: String) -> String {
        guard s.contains("&"), let regex = entityRegex else { return s }
        let ns = s as NSString
        let matches = regex.matches(in: s, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return s }
        var out = ""
        out.reserveCapacity(s.utf16.count)
        var cursor = 0
        for m in matches {
            let body = ns.substring(with: m.range(at: 1))
            var replacement: String?
            if body.hasPrefix("#") {
                let digits = body.dropFirst()
                let code: UInt32?
                if digits.hasPrefix("x") || digits.hasPrefix("X") {
                    code = UInt32(digits.dropFirst(), radix: 16)
                } else {
                    code = UInt32(digits)
                }
                if let code, let scalar = UnicodeScalar(code) { replacement = String(scalar) }
            } else {
                replacement = namedEntities[body.lowercased()]
            }
            guard let replacement else { continue }
            if m.range.location > cursor {
                out += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
            }
            out += replacement
            cursor = m.range.location + m.range.length
        }
        if cursor < ns.length { out += ns.substring(from: cursor) }
        return out
    }
}
