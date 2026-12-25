import Foundation

/// 书源类型（对应 legado BookSource.bookSourceType）
enum BookSourceType: Int, Codable {
    case text = 0
    case audio = 1
    case image = 2
    case file = 3
    case video = 4
}

/// 书源内容大类（发现页分类筛选等界面复用，见 `BookSource.contentCategory`）。
/// 与 `BookSourceType` 不同：后者是书源 JSON 里的原始字段（大量书源缺失或填错），
/// 这里综合类型字段、名称 / 分组 / 说明与规则特征推断用户眼中的「这是什么源」。
enum BookSourceCategory: String, CaseIterable, Identifiable {
    case novel
    case comic
    case audio
    case video
    case adult
    case other

    var id: String { rawValue }

    /// 界面展示名
    var title: String {
        switch self {
        case .novel: return "小说书源"
        case .comic: return "漫画书源"
        case .audio: return "有声书源"
        case .video: return "影视书源"
        case .adult: return "成人书源"
        case .other: return "其他"
        }
    }

    /// SF Symbol 图标名
    var systemImage: String {
        switch self {
        case .novel: return "book"
        case .comic: return "photo.on.rectangle"
        case .audio: return "headphones"
        case .video: return "play.rectangle"
        case .adult: return "eye.slash"
        case .other: return "doc"
        }
    }
}

/// 书源规则集：字段与 legado 书源 JSON 的 ruleSearch / ruleExplore /
/// ruleBookInfo / ruleToc / ruleContent 完全对齐，未使用的字段留空。
///
/// 解码策略（对齐 GSON 的宽松语义）：
/// - 所有字段可选，缺失 / null 均解析为 nil，绝不因单个字段失败；
/// - 规则值在个别书源里可能是数字或布尔，统一强转为字符串。
struct SourceRuleSet: Codable, Equatable {
    // 搜索 / 发现（BookListRule）
    var bookList: String?
    var name: String?
    var author: String?
    var intro: String?
    var kind: String?
    var lastChapter: String?
    var bookUrl: String?
    var coverUrl: String?
    var wordCount: String?
    // 详情（BookInfoRule）
    var initRule: String?
    var tocUrl: String?
    var downloadUrls: String?
    // 目录（TocRule）
    var chapterList: String?
    var chapterName: String?
    var chapterUrl: String?
    var isVolume: String?
    var nextTocUrl: String?
    // 正文（ContentRule）
    var content: String?
    var nextContentUrl: String?
    var subContent: String?
    var title: String?
    /// 正文清洗正则（legado ruleContent.replaceRegex）：对抽出的内容做全文替换
    var replaceRegex: String?
    /// 后台 WebView 嗅探 JS（legado ruleContent.webJs）：非空时驱动 WebView 加载章节 URL 并执行 JS
    var webJs: String?
    /// 资源正则（legado ruleContent.sourceRegex）：配合章节 URL 的 webView 模式，
    /// 从 WebView 加载到的媒体资源中嗅探出可直接播放的直链（一般写 `.*\.(mp3|mp4).*`）
    var sourceRegex: String?

    /// initRule 的 JSON 键名为 "init"（避开关键字作为 CodingKey 用例）
    enum CodingKeys: String, CodingKey {
        case bookList, name, author, intro, kind, lastChapter, bookUrl, coverUrl, wordCount
        case initRule = "init", tocUrl, downloadUrls
        case chapterList, chapterName, chapterUrl, isVolume, nextTocUrl
        case content, nextContentUrl, subContent, title, replaceRegex, webJs, sourceRegex
    }

    init() {}

    /// 宽松解码：字段缺失 / null → nil；数字、布尔强转为字符串。
    /// 这样即使第三方工具导出的规则对象类型不纯，也不会整体导入失败。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bookList = Self.lenientString(c, .bookList)
        name = Self.lenientString(c, .name)
        author = Self.lenientString(c, .author)
        intro = Self.lenientString(c, .intro)
        kind = Self.lenientString(c, .kind)
        lastChapter = Self.lenientString(c, .lastChapter)
        bookUrl = Self.lenientString(c, .bookUrl)
        coverUrl = Self.lenientString(c, .coverUrl)
        wordCount = Self.lenientString(c, .wordCount)
        initRule = Self.lenientString(c, .initRule)
        tocUrl = Self.lenientString(c, .tocUrl)
        downloadUrls = Self.lenientString(c, .downloadUrls)
        chapterList = Self.lenientString(c, .chapterList)
        chapterName = Self.lenientString(c, .chapterName)
        chapterUrl = Self.lenientString(c, .chapterUrl)
        isVolume = Self.lenientString(c, .isVolume)
        nextTocUrl = Self.lenientString(c, .nextTocUrl)
        content = Self.lenientString(c, .content)
        nextContentUrl = Self.lenientString(c, .nextContentUrl)
        subContent = Self.lenientString(c, .subContent)
        title = Self.lenientString(c, .title)
        replaceRegex = Self.lenientString(c, .replaceRegex)
        webJs = Self.lenientString(c, .webJs)
        sourceRegex = Self.lenientString(c, .sourceRegex)
    }

    /// 依次尝试 String → Int → Double → Bool，覆盖书源 JSON 里个别非字符串规则值
    private static func lenientString(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> String? {
        if let s = try? c.decodeIfPresent(String.self, forKey: key) { return s }
        if let i = try? c.decodeIfPresent(Int.self, forKey: key) { return String(i) }
        if let d = try? c.decodeIfPresent(Double.self, forKey: key) { return String(d) }
        if let b = try? c.decodeIfPresent(Bool.self, forKey: key) { return String(b) }
        return nil
    }

    var isEmpty: Bool {
        [bookList, name, author, intro, kind, lastChapter, bookUrl, coverUrl, wordCount,
         initRule, tocUrl, downloadUrls, chapterList, chapterName, chapterUrl, isVolume,
         nextTocUrl, content, nextContentUrl, subContent, title, replaceRegex, webJs, sourceRegex]
            .allSatisfy { $0?.isEmpty ?? true }
    }
}

/// 书源实体：与 legado BookSource JSON 一一对应。
///
/// 解码策略（对齐 GSON 的宽松语义，这是修复「不是合法的书源 JSON」误报的关键）：
/// Swift 合成 Decodable **不会使用属性默认值**——非可选字段的键一旦缺失就整体抛
/// keyNotFound。legado 原生模型里 `bookSourceComment` 等字段可空，GSON 导出时直接
/// 省略该键，于是用户从阅读 App 导出的书源 JSON 普遍缺少这些键，导入必然失败。
/// 因此这里全部改为 `decodeIfPresent` + 默认值，并对类型做宽松强转。
struct BookSource: Codable, Identifiable, Equatable {
    var bookSourceUrl: String = ""

    /// 书源基准 URL（用于拼接相对路径）。bookSourceUrl 可能是相对路径或非法链接，
    /// 此处只做 best-effort 解析，失败则返回 nil（调用方需自行处理）。
    var bookSourceURL: URL? {
        URLSanitizer.sanitize(bookSourceUrl)
            ?? URL(string: bookSourceUrl)
    }

    /// 内置浏览器可打开的站点地址。
    /// 站点类书源（Xvideos / Jable / 香蕉视频）直接用 bookSourceUrl；
    /// 「资源采集」类书源把 bookSourceUrl 写成「资源采集19」这类名称，真实域名藏在
    /// bookSourceComment 的 JS 数组里（如 `http://feifei67.com`），需按域名粒度提取。
    /// 书源详情页 / 发现页 / 搜索结果的「进入网站」入口都从这里取。
    var siteURLs: [URL] {
        var out: [URL] = []
        var seen = Set<String>()
        func add(_ raw: String) {
            guard let u = URLSanitizer.sanitize(raw),
                  let host = u.host, host.contains(".") else { return }
            let key = host.lowercased() + (u.port.map { ":\($0)" } ?? "")
            guard seen.insert(key).inserted else { return }
            // 统一取站点根：comment 里的域名可能带 API 路径，直接打开没有可点的内容
            guard var comps = URLComponents(url: u, resolvingAgainstBaseURL: false) else {
                out.append(u)
                return
            }
            comps.path = ""
            comps.query = nil
            comps.fragment = nil
            out.append(comps.url ?? u)
        }
        add(bookSourceUrl)
        if out.isEmpty {
            let haystack = [bookSourceComment, searchUrl ?? "", exploreUrl ?? "", loginUrl ?? ""]
                .joined(separator: "\n")
            // 只匹配到域名部分，避免把 JS 拼接符 / 引号裹进 URL
            guard let rx = try? NSRegularExpression(
                pattern: #"https?://[A-Za-z0-9\-._]+(?::\d+)?"#) else { return out }
            let ns = haystack as NSString
            for m in rx.matches(in: haystack, range: NSRange(location: 0, length: ns.length)) {
                add(ns.substring(with: m.range))
                if out.count >= 12 { break }
            }
        }
        return out
    }

    var bookSourceName: String = ""
    var bookSourceGroup: String?
    var bookSourceType: BookSourceType = .text
    var bookSourceComment: String = ""
    var enabled: Bool = true
    var enabledExplore: Bool = true
    var header: String?
    var loginUrl: String?
    /// 书源级持久变量（对应 legado BaseSource.variable，source.getVariable/setVariable 读写）
    var variable: String?
    /// 登录信息键值表（source.getLoginInfoMap 读取，如「密钥」）
    var loginInfo: [String: String]?
    var jsLib: String?
    var concurrentRate: String?
    /// legado enabledCookieJar：自动保存响应 Cookie（缺省 nil 按 legado 默认视为开启）。
    /// 关闭时响应 Set-Cookie 不落盘，已保存的 Cookie（登录 / JS setCookie）仍随请求发送。
    var enabledCookieJar: Bool?
    var exploreUrl: String?
    /// 搜索地址（legado 书源 JSON 的 searchUrl，含 {{key}} 占位符）
    var searchUrl: String?
    var lastUpdateTime: Int64 = 0
    var ruleSearch: SourceRuleSet?
    var ruleBookInfo: SourceRuleSet?
    var ruleToc: SourceRuleSet?
    var ruleContent: SourceRuleSet?
    var ruleExplore: SourceRuleSet?

    var id: String { bookSourceUrl }

    var typeName: String {
        switch bookSourceType {
        case .text: return "文本"
        case .audio: return "音频"
        case .image: return "图片"
        case .file: return "文件"
        case .video: return "视频"
        }
    }

    /// 是否应进入视频播放器。
    /// 只看 bookSourceType==4 是不够的：真实流通的「在线视频网站」书源大量缺失该字段
    /// （导入后按默认 .text 处理），于是被丢进文本阅读器，m3u8 地址经内容清洗后当正文显示。
    /// 补三类强信号：正文规则写了 sourceRegex / webJs（仅音视频源才有）、
    /// 正文规则调用 `java.startBrowser` 或含 m3u8 字面量（影视源的标准播放写法）、
    /// 名称含影视关键词。书源详情仍可手动改类型，作为自动识别漏判时的兜底。
    ///
    /// v38 实证：shareBookSource.json 的 6 个影视源 bookSourceType 全为 0，名称仅含 📺，
    /// 播放地址由 `java.startBrowser(url,title)` 副作用传出，正文返回值是提示 HTML。
    /// 旧判据全部落空 → 永远停在文本阅读器，改播放层无效。
    ///
    /// v43 修正：BookReaderView.body 只要这里为 true 就整页切视频阅读器，漫画解析代码
    /// 根本不会执行。而漫画源常用 `webJs` 加载动态图页、也可能写 `sourceRegex`，
    /// 若无条件把它们当视频强信号，图片书源会被直接送进播放器。故先做漫画排除。
    var isVideoLike: Bool {
        // 用户手动指定的视频类型优先
        if bookSourceType == .video { return true }
        // 明确的非文本类型：图片 / 音频 / 文件都不该进视频播放器
        if bookSourceType == .image || bookSourceType == .audio
            || bookSourceType == .file { return false }
        let text = "\(bookSourceName) \(bookSourceGroup ?? "") \(bookSourceUrl)".lowercased()
        let comicHints = ["漫画", "画集", "本子", "图片", "comic", "manga",
                          "manhua", "cartoon", "📚"]
        if comicHints.contains(where: { text.contains($0) }) { return false }
        // v45：站点名不含「视频/影视」二字的影视站（「黄果剧场」「XX 剧吧」等）
        // 此前一律漏判。规则串里的播放写法比名称更可靠：只要搜索/正文规则出现
        // vod / m3u8 / mp4 / startBrowser 之类，就按视频源处理。
        let ruleText = [
            ruleContent?.content, ruleContent?.webJs, ruleContent?.sourceRegex,
            ruleSearch?.bookList, ruleSearch?.bookUrl, searchUrl, exploreUrl
        ].compactMap { $0?.lowercased() }.joined(separator: "\n")
        let playSignals = ["m3u8", "vod_play_url", "api.php/provide/vod",
                           "startbrowser", ".mp4", "vod/?ac=detail", "play_url"]
        if playSignals.contains(where: { ruleText.contains($0) }) { return true }
        // 明确的播放写法优先于下面所有弱信号
        if let content = ruleContent?.content?.lowercased(),
           content.contains("startbrowser") || content.contains("m3u8") {
            return true
        }
        // 正文规则在取图片（img@src / 图片后缀）不是视频源
        if let content = ruleContent?.content?.lowercased(),
           content.contains(".jpg") || content.contains(".jpeg")
            || content.contains(".png") || content.contains(".webp")
            || content.contains("img@") || content.contains("<img") {
            return false
        }
        if ruleContent?.sourceRegex?.isEmpty == false { return true }
        if ruleContent?.webJs?.isEmpty == false { return true }
        return Self.looksLikeMediaName(text)
    }

    /// 名称 / 分组 / 站点地址里是否带影视特征。搜索结果分类与「站点直达」排序共用，
    /// 避免「黄果剧场」「XX 剧吧」这类不含「视频」二字的站点被整条链路漏掉。
    static func looksLikeMediaName(_ raw: String) -> Bool {
        let t = raw.lowercased()
        let hints = ["视频", "影视", "电影", "剧集", "影院", "影音", "短剧",
                     "剧场", "剧吧", "追剧", "看剧", "片库", "影库",
                     "资源采集", "📺", "📽", "🎬", "m3u8", "video", "movie",
                     "vod", "drama", "cinema", "film", "series"]
        return hints.contains { t.contains($0) }
    }

    /// 是否为漫画 / 图片书源：正文只有 1 张图（长图、单页章节）时也应切图片页。
    var isComicLike: Bool {
        if bookSourceType == .image { return true }
        let text = "\(bookSourceName) \(bookSourceGroup ?? "")".lowercased()
        let hints = ["漫画", "画集", "本子", "图片", "comic", "manga",
                     "manhua", "cartoon"]
        return hints.contains { text.contains($0) }
    }

    // MARK: - 内容大类

    /// 名称 / 分组中出现即判为成人源的关键词（已统一小写）。
    /// 刻意保守：单字「黄」会误伤「黄果剧场」「黄金屋」「炎黄」等正常站点，只收「黄漫 / 黄书」等复合词；
    /// 「h」「av」「肉」之类过短的词同理不收。
    /// 「本子」同时也是漫画关键词，这里成人判定优先于漫画。
    static let adultNameHints: [String] = [
        "🔞", "18+", "18禁", "r18", "r-18", "nsfw", "hentai",
        "成人", "福利", "绅士", "本子", "里番",
        "黄漫", "黄书", "黄文", "黄片", "黄网"
    ]

    /// 书源说明（bookSourceComment）里只认强信号：说明常是长段文字，
    /// 可能出现「本源不含福利内容」「适合成人阅读习惯」之类表述，中文词误判风险高。
    static let adultCommentHints: [String] = ["🔞", "18+", "18禁", "r18", "nsfw", "hentai"]

    /// 名称 / 分组中出现即判为有声源的关键词（已统一小写）
    static let audioNameHints: [String] = ["有声", "听书", "广播剧", "audio"]

    /// 是否为成人内容书源（名称 / 分组 / 说明命中关键词）
    var isAdultLike: Bool {
        let nameText = "\(bookSourceName) \(bookSourceGroup ?? "")".lowercased()
        if Self.adultNameHints.contains(where: { nameText.contains($0) }) { return true }
        let comment = bookSourceComment.lowercased()
        return Self.adultCommentHints.contains { comment.contains($0) }
    }

    /// 书源内容大类。判定顺序（先命中先返回）：
    /// 1. 成人：`isAdultLike`（优先于其它所有类型，避免成人漫画 / 影视混入普通分类）；
    /// 2. 影视：`isVideoLike`；
    /// 3. 漫画：`isComicLike`；
    /// 4. 有声：bookSourceType == .audio，或名称 / 分组含 有声 / 听书 / 广播剧 / audio；
    /// 5. 小说：bookSourceType == .text（缺省值）；
    /// 6. 其他：文件源等其余情况。
    var contentCategory: BookSourceCategory {
        if isAdultLike { return .adult }
        if isVideoLike { return .video }
        if isComicLike { return .comic }
        if bookSourceType == .audio { return .audio }
        let nameText = "\(bookSourceName) \(bookSourceGroup ?? "")".lowercased()
        if Self.audioNameHints.contains(where: { nameText.contains($0) }) { return .audio }
        if bookSourceType == .text { return .novel }
        return .other
    }

    /// 书源地址规范化比较：导入时的首尾空白、末尾斜杠、大小写差异，
    /// 都会让 book.sourceId 与 bookSourceUrl 的精确相等判定失败（表现为「书源不存在」）。
    static func normalizedURL(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while t.hasSuffix("/") && t.count > 8 { t.removeLast() }
        return t
    }

    /// 是否具备发现能力（legado 语义）。
    /// exploreUrl 可以是多行 / `&&` 分隔的 `分类::地址`、JSON 数组 `[{title,url,style}]`，
    /// 或返回这两者之一的 `@js:` / `<js>` 脚本；分类地址再交给 AnalyzeUrl（{{page}} / <a,b> / ,{选项}）。
    /// 解析在 ExploreService 中进行，这里只要求「写了发现地址 + 有可用的书籍列表规则」：
    /// ruleExplore.bookList 为空时按 legado 退回 ruleSearch。
    /// （旧实现拒绝多行、{{}}、@js 与 `分类::url`，几乎过滤掉所有真实书源，审计 #24）
    var hasUsableExploreUrl: Bool {
        guard let raw = exploreUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return false }
        return hasExploreListRule
    }

    /// 发现用的书籍列表规则是否存在（ruleExplore.bookList，或退回 ruleSearch.bookList）
    var hasExploreListRule: Bool {
        let explore = ruleExplore?.bookList?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !explore.isEmpty { return true }
        let search = ruleSearch?.bookList?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !search.isEmpty
    }

    /// 是否具备搜索能力（搜索地址 + 搜索规则容器）。
    /// 占位符兼容两种：新格式 `{{key}}` 与遗留格式 `searchKey`
    /// （legado ImportOldData 会把 searchKey 替换为 {{key}}，说明存量书源
    /// 大量使用 searchKey，原生默认书源即是如此）。
    /// `@js:` / `<js>` 型 searchUrl 由 JS 通过 key 绑定自行构造地址，
    /// 不要求字面占位符（legado AnalyzeUrl 语义）。
    var supportsSearch: Bool {
        guard let raw = searchUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return false }
        // @js: / <js> / @@ 前缀的搜索地址走 JS 引擎，跳过 URL 格式与占位符校验
        let lower = raw.lowercased()
        if lower.hasPrefix("@js:") || lower.hasPrefix("<js>") || lower.hasPrefix("@@") {
            guard let list = ruleSearch?.bookList, !list.isEmpty else { return false }
            return true
        }
        // 中途出现的 `<js>` / `@js:`（如 `https://x/s?q=<js>…</js>`）同样由 AnalyzeUrl 求值
        let hasInlineJS = lower.contains("<js>") || lower.contains("@js:")
        // 关键词占位：`{{key}}` / `searchKey`，或 `{{…key…}}` 形式的 JS 模板
        // （如 `{{java.encodeURI(key)}}`、`{{key.replace(/ /g,'+')}}`——旧判定只认字面 {{key}}，这类源被整源跳过）
        let hasKeyTemplate = raw.range(of: #"\{\{[^}]*\bkey\b[^}]*\}\}"#, options: .regularExpression) != nil
        guard raw.contains("{{key}}") || raw.contains("searchKey") || hasKeyTemplate || hasInlineJS else { return false }
        // 地址部分（截掉 ,{"method":...} 选项后缀）。
        // 相对地址（无 scheme，如 /search?kw={{key}}、search.php?kw={{key}}）由 AnalyzeUrl 按书源地址绝对化，
        // 此处只拒绝含空白换行的明显非法串（多行规则等）。
        let address = raw.components(separatedBy: ",{").first ?? raw
        if !hasInlineJS, URLSanitizer.sanitize(address) == nil,
           address.contains("\n") || address.hasPrefix("{") {
            return false
        }
        guard let list = ruleSearch?.bookList, !list.isEmpty else { return false }
        return true
    }

    enum CodingKeys: String, CodingKey {
        case bookSourceUrl, bookSourceName, bookSourceGroup, bookSourceType
        case bookSourceComment, enabled, enabledExplore
        case header, loginUrl, variable, loginInfo, jsLib, concurrentRate, enabledCookieJar, exploreUrl, searchUrl, lastUpdateTime
        case ruleSearch, ruleBookInfo, ruleToc, ruleContent, ruleExplore
    }

    /// 宽松解码：缺失 / null → 默认值；类型不符 → 尽力强转，绝不整体失败。
    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bookSourceUrl = Self.lenientString(c, .bookSourceUrl) ?? ""
        bookSourceName = Self.lenientString(c, .bookSourceName) ?? ""
        bookSourceGroup = Self.lenientString(c, .bookSourceGroup)
        bookSourceType = Self.lenientSourceType(c)
        bookSourceComment = Self.lenientString(c, .bookSourceComment) ?? ""
        enabled = Self.lenientBool(c, .enabled, default: true)
        enabledExplore = Self.lenientBool(c, .enabledExplore, default: true)
        header = Self.lenientString(c, .header)
        loginUrl = Self.lenientString(c, .loginUrl)
        variable = Self.lenientString(c, .variable)
        loginInfo = Self.lenientStringMap(c, .loginInfo)
        jsLib = Self.lenientString(c, .jsLib)
        concurrentRate = Self.lenientString(c, .concurrentRate)
        if c.contains(.enabledCookieJar), (try? c.decodeNil(forKey: .enabledCookieJar)) == false {
            enabledCookieJar = Self.lenientBool(c, .enabledCookieJar, default: true)
        }
        exploreUrl = Self.lenientString(c, .exploreUrl)
        searchUrl = Self.lenientString(c, .searchUrl)
        lastUpdateTime = Self.lenientInt64(c, .lastUpdateTime)
        ruleSearch = Self.lenientRuleSet(c, .ruleSearch)
        ruleBookInfo = Self.lenientRuleSet(c, .ruleBookInfo)
        ruleToc = Self.lenientRuleSet(c, .ruleToc)
        ruleContent = Self.lenientRuleSet(c, .ruleContent)
        ruleExplore = Self.lenientRuleSet(c, .ruleExplore)
    }

    // MARK: - 宽松字段读取

    /// 规则对象宽松解码：对象直接解；部分导出工具（及 legado 旧版数据库导出）把规则对象写成 JSON 字符串
    /// `"ruleSearch": "{\"bookList\":…}"`，按字符串再解一次；空串 / 空数组视为未设置
    ///（参考小浣熊 0.1.27 decodeFlexible 修复）
    private static func lenientRuleSet(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> SourceRuleSet? {
        if let rules = try? c.decodeIfPresent(SourceRuleSet.self, forKey: key) { return rules }
        if let text = try? c.decodeIfPresent(String.self, forKey: key) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8) else { return nil }
            return try? JSONDecoder().decode(SourceRuleSet.self, from: data)
        }
        return nil
    }

    private static func lenientString(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> String? {
        if let s = try? c.decodeIfPresent(String.self, forKey: key) { return s }
        if let i = try? c.decodeIfPresent(Int.self, forKey: key) { return String(i) }
        if let d = try? c.decodeIfPresent(Double.self, forKey: key) { return String(d) }
        if let b = try? c.decodeIfPresent(Bool.self, forKey: key) { return String(b) }
        return nil
    }

    private static func lenientBool(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys, default def: Bool) -> Bool {
        if let b = try? c.decodeIfPresent(Bool.self, forKey: key) { return b }
        if let i = try? c.decodeIfPresent(Int.self, forKey: key) { return i != 0 }
        if let s = try? c.decodeIfPresent(String.self, forKey: key) {
            switch s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes", "on": return true
            case "false", "0", "no", "off", "": return false
            default: return def
            }
        }
        return def
    }

    private static func lenientInt64(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> Int64 {
        if let i = try? c.decodeIfPresent(Int64.self, forKey: key) { return i }
        if let i = try? c.decodeIfPresent(Int.self, forKey: key) { return Int64(i) }
        if let d = try? c.decodeIfPresent(Double.self, forKey: key) { return Int64(d) }
        if let s = try? c.decodeIfPresent(String.self, forKey: key) {
            return Int64(s.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        }
        return 0
    }

    /// 宽松字符串字典解码：仅接受全字符串值（loginInfo 的键值均为字符串，如「密钥」）；
    /// 结构不符整体忽略，不影响书源导入
    private static func lenientStringMap(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> [String: String]? {
        guard let raw = try? c.decodeIfPresent([String: String].self, forKey: key), !raw.isEmpty else {
            return nil
        }
        return raw
    }

    private static func lenientSourceType(_ c: KeyedDecodingContainer<CodingKeys>) -> BookSourceType {
        if let i = try? c.decodeIfPresent(Int.self, forKey: .bookSourceType) {
            return BookSourceType(rawValue: i) ?? .text
        }
        if let s = try? c.decodeIfPresent(String.self, forKey: .bookSourceType) {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if let i = Int(t), let type = BookSourceType(rawValue: i) { return type }
            switch t.lowercased() {
            case "视频", "video": return .video
            case "音频", "audio": return .audio
            case "图片", "漫画", "image": return .image
            case "文件", "file": return .file
            default: return .text
            }
        }
        return .text
    }

    // MARK: - 导入解析

    /// 支持单对象、数组两种 legado 书源 JSON 形式。
    /// 解析失败时抛出带真实原因的错误（不再笼统报「不是合法的书源 JSON」）。
    static func decode(from text: String) throws -> [BookSource] {
        let cleaned = Self.stripBOM(text)
        guard !cleaned.isEmpty else {
            throw RuleError.invalidSource("输入内容为空")
        }
        let data = Data(cleaned.utf8)
        let decoder = JSONDecoder()

        let looksLikeArray = cleaned.hasPrefix("[")
        var objectError: Error?
        var arrayError: Error?

        do {
            return [try decoder.decode(BookSource.self, from: data)]
        } catch {
            objectError = error
        }
        do {
            return try decoder.decode([BookSource].self, from: data)
        } catch {
            arrayError = error
        }
        let primary = looksLikeArray ? (arrayError ?? objectError) : (objectError ?? arrayError)
        throw RuleError.invalidSource("书源 JSON 解析失败：\(Self.describe(primary))")
    }

    /// 提取 `{"sourceUrls": [...]}` 包装中的书源链接列表（legado 用 JsonPath 支持的形式）。
    /// 返回 nil 表示不是该包装格式，按普通书源 JSON 处理。
    static func extractSourceUrls(from text: String) -> [String]? {
        let cleaned = Self.stripBOM(text)
        guard cleaned.hasPrefix("{") else { return nil }
        guard let data = cleaned.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any],
              let urls = dict["sourceUrls"] as? [String],
              !urls.isEmpty else { return nil }
        return urls
    }

    /// 去除 UTF-8 BOM 并修剪首尾空白（粘贴 / 抓取的内容都可能带 BOM）
    static func stripBOM(_ text: String) -> String {
        var s = text
        if s.hasPrefix("\u{FEFF}") { s.removeFirst() }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 把 DecodingError 翻译成用户可操作的中文提示
    private static func describe(_ error: Error?) -> String {
        guard let error else { return "格式无法识别" }
        guard let dec = error as? DecodingError else {
            return error.localizedDescription
        }
        switch dec {
        case .keyNotFound(let key, _):
            return "缺少字段 \"\(key.stringValue)\""
        case .typeMismatch(let type, let context):
            let path = context.codingPath.map { $0.stringValue }.joined(separator: ".")
            return "字段 \"\(path)\" 类型应为 \(type)"
        case .valueNotFound(let type, let context):
            let path = context.codingPath.map { $0.stringValue }.joined(separator: ".")
            return "字段 \"\(path)\" 的 \(type) 值为空"
        case .dataCorrupted(let context):
            return "JSON 结构损坏（\(context.debugDescription)）"
        @unknown default:
            return error.localizedDescription
        }
    }
}
