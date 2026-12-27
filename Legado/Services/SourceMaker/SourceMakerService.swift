import Foundation

// MARK: - 制作书源：App 侧（网络抓取 / 真实引擎复核 / AI 辅助）
//
// 纯逻辑在 SourceMakerCore（CI 逻辑测试覆盖）；这里只接 App 能力：
// - 抓取：AnalyzeUrl 解析地址规则（与阅读时同一套，生成的 searchUrl 在抓取时即被验证），
//   ChapterLoader.fetch 发请求（GBK 解码、webView 选项走隐藏 WKWebView，Cookie 与浏览器共享）；
// - 复核：生成的书源用真实链路再跑一遍——SearchCoordinator 单源搜索 → 规则引擎取详情 →
//   ChapterLoader 目录 → ChapterLoader 正文，结果即预览页上的红绿灯；
// - AI：可选的 OpenAI 兼容接口，只把失败阶段的精简 HTML 骨架发出去，建议规则必须先通过校验才采用。

/// App 抓取器：HTTP 优先；首页被拦 / 要求 webView 时走隐藏 WKWebView
struct SourceMakerAppFetcher: SMFetcher {
    func fetch(_ r: SMPageRequest) async -> SMPage {
        var request: AnalyzedUrl
        do {
            request = try AnalyzeUrl.analyze(r.rule, key: r.key, page: 1, baseUrl: r.baseUrl, headers: [:], engine: nil)
        } catch {
            return SMPage(url: r.rule, error: "地址规则无效：\(error.localizedDescription)")
        }
        if r.forceWebView { request.useWebView = true }
        do {
            let (html, url) = try await ChapterLoader.fetch(request, timeout: 20)
            if html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return SMPage(url: url.absoluteString, error: "页面内容为空", viaWebView: request.useWebView)
            }
            return SMPage(html: html, url: url.absoluteString, viaWebView: request.useWebView)
        } catch {
            return SMPage(url: request.url.absoluteString, error: error.localizedDescription, viaWebView: request.useWebView)
        }
    }
}

// MARK: - 生成结果 → BookSource

extension SMGeneratedSource {
    func makeBookSource() -> BookSource {
        var s = BookSource()
        s.bookSourceUrl = siteURL
        s.bookSourceName = siteName.isEmpty ? (URL(string: siteURL)?.host ?? siteURL) : siteName
        s.bookSourceGroup = "自制"
        s.bookSourceType = kind == .audio ? .audio : (kind == .video ? .video : .text)
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm"
        s.bookSourceComment = "由「制作书源」于 \(df.string(from: Date())) 自动生成，置信度 \(Int(confidence * 100))%。"
            + (notes.isEmpty ? "" : "\n" + notes.joined(separator: "\n"))
        s.enabled = true
        s.enabledExplore = false
        s.searchUrl = searchUrl.isEmpty ? nil : searchUrl
        s.ruleSearch = Self.ruleSet(ruleSearch)
        s.ruleBookInfo = Self.ruleSet(ruleBookInfo)
        s.ruleToc = Self.ruleSet(ruleToc)
        s.ruleContent = Self.ruleSet(ruleContent)
        s.lastUpdateTime = Int64(Date().timeIntervalSince1970 * 1000)
        return s
    }

    /// [字段: 规则] → SourceRuleSet（借宽松解码，键名与 legado JSON 一致）
    static func ruleSet(_ dict: [String: String]) -> SourceRuleSet? {
        guard !dict.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: dict),
              let set = try? JSONDecoder().decode(SourceRuleSet.self, from: data) else { return nil }
        return set
    }
}

enum SourceMakerJSON {
    /// 单个书源的 legado JSON（数组形式，Android legado 与本 App 均可直接导入）
    static func export(_ source: BookSource) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode([source]), let text = String(data: data, encoding: .utf8) else { return "[]" }
        return text
    }
}

// MARK: - 真实链路复核

enum SourceMakerValidator {

    struct Result {
        var stages: [SMStageReport] = []
        /// 复核时发现播放器要点击才加载、而书源还没写 webJs：建议写入的自动点播放脚本
        var suggestedWebJs: String?
        var allOK: Bool { stages.count == SMStageKind.allCases.count && stages.allSatisfy { $0.ok } }
    }

    /// 用真实规则引擎把生成的书源从搜索跑到正文（与用户日常阅读同一条链路）
    static func run(source: BookSource, keyword: String, progress: @escaping @Sendable (String) -> Void) async -> Result {
        var result = Result()
        func add(_ k: SMStageKind, _ ok: Bool, _ msg: String, _ samples: [String] = []) {
            result.stages.append(SMStageReport(kind: k, ok: ok, score: ok ? 1 : 0, message: msg, samples: samples))
        }
        func skip(after k: SMStageKind) {
            let all = SMStageKind.allCases
            guard let i = all.firstIndex(of: k) else { return }
            for r in all[(i + 1)...] { add(r, false, "前一阶段失败，未执行") }
        }

        // ① 搜索（换源用的单源精确搜索：书名需与样例一致）
        progress("复核：搜索…")
        let searched: Swift.Result<[ExploredBook], Error> = await withCheckedContinuation {
            (cont: CheckedContinuation<Swift.Result<[ExploredBook], Error>, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let books = try SearchCoordinator.searchSingleSourceBlocking(source: source, keyword: keyword, timeout: 25)
                    cont.resume(returning: .success(books))
                } catch {
                    cont.resume(returning: .failure(error))
                }
            }
        }
        let books: [ExploredBook]
        switch searched {
        case .success(let b): books = b
        case .failure(let e):
            add(.search, false, "搜索失败：\(e.localizedDescription)")
            skip(after: .search)
            return result
        }
        guard let book = books.first else {
            add(.search, false, "搜索没有返回「\(keyword)」")
            skip(after: .search)
            return result
        }
        add(.search, true, "\(books.count) 条精确结果",
            books.prefix(5).map { [$0.name, $0.author].filter { !$0.isEmpty }.joined(separator: " · ") })

        // ② 详情
        progress("复核：详情…")
        if let info = source.ruleBookInfo, !info.isEmpty {
            do {
                let req = try AnalyzeUrl.analyze(book.bookUrl, baseUrl: source.bookSourceUrl, engine: nil)
                let (html, url) = try await ChapterLoader.fetch(req)
                let pairs: [(String, String?)] = [("name", info.name), ("author", info.author), ("kind", info.kind),
                                                  ("lastChapter", info.lastChapter), ("intro", info.intro), ("tocUrl", info.tocUrl)]
                let samples: [String] = await Task.detached {
                    let e = RuleEngine()
                    e.setSource(source)
                    e.setBaseUrl(url.absoluteString)
                    return pairs.compactMap { key, rule -> String? in
                        guard let rule, !rule.isEmpty,
                              let v = try? e.getString(rule, content: html), !v.isEmpty else { return nil }
                        return "\(SourceMakerPipeline.fieldTitle(key))：\(String(v.prefix(80)))"
                    }
                }.value
                add(.bookInfo, true, samples.isEmpty ? "没取到详情字段（书名作者沿用搜索结果）" : "取到 \(samples.count) 项", samples)
            } catch {
                add(.bookInfo, false, "详情页失败：\(error.localizedDescription)")
            }
        } else {
            add(.bookInfo, true, "未设置详情规则（沿用搜索结果）")
        }

        // ③ 目录
        progress("复核：目录…")
        let shelfBook = Book(title: book.name, author: book.author.isEmpty ? "未知" : book.author,
                             sourceId: source.bookSourceUrl, bookUrl: book.bookUrl, originName: source.bookSourceName)
        let loader = ChapterLoader(book: shelfBook, source: source)
        let toc: [TocEntry]
        do {
            toc = try await loader.loadToc().filter { !$0.isVolume }
        } catch {
            add(.toc, false, "目录失败：\(error.localizedDescription)")
            skip(after: .toc)
            return result
        }
        guard let first = toc.first(where: { ($0.url ?? "").isEmpty == false }) else {
            add(.toc, false, "目录为空")
            skip(after: .toc)
            return result
        }
        let mediaKind: SMContentKind? = source.bookSourceType == .audio ? .audio : (source.bookSourceType == .video ? .video : nil)
        add(.toc, true, "\(toc.count) \(mediaKind == nil ? "章" : "集")", toc.prefix(5).map { $0.title })

        // ④ 媒体（有声 / 视频）：首集地址 → 静态解析 → WebView 嗅探 → HEAD 实测
        if let mediaKind {
            progress("复核：首集媒体地址…")
            let next = toc.dropFirst().first?.url
            let m = await SourceMakerMediaProbe.resolve(loader: loader, source: source, kind: mediaKind,
                                                        title: first.title, url: first.url ?? "", nextUrl: next, progress: progress)
            switch m {
            case .failure(let msg):
                add(.content, false, msg)
            case .success(let found):
                progress("复核：请求媒体地址…")
                let check = await SourceMakerMediaProbe.check(url: found.url, headers: found.headers, kind: mediaKind)
                add(.content, check.ok, "\(found.how) · \(check.summary)", [found.url.absoluteString, check.detail].filter { !$0.isEmpty })
                if found.neededAutoPlay, (source.ruleContent?.webJs ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    result.suggestedWebJs = SMMedia.tapToPlayWebJs
                }
            }
            return result
        }

        // ④ 正文
        progress("复核：正文…")
        let next = toc.dropFirst().first?.url
        let content = await loader.loadContent(title: first.title, url: first.url ?? "", nextChapterUrl: next)
        switch content {
        case .text(let t) where t.count >= 50:
            add(.content, true, "\(t.count) 字", [String(t.prefix(300))])
        case .text:
            add(.content, false, "正文为空或过短")
        case .failure(let m):
            add(.content, false, "正文失败：\(m)")
        case .comic:
            add(.content, false, "章节被识别为漫画图片页，不是文字正文")
        case .video:
            add(.content, false, "章节被识别为视频页")
        }
        return result
    }
}

// MARK: - 媒体复核（有声 / 视频）

enum SourceMakerMediaProbe {

    struct Found {
        var url: URL
        var how: String
        var headers: [String: String]
        /// 嗅探时自动点了播放按钮才出现媒体请求（书源应带 webJs 自动点播放）
        var neededAutoPlay = false
    }

    enum Outcome {
        case success(Found)
        case failure(String)
    }

    /// 与播放器同一条链路：选集直链 → 正文规则（loadMediaPayload）→ 页面静态解析 → WebView 嗅探（音频 includeAudio）
    static func resolve(loader: ChapterLoader, source: BookSource, kind: SMContentKind, title: String, url: String,
                        nextUrl: String?, progress: @escaping @Sendable (String) -> Void) async -> Outcome {
        let (clean, webView) = AudioUrlResolver.parseURLOption(url)
        let base = source.bookSourceURL
        if !webView, let u = AudioUrlResolver.absolutize(clean, base: base), SMMedia.isMediaURL(u.absoluteString, kind: kind) {
            return .success(Found(url: u, how: "选集即直链", headers: [:]))
        }
        let payload: ChapterLoader.MediaPayload
        do {
            payload = try await loader.loadMediaPayload(title: title, url: clean.isEmpty ? url : clean, nextChapterUrl: nextUrl)
        } catch {
            return .failure("播放页打开失败：\(error.localizedDescription)")
        }
        var headers = payload.headers
        if headers.keys.first(where: { $0.lowercased() == "referer" }) == nil {
            headers["Referer"] = payload.pageURL.absoluteString
        }
        let raw = AudioUrlResolver.parseURLOption(payload.raw).url
        if let u = AudioUrlResolver.absolutize(raw, base: payload.pageURL), SMMedia.isMediaURL(u.absoluteString, kind: kind) {
            return .success(Found(url: u, how: "正文规则直出", headers: headers))
        }
        if let s = SMMedia.firstMediaURL(in: payload.html, pageURL: payload.pageURL.absoluteString, kind: kind),
           let u = AudioUrlResolver.absolutize(s, base: payload.pageURL) {
            return .success(Found(url: u, how: "页面静态解析", headers: headers))
        }
        if let block = SMMedia.drmHint(payload.html) { return .failure(block) }
        // 规则返回的是另一个页面（iframe 播放器）就嗅探那一页，否则嗅探播放页本身
        let target: URL = {
            let looksURL = raw.hasPrefix("http") || raw.hasPrefix("//") || raw.hasPrefix("/")
            if looksURL, !raw.contains("<"), !raw.contains("\n"),
               let u = AudioUrlResolver.absolutize(raw, base: payload.pageURL) { return u }
            return payload.pageURL
        }()
        progress("复核：WebView 嗅探 \(target.host ?? "")…")
        let sniffed = await sniff(pageURL: target, headers: payload.headers, source: source, includeAudio: kind == .audio)
        if let u = sniffed.url {
            return .success(Found(url: u, how: sniffed.neededAutoPlay ? "WebView 嗅探（自动点击播放后出现）" : "WebView 嗅探",
                                  headers: headers, neededAutoPlay: sniffed.neededAutoPlay))
        }
        var msg = "静态与 WebView 嗅探都没拿到\(kind == .audio ? "音频" : "视频")地址"
        if let pw = SMMedia.paywallHint(payload.html) { msg += "。" + pw }
        else if let enc = SMMedia.encryptedPlayerHint(payload.html) { msg += "。" + enc }
        else { msg += "（可能需要登录、点击播放才加载，或该集已失效）" }
        return .failure(msg)
    }

    @MainActor
    private static func sniff(pageURL: URL, headers: [String: String], source: BookSource,
                              includeAudio: Bool) async -> (url: URL?, neededAutoPlay: Bool) {
        await withCheckedContinuation { (cont: CheckedContinuation<(url: URL?, neededAutoPlay: Bool), Never>) in
            let sniffer = WebViewSniffer()
            sniffer.sniff(pageURL: pageURL, headers: headers,
                          sourceRegexPattern: source.ruleContent?.sourceRegex,
                          webJs: source.ruleContent?.webJs,
                          includeAudio: includeAudio,
                          detectByContentType: true,
                          timeout: 20) { urls in
                // 闭包持有 sniffer，直到嗅探结束
                cont.resume(returning: (urls.first, sniffer.didNeedAutoPlay))
            }
        }
    }

    struct Check {
        var ok: Bool
        var summary: String
        var detail: String
    }

    /// HEAD 实测（不支持 HEAD 时退为 Range GET 前 1KB）：状态码 + Content-Type，m3u8 校验 #EXTM3U
    static func check(url: URL, headers: [String: String], kind: SMContentKind) async -> Check {
        func request(_ method: String) -> URLRequest {
            var r = URLRequest(url: url, timeoutInterval: 15)
            r.httpMethod = method
            r.setValue(NetworkService.iPhoneUA, forHTTPHeaderField: "User-Agent")
            for (k, v) in headers where k.lowercased() != "user-agent" && k.lowercased() != CookieStore.jarOffHeader.lowercased() {
                r.setValue(v, forHTTPHeaderField: k)
            }
            if method == "GET" { r.setValue("bytes=0-1023", forHTTPHeaderField: "Range") }
            return r
        }
        var status = 0
        var type = ""
        var body = Data()
        var errorText = ""
        for method in ["HEAD", "GET"] {
            do {
                let (data, resp) = try await URLSession.shared.data(for: request(method))
                let http = resp as? HTTPURLResponse
                status = http?.statusCode ?? 0
                type = (http?.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
                body = data.prefix(1024)
                if (200..<400).contains(status), method == "GET" || !url.path.lowercased().contains(".m3u8") { break }
            } catch {
                errorText = error.localizedDescription
            }
        }
        if status == 0 {
            return Check(ok: false, summary: "请求失败", detail: errorText)
        }
        let head = String(decoding: body.prefix(16), as: UTF8.self)
        let isM3U8 = head.hasPrefix("#EXTM3U") || type.contains("mpegurl")
        let mediaType = type.hasPrefix("audio/") || type.hasPrefix("video/") || isM3U8
            || type.contains("octet-stream") || type.contains("mp2t") || type.contains("binary")
        let looksHTML = type.contains("text/html") || head.lowercased().hasPrefix("<!doc") || head.lowercased().hasPrefix("<html")
        let ok = (200..<400).contains(status) && !looksHTML && (mediaType || SMMedia.isMediaURL(url.absoluteString, kind: kind))
        var summary = "HTTP \(status)"
        if !type.isEmpty { summary += " · \(type.components(separatedBy: ";").first ?? type)" }
        if url.path.lowercased().contains(".m3u8") { summary += head.hasPrefix("#EXTM3U") ? " · #EXTM3U ✓" : (body.isEmpty ? "" : " · 非 m3u8 内容") }
        var detail = ""
        if looksHTML { detail = "返回的是网页而不是媒体（多半是防盗链 / 需登录 / 地址已过期）" }
        else if status == 403 || status == 401 { detail = "被拒绝访问：可能需要 Referer / Cookie，或地址带时效签名已过期" }
        return Check(ok: ok, summary: summary, detail: detail)
    }
}

// MARK: - AI 辅助（可选）

struct SourceMakerAIConfig: Equatable {
    var baseURL: String
    var model: String
    var apiKey: String

    static let keychainService = "legado.sourceMaker.ai"
    private static let baseKey = "legado.sourceMaker.ai.baseURL"
    private static let modelKey = "legado.sourceMaker.ai.model"

    var isConfigured: Bool {
        !baseURL.trimmingCharacters(in: .whitespaces).isEmpty && !apiKey.isEmpty && !model.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// 地址 / 模型存 UserDefaults；Key 只进 Keychain（本机、不随备份迁移、不写日志）
    static func load() -> SourceMakerAIConfig {
        SourceMakerAIConfig(
            baseURL: UserDefaults.standard.string(forKey: baseKey) ?? "https://api.openai.com/v1",
            model: UserDefaults.standard.string(forKey: modelKey) ?? "gpt-4o-mini",
            apiKey: KeychainStore.get(service: keychainService, account: "apiKey") ?? ""
        )
    }

    func save() {
        UserDefaults.standard.set(baseURL.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.baseKey)
        UserDefaults.standard.set(model.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.modelKey)
        KeychainStore.set(apiKey.trimmingCharacters(in: .whitespacesAndNewlines), service: Self.keychainService, account: "apiKey")
    }

    static func clearKey() {
        KeychainStore.set(nil, service: keychainService, account: "apiKey")
    }
}

enum SourceMakerAI {

    enum AIError: LocalizedError {
        case notConfigured, badResponse(String)
        var errorDescription: String? {
            switch self {
            case .notConfigured: return "未配置 AI 接口"
            case .badResponse(let m): return "AI 接口返回异常：\(m)"
            }
        }
    }

    /// 请求一次规则建议（OpenAI 兼容 /chat/completions）。不记录请求体与 Key。
    static func suggest(stage: SMStageKind, page: SMPage, keyword: String, config: SourceMakerAIConfig) async throws -> [String: String] {
        guard config.isConfigured else { throw AIError.notConfigured }
        var base = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        let endpoint = base.hasSuffix("/chat/completions") ? base : base + "/chat/completions"
        guard let url = URL(string: endpoint) else { throw AIError.badResponse("接口地址无效") }
        let body: [String: Any] = [
            "model": config.model,
            "temperature": 0,
            "messages": [
                ["role": "system", "content": SMAIPrompt.system],
                ["role": "user", "content": SMAIPrompt.user(stage: stage, pageURL: page.url, keyword: keyword,
                                                            skeleton: SourceMakerCore.skeleton(page.html))],
            ],
        ]
        var req = URLRequest(url: url, timeoutInterval: 60)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw AIError.badResponse("HTTP \(status)")
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw AIError.badResponse("无法解析回复")
        }
        let rules = SMAIPrompt.parse(content)
        if rules.isEmpty { throw AIError.badResponse("回复里没有规则 JSON") }
        return rules
    }

    /// 对生成结果里失败的阶段逐个求 AI 建议；建议必须在已抓到的页面上通过校验才采用。
    /// 搜索阶段被修好时返回需要重跑管线的 override。
    static func assist(_ g: inout SMGeneratedSource, keyword: String, config: SourceMakerAIConfig,
                       progress: @escaping @Sendable (String) -> Void) async -> (rule: String, rules: [String: String])? {
        var log: [String] = []
        defer { if !log.isEmpty { g.notes.append(contentsOf: log) } }

        if g.stage(.search)?.ok != true, let page = g.pages["search"], !g.searchUrl.isEmpty {
            progress("AI：分析搜索结果页…")
            do {
                let rules = try await suggest(stage: .search, page: page, keyword: keyword, config: config)
                if SourceMakerCore.searchWithRules(html: page.html, pageURL: page.url, keyword: keyword, rules: rules) != nil {
                    log.append("AI 给出的搜索列表规则已通过校验。")
                    return (g.searchUrl, rules)
                }
                log.append("AI 的搜索规则没通过校验，未采用。")
            } catch {
                log.append("AI 辅助（搜索）失败：\(error.localizedDescription)")
            }
            return nil
        }
        if g.stage(.toc)?.ok != true, let page = g.pages["toc"] ?? g.pages["bookInfo"] {
            progress("AI：分析目录页…")
            do {
                let rules = try await suggest(stage: .toc, page: page, keyword: keyword, config: config)
                if let t = SourceMakerCore.tocWithRules(html: page.html, pageURL: page.url, rules: rules) {
                    g.ruleToc = rules
                    g.stages.removeAll { $0.kind == .toc }
                    g.stages.append(SMStageReport(kind: .toc, ok: true, score: t.score, message: "\(t.chapters.count) 章（AI 建议）",
                                                  samples: t.chapters.prefix(5).map { $0.title }, pageURL: page.url))
                    log.append("AI 给出的目录规则已通过校验（正文阶段请点「重新测试」验证）。")
                } else {
                    log.append("AI 的目录规则没通过校验，未采用。")
                }
            } catch {
                log.append("AI 辅助（目录）失败：\(error.localizedDescription)")
            }
        }
        if g.kind == .text, g.stage(.content)?.ok != true, let page = g.pages["content"] {
            progress("AI：分析正文页…")
            do {
                let rules = try await suggest(stage: .content, page: page, keyword: keyword, config: config)
                if let c = SourceMakerCore.contentWithRules(html: page.html, rules: rules) {
                    g.ruleContent = rules
                    g.stages.removeAll { $0.kind == .content }
                    g.stages.append(SMStageReport(kind: .content, ok: true, score: c.score, message: "\(c.text.count) 字（AI 建议）",
                                                  samples: [String(c.text.prefix(300))], pageURL: page.url))
                    log.append("AI 给出的正文规则已通过校验。")
                } else {
                    log.append("AI 的正文规则没通过校验，未采用。")
                }
            } catch {
                log.append("AI 辅助（正文）失败：\(error.localizedDescription)")
            }
        }
        return nil
    }
}
