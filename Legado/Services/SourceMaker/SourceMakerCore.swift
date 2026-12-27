import Foundation

// MARK: - 制作书源：启发式核心（纯 Foundation，可在 swiftc 逻辑测试中运行）
//
// 用户输入任意小说站网址 → 找搜索入口 → 用样例书名搜索 → 推断 bookList / 字段规则 →
// 进详情页推断书籍信息 / 目录地址 → 推断目录规则 → 进首章推断正文规则。
// 每一阶段打分并给出失败原因；规则一律用 legado 默认（JSoup）语法输出，
// Android legado 与本 App 都能直接导入。
//
// 设计上按「内容类型」可扩展（见 SMContentKind）：搜索 / 列表 / 详情 / 目录阶段共用，
// 只有最后的「内容」阶段按类型分派：text 推断正文规则；audio / video 先按选集规则找播放列表，
// 再做媒体直链探测（SourceMakerMedia.swift）。

// MARK: 类型

/// 生成的书源类型（对应 legado bookSourceType：0 文本、1 音频；本 App 另用 4 表示视频）
enum SMContentKind: String, CaseIterable, Sendable {
    /// 正文：最密文本块 + 去广告 + 正文翻页
    case text
    /// 有声书源（bookSourceType 1）：选集 + 媒体直链探测（.mp3/.m4a/.aac/.m3u8），静态不得则播放时嗅探
    case audio
    /// 视频书源（legado-E bookSourceType 4）：选集（多线路取第一组）+ 媒体直链探测（.m3u8/.mp4，苹果CMS 解码）
    case video

    var title: String {
        switch self {
        case .text: return "小说"
        case .audio: return "有声"
        case .video: return "视频"
        }
    }

    /// 各类型默认样例名（站内能搜到的热门作品）
    var defaultSampleName: String {
        switch self {
        case .text: return "斗罗大陆"
        case .audio: return "鬼吹灯"
        case .video: return "庆余年"
        }
    }

    var legadoType: Int {
        switch self {
        case .text: return 0
        case .audio: return 1
        case .video: return 4
        }
    }
}

enum SMStageKind: String, CaseIterable, Sendable {
    case search, bookInfo, toc, content

    var title: String {
        switch self {
        case .search: return "搜索"
        case .bookInfo: return "详情"
        case .toc: return "目录"
        case .content: return "正文"
        }
    }

    /// 音频 / 视频书源的「内容」阶段显示为「媒体」，目录显示为「选集」
    func title(for kind: SMContentKind) -> String {
        guard kind != .text else { return title }
        switch self {
        case .toc: return "选集"
        case .content: return "媒体"
        default: return title
        }
    }
}

/// 一次抓取请求。`rule` 是 legado 地址规则（可带 `,{选项}` 与 `{{key}}`），
/// 由抓取方用自己的 AnalyzeUrl 解析——这样生成的 searchUrl 在抓取时就被真实验证了。
struct SMPageRequest: Sendable {
    var rule: String
    var key: String?
    var baseUrl: String
    var forceWebView: Bool = false
}

struct SMPage: Sendable {
    var html: String = ""
    var url: String = ""
    var error: String?
    var viaWebView = false
}

protocol SMFetcher: Sendable {
    func fetch(_ request: SMPageRequest) async -> SMPage
}

struct SMStageReport: Sendable {
    var kind: SMStageKind
    var ok: Bool
    var score: Double
    var message: String
    var samples: [String] = []
    var pageURL: String = ""
}

struct SMSearchItem: Sendable, Equatable {
    var name = ""
    var author = ""
    var bookUrl = ""
    var coverUrl = ""
    var intro = ""
    var lastChapter = ""
    var kind = ""
}

struct SMChapter: Sendable, Equatable {
    var title: String
    var url: String
}

/// 管线产出（规则用 [legado 字段名: 规则] 表示，App 侧映射到 SourceRuleSet）
struct SMGeneratedSource: Sendable {
    var kind: SMContentKind = .text
    var siteURL = ""
    var siteName = ""
    var searchUrl = ""
    var ruleSearch: [String: String] = [:]
    var ruleBookInfo: [String: String] = [:]
    var ruleToc: [String: String] = [:]
    var ruleContent: [String: String] = [:]
    var stages: [SMStageReport] = []
    /// 如实说明的问题（需登录 / 验证码 / JS 接口搜索 …）
    var notes: [String] = []
    /// 各阶段抓到的页面（AI 辅助、重新校验用）
    var pages: [String: SMPage] = [:]
    var sampleBookUrl = ""
    var sampleChapterUrl = ""

    var confidence: Double {
        let weights: [SMStageKind: Double] = [.search: 0.35, .bookInfo: 0.1, .toc: 0.3, .content: 0.25]
        var s = 0.0
        for st in stages { s += (weights[st.kind] ?? 0) * st.score }
        return min(1, s)
    }

    func stage(_ k: SMStageKind) -> SMStageReport? { stages.first { $0.kind == k } }
    var failedStages: [SMStageKind] { SMStageKind.allCases.filter { stage($0)?.ok != true } }
}

// MARK: 分析结果

struct SMSearchAnalysis {
    var rules: [String: String]
    var items: [SMSearchItem]
    var score: Double
}

struct SMInfoAnalysis {
    var rules: [String: String]
    var values: [String: String]
}

struct SMTocAnalysis {
    var rules: [String: String]
    var chapters: [SMChapter]
    var score: Double
    var note: String?
}

struct SMContentAnalysis {
    var rules: [String: String]
    var text: String
    var score: Double
}

// MARK: - 启发式

enum SourceMakerCore {

    static let defaultSampleName = "斗罗大陆"

    // MARK: 工具

    static func norm(_ s: String) -> String {
        s.lowercased().unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) && $0 != "\u{00A0}" && $0 != "\u{3000}" }
            .map(String.init).joined()
    }

    static func matches(_ s: String, _ pattern: String) -> Bool {
        s.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func resolve(_ href: String, base: String) -> String {
        let h = href.trimmingCharacters(in: .whitespacesAndNewlines)
        if h.isEmpty { return "" }
        if let b = URL(string: base) {
            if let u = URL(string: h, relativeTo: b) { return u.absoluteString }
            if let enc = h.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed),
               let u = URL(string: enc, relativeTo: b) { return u.absoluteString }
        }
        return h
    }

    static func siteRoot(_ url: String) -> String {
        guard let u = URL(string: url), let scheme = u.scheme, let host = u.host else { return url }
        return "\(scheme)://\(host)" + (u.port.map { ":\($0)" } ?? "")
    }

    /// 链接「形状」：路径数字段归一（/12_345/678.html → /0_0/0.html），用于判断同类链接
    static func shape(_ href: String) -> String {
        var path = href
        if let u = URL(string: href) {
            path = u.path + (u.query.map { "?" + $0.replacingOccurrences(of: "=[^&]*", with: "=", options: .regularExpression) } ?? "")
        }
        return path.replacingOccurrences(of: "[0-9]+", with: "0", options: .regularExpression)
            .replacingOccurrences(of: "[a-z]{12,}", with: "x", options: .regularExpression)
    }

    static func isUsableHref(_ href: String) -> Bool {
        let h = href.trimmingCharacters(in: .whitespaces).lowercased()
        return !h.isEmpty && !h.hasPrefix("javascript") && h != "#" && !h.hasPrefix("#") && !h.hasPrefix("mailto:")
    }

    static let chapterPattern = "^\\s*(第\\s*[0-9零〇一二两三四五六七八九十百千万]+\\s*[章节回卷集部篇话]|[0-9]{1,5}\\s*[\\.、:：\\-_ ]|chapter\\s*[0-9]|序章|序言|楔子|引子|前言|番外|尾声|后记|终章|完本感言)"

    static func isChapterLike(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count >= 2 && t.count <= 80 && matches(t, chapterPattern)
    }

    // MARK: 选择器生成

    /// 整页范围内唯一定位某元素的规则段（不含抽取器）
    static func uniqueSelector(_ e: SMNode, doc: SMNode) -> String? {
        if !e.id.isEmpty, !e.id.contains(" "), doc.descendants().filter({ $0.id == e.id }).count == 1 {
            return "id.\(e.id)"
        }
        for c in e.classes where doc.descendants(class: c).count == 1 {
            return "class.\(c)"
        }
        return nil
    }

    /// 文档内定位元素：自身唯一 → 唯一祖先 + 相对路径 → 整页 tag 索引
    static func docSelector(_ e: SMNode, doc: SMNode) -> String {
        if let s = uniqueSelector(e, doc: doc) { return s }
        for anc in e.ancestors.prefix(6) {
            if let s = uniqueSelector(anc, doc: doc) {
                return s + "@" + relSelector(item: anc, target: e)
            }
        }
        let list = doc.scope().filter { $0.tag == e.tag }
        let i = list.firstIndex { $0 === e } ?? 0
        return "tag.\(e.tag).\(i)"
    }

    /// 条目内相对定位（空串 = 条目自身）
    static func relSelector(item: SMNode, target: SMNode) -> String {
        if target === item { return "" }
        for c in target.classes {
            let l = item.scope().filter { $0.classes.contains(c) }
            if l.first === target { return l.count == 1 ? "class.\(c)" : "class.\(c).0" }
        }
        let l = item.scope().filter { $0.tag == target.tag }
        let i = l.firstIndex { $0 === target } ?? 0
        return "tag.\(target.tag).\(i)"
    }

    static func field(_ sel: String, _ extractor: String) -> String {
        sel.isEmpty ? extractor : sel + "@" + extractor
    }

    /// 列表规则：共有 class 恰好圈中全部条目 → `class.X`；否则 唯一容器 + `tag.T`（必要时加索引）
    static func listRule(items: [SMNode], container: SMNode, doc: SMNode) -> String {
        guard let first = items.first else { return "" }
        let itemSet = Set(items.map { ObjectIdentifier($0) })
        for c in first.classes where items.allSatisfy({ $0.classes.contains(c) }) {
            let all = doc.descendants(class: c)
            if all.count == items.count, Set(all.map { ObjectIdentifier($0) }) == itemSet {
                return "class.\(c)"
            }
        }
        var x: SMNode? = container
        var hops = 0
        while let cur = x, cur.tag != "#root", hops < 5 {
            let base: String? = cur === container ? nil : nil
            _ = base
            if let sel = uniqueSelector(cur, doc: doc) {
                return sel + "@" + indexed(tag: first.tag, items: items, scope: cur)
            }
            x = cur.parent
            hops += 1
        }
        // 无唯一容器：容器按整页 tag 索引定位
        let sel = docSelector(container, doc: doc)
        return sel + "@" + indexed(tag: first.tag, items: items, scope: container)
    }

    static func indexed(tag: String, items: [SMNode], scope: SMNode) -> String {
        let all = scope.scope().filter { $0.tag == tag }
        let pos = items.compactMap { it in all.firstIndex { $0 === it } }
        if pos.count == all.count { return "tag.\(tag)" }
        let excluded = (0..<all.count).filter { !pos.contains($0) }
        if let k = pos.first, pos == Array(k..<all.count) {
            return k == 1 ? "tag.\(tag)!0" : "tag.\(tag)[\(k):]"
        }
        if excluded.count <= 4 {
            // 排除的是末尾几个（「全选 / 复制」之类的尾行）时用负索引，列表长度变化也不错位
            let n = all.count
            let tailOnly = excluded.allSatisfy { $0 >= n - 4 && $0 > n / 2 }
            if tailOnly && excluded.count == 1 { return "tag.\(tag)!\(excluded[0] - n)" }
            return "tag.\(tag)[!" + excluded.map { String(tailOnly ? $0 - n : $0) }.joined(separator: ",") + "]"
        }
        return "tag.\(tag)"
    }

    // MARK: 拦截识别

    /// 识别需要人工介入的页面（Cloudflare / 验证码 / 登录 / 纯 JS 外壳）
    static func detectBlock(_ html: String) -> String? {
        let lower = html.lowercased()
        if lower.contains("cf-browser-verification") || lower.contains("cf_chl_opt") || lower.contains("challenge-platform")
            || lower.contains("<title>just a moment") || lower.contains("attention required! | cloudflare") {
            return "站点开启了 Cloudflare 人机验证，自动抓取被拦截。可先在「原网页」里通过验证再重试，或手写带 webView 的书源。"
        }
        let doc = SMHTML.parse(html)
        let text = doc.textContent
        if text.count < 1500 {
            if lower.contains("geetest") || lower.contains("hcaptcha") || lower.contains("g-recaptcha")
                || (text.contains("验证码") && lower.contains("<input")) {
                return "站点要求输入验证码 / 人机验证，无法自动生成。"
            }
            if !doc.descendants(tag: "input").filter({ $0.attr("type").lowercased() == "password" }).isEmpty
                && (text.contains("登录") || text.contains("登陆")) {
                return "站点需要登录后才能访问该页面，自动生成的书源无法携带登录状态（需手写 loginUrl）。"
            }
        }
        if text.count < 120 && doc.descendants(tag: "script").count >= 2 && doc.descendants(tag: "a").count < 3 {
            return "页面几乎没有可见内容，内容由 JS 动态渲染。"
        }
        return nil
    }

    // MARK: ① 搜索入口

    struct SearchCandidate: Equatable {
        var rule: String
        var label: String
    }

    static let keyNames = "^(q|s|k|kw|key|keys|keyword|keywords|searchkey|searchword|search_key|wd|word|query|search|name|bookname|articlename|book|title|searchtext|so|sokey)$"

    static func searchCandidates(homeHTML: String, homeURL: String) -> [SearchCandidate] {
        let doc = SMHTML.parse(homeHTML)
        let root = siteRoot(homeURL)
        let pageCharset = SMHTML.metaCharset(homeHTML) ?? "utf-8"
        var out: [SearchCandidate] = []

        func relative(_ abs: String) -> String {
            if abs.hasPrefix(root) {
                let r = String(abs.dropFirst(root.count))
                return r.isEmpty ? "/" : r
            }
            return abs
        }

        var forms = doc.descendants(tag: "form")
        // 有关键词输入框的表单优先；登录表单（含密码框）排除
        forms = forms.filter { f in
            !f.descendants(tag: "input").contains { $0.attr("type").lowercased() == "password" }
        }
        var scored: [(Int, SearchCandidate)] = []
        for f in forms {
            let inputs = f.descendants().filter { $0.tag == "input" || $0.tag == "select" }
            let textInputs = inputs.filter { e in
                guard e.tag == "input" else { return false }
                let t = e.attr("type").lowercased()
                return (t.isEmpty || t == "text" || t == "search") && !e.attr("name").isEmpty
            }
            guard !textInputs.isEmpty else { continue }
            let keyInput = textInputs.first { matches($0.attr("name"), keyNames) || $0.attr("type").lowercased() == "search" }
                ?? textInputs.first { matches($0.attr("placeholder"), "搜|书名|作者|关键") }
                ?? textInputs[0]
            var params: [String] = []
            for e in inputs {
                let name = e.attr("name")
                guard !name.isEmpty else { continue }
                if e === keyInput { params.append("\(name)={{key}}"); continue }
                if e.tag == "select" {
                    let opts = e.descendants(tag: "option")
                    let sel = opts.first { $0.attrs["selected"] != nil } ?? opts.first
                    if let sel { params.append("\(name)=\(sel.attrs["value"] ?? sel.textContent)") }
                    continue
                }
                let t = e.attr("type").lowercased()
                if t == "hidden" || ((t == "radio" || t == "checkbox") && e.attrs["checked"] != nil) {
                    params.append("\(name)=\(e.attr("value"))")
                }
            }
            let actionRaw = f.attr("action").trimmingCharacters(in: .whitespaces)
            let actionAbs = resolve(actionRaw.isEmpty || actionRaw.lowercased().hasPrefix("javascript") ? homeURL : actionRaw, base: homeURL)
            let method = f.attr("method").lowercased() == "post" ? "POST" : "GET"
            var charset = f.attr("accept-charset").lowercased()
            if charset.isEmpty { charset = pageCharset }
            let gbk = charset.contains("gb")
            var rule: String
            if method == "GET" {
                let sep = actionAbs.contains("?") ? "&" : "?"
                rule = relative(actionAbs) + sep + params.joined(separator: "&")
                if gbk { rule += ",{\"charset\":\"gbk\"}" }
            } else {
                rule = relative(actionAbs) + ",{\"method\":\"POST\",\"body\":\"" + params.joined(separator: "&") + "\""
                rule += gbk ? ",\"charset\":\"gbk\"}" : "}"
            }
            var score = 0
            if matches(keyInput.attr("name"), keyNames) { score += 2 }
            if matches(actionAbs, "search|so|find|query") { score += 2 }
            if matches(f.attr("id") + f.attr("class") + f.attr("name"), "search|so") { score += 1 }
            scored.append((score, SearchCandidate(rule: rule, label: "表单 \(method) \(relative(actionAbs))")))
        }
        for (_, c) in scored.sorted(by: { $0.0 > $1.0 }) where !out.contains(c) { out.append(c) }

        let gbkSuffix = pageCharset.contains("gb") ? ",{\"charset\":\"gbk\"}" : ""
        let patterns: [(String, String)] = [
            ("/search.php?keyword={{key}}" + gbkSuffix, "常见 /search.php?keyword="),
            ("/search.php?q={{key}}" + gbkSuffix, "常见 /search.php?q="),
            ("/search?q={{key}}" + gbkSuffix, "常见 /search?q="),
            ("/search?keyword={{key}}" + gbkSuffix, "常见 /search?keyword="),
            ("/modules/article/search.php?searchkey={{key}}" + gbkSuffix, "杰奇 CMS search.php"),
            ("/modules/article/search.php,{\"method\":\"POST\",\"body\":\"searchkey={{key}}&searchtype=articlename\"" + (pageCharset.contains("gb") ? ",\"charset\":\"gbk\"}" : "}"), "杰奇 CMS POST"),
            ("/s.php?q={{key}}" + gbkSuffix, "常见 /s.php?q="),
            ("/s?q={{key}}" + gbkSuffix, "常见 /s?q="),
        ]
        for (r, l) in patterns {
            let c = SearchCandidate(rule: r, label: l)
            if !out.contains(where: { $0.rule == r }) { out.append(c) }
        }
        return out
    }

    // MARK: ② 搜索结果

    private static let rowTags: Set<String> = ["li", "tr", "dl", "div", "article", "section", "dd", "a", "tbody", "table", "ul"]

    static func analyzeSearch(html: String, pageURL: String, keyword: String, knownAuthor: String? = nil) -> SMSearchAnalysis? {
        let doc = SMHTML.parse(html)
        let kw = norm(keyword)
        guard !kw.isEmpty else { return nil }
        let anchors = doc.descendants(tag: "a").filter { a in
            isUsableHref(a.attr("href")) && (norm(a.textContent).contains(kw) || norm(a.attr("title")).contains(kw))
                && a.textContent.count < 200
        }
        guard !anchors.isEmpty else { return nil }

        // 对每个命中链接，沿祖先找「重复单元」：同标签兄弟中含同形链接的最多者
        var best: (anchor: SMNode, item: SMNode, siblings: [SMNode], count: Int, rank: Int)?
        for a in anchors {
            let sh = shape(resolve(a.attr("href"), base: pageURL))
            var level: SMNode? = a
            var depth = 0
            while let e = level, let p = e.parent, p.tag != "#root", e.tag != "body", depth < 8 {
                let sibs = p.elementChildren.filter { $0.tag == e.tag }
                let same = sibs.filter { s in
                    s.scope().contains { $0.tag == "a" && shape(resolve($0.attr("href"), base: pageURL)) == sh }
                }
                // 同一条目的两部分（封面链接 + 标题链接指向同一本书，如苹果CMS 的 .thumb / .detail）不算重复单元
                let firstHrefs = same.compactMap { s in
                    s.scope().first { $0.tag == "a" && shape(resolve($0.attr("href"), base: pageURL)) == sh }
                        .map { resolve($0.attr("href"), base: pageURL) }
                }
                if same.count >= 2, Set(firstHrefs).count < same.count {
                    level = p
                    depth += 1
                    continue
                }
                let rowish = rowTags.contains(e.tag) ? 1 : 0
                let rank = same.count * 4 + rowish * 2 - depth
                // 同数量时取更低层；单条结果时要求是「行」类元素
                if same.count >= 2 || (rowish == 1 && same.count >= 1) {
                    if best == nil || same.count > best!.count || (same.count == best!.count && rank > best!.rank && best!.anchor !== a) {
                        best = (a, e, same, same.count, rank)
                    }
                    if same.count >= 2 { break }
                }
                level = p
                depth += 1
            }
        }
        guard let pick = best else { return nil }
        let items = pick.siblings
        guard let container = pick.item.parent else { return nil }
        // 参照条目：书名与样例完全一致的那条优先（作者等字段按它定位）
        let item = items.first { it in
            it.scope().contains { $0.tag == "a" && norm($0.textContent) == kw }
        } ?? pick.item
        var rules: [String: String] = [:]
        rules["bookList"] = listRule(items: items, container: container, doc: doc)

        // 书名：条目内包含关键词的最深元素
        let nameCands = item.scope().filter { norm($0.textContent).contains(kw) }
        // 文本同长时取更深的元素（span>a 取 a）
        let nameEl = nameCands.min { ($0.textContent.count, -$0.order) < ($1.textContent.count, -$1.order) } ?? pick.anchor
        rules["name"] = field(relSelector(item: item, target: nameEl), "text")

        // 书链接：书名元素本身 / 祖先 / 后代中的 <a>
        var linkEl: SMNode? = nameEl.tag == "a" ? nameEl : nil
        if linkEl == nil {
            var p = nameEl.parent
            while let x = p, x !== item.parent {
                if x.tag == "a" { linkEl = x; break }
                if x === item { break }
                p = x.parent
            }
        }
        if linkEl == nil { linkEl = nameEl.descendants(tag: "a").first }
        if linkEl == nil { linkEl = pick.anchor }
        let bookLink = linkEl!
        rules["bookUrl"] = field(relSelector(item: item, target: bookLink), "href")

        let others = item.scope().filter { $0 !== nameEl && !$0.isAncestor(of: nameEl) && !nameEl.isAncestor(of: $0) }

        // 作者
        if let author = knownAuthor?.trimmingCharacters(in: .whitespacesAndNewlines), !author.isEmpty,
           let el = others.filter({ $0.textContent.contains(author) && $0.textContent.count <= author.count + 16 })
            .min(by: { ($0.textContent.count, $0.classes.isEmpty ? 1 : 0) < ($1.textContent.count, $1.classes.isEmpty ? 1 : 0) }) {
            rules["author"] = field(relSelector(item: item, target: el), "text") + cleanupRegex(text: el.textContent, value: author)
        } else if let el = others.first(where: { matches($0.attr("class") + " " + $0.id + " " + $0.attr("itemprop"), "author|zuozhe") }) {
            rules["author"] = field(relSelector(item: item, target: el), "text") + (el.textContent.contains("作者") ? "##^.*?者[：:]\\s*" : "")
        } else if let el = others.filter({ matches($0.ownText, "作\\s*者") && $0.textContent.count < 40 }).first {
            rules["author"] = field(relSelector(item: item, target: el), "text") + "##^.*?者[：:]\\s*|\\s+.*$"
        }

        // 封面
        if let img = item.scope().first(where: { $0.tag == "img" }) {
            let attr = !img.attr("data-original").isEmpty ? "data-original"
                : !img.attr("data-src").isEmpty ? "data-src"
                : !img.attr("_src").isEmpty ? "_src" : "src"
            rules["coverUrl"] = field(relSelector(item: item, target: img), attr)
        }

        // 最新章节
        if let el = others.first(where: { $0.tag == "a" && $0 !== bookLink && isChapterLike($0.textContent) })
            ?? others.first(where: { matches($0.attr("class"), "chapter|update|last|newest|zj|new") && $0.textContent.count < 80 && !$0.textContent.isEmpty }) {
            rules["lastChapter"] = field(relSelector(item: item, target: el), "text")
        }

        // 简介
        if let el = others.first(where: { matches($0.attr("class") + " " + $0.id, "intro|desc|summary|review|brief|jj|abstract") }) {
            rules["intro"] = field(relSelector(item: item, target: el), "text")
        } else if let el = others.filter({ $0.elementChildren.isEmpty && $0.textContent.count >= 30 })
            .max(by: { $0.textContent.count < $1.textContent.count }) {
            rules["intro"] = field(relSelector(item: item, target: el), "text")
        }

        // 分类 / 字数
        if let el = others.first(where: { matches($0.attr("class"), "kind|cate|sort|genre|type") && $0.textContent.count <= 12 && !$0.textContent.isEmpty }) {
            rules["kind"] = field(relSelector(item: item, target: el), "text")
        }
        if let el = others.first(where: { $0.elementChildren.isEmpty && matches($0.textContent, "^\\s*[0-9]+(\\.[0-9]+)?\\s*[万千]?字\\s*$") }) {
            rules["wordCount"] = field(relSelector(item: item, target: el), "text")
        }

        // 用规则回放每个条目，丢掉覆盖率过低的可选字段
        var listed = SMRuleEval.elements(rules["bookList"]!, root: doc)
        if listed.isEmpty { listed = items }
        for key in ["author", "coverUrl", "lastChapter", "intro", "kind", "wordCount"] {
            guard let r = rules[key] else { continue }
            let hit = listed.filter { !SMRuleEval.string(r, root: $0).isEmpty }.count
            if listed.count > 1 && Double(hit) / Double(listed.count) < 0.5 { rules[key] = nil }
        }
        let out = replaySearch(listed: listed, rules: rules, pageURL: pageURL)
        guard !out.isEmpty else { return nil }
        let hasExact = out.contains { norm($0.name) == kw } || out.contains { norm($0.name).contains(kw) }
        var score = hasExact ? 0.7 : 0.4
        if rules["author"] != nil { score += 0.15 }
        if out.count >= 2 || rules["coverUrl"] != nil || rules["lastChapter"] != nil { score += 0.15 }
        return SMSearchAnalysis(rules: rules, items: out, score: min(1, score))
    }

    /// 按规则回放搜索结果（自检 / AI 建议校验共用）
    static func replaySearch(listed: [SMNode], rules: [String: String], pageURL: String) -> [SMSearchItem] {
        var out: [SMSearchItem] = []
        func first(_ key: String, _ el: SMNode) -> String {
            guard let r = rules[key], !r.isEmpty else { return "" }
            return SMRuleEval.strings(r, root: el).first ?? ""
        }
        for el in listed {
            var it = SMSearchItem()
            it.name = first("name", el)
            it.bookUrl = resolve(first("bookUrl", el), base: pageURL)
            it.author = first("author", el)
            it.coverUrl = resolve(first("coverUrl", el), base: pageURL)
            it.intro = first("intro", el)
            it.lastChapter = first("lastChapter", el)
            it.kind = first("kind", el)
            if !it.name.isEmpty && !first("bookUrl", el).isEmpty { out.append(it) }
        }
        return out
    }

    /// 用给定规则（如 AI 建议）分析搜索页；结果须含样例书名才算通过
    static func searchWithRules(html: String, pageURL: String, keyword: String, rules: [String: String]) -> SMSearchAnalysis? {
        guard let list = rules["bookList"], !list.isEmpty, rules["name"] != nil, rules["bookUrl"] != nil else { return nil }
        let doc = SMHTML.parse(html)
        let items = replaySearch(listed: SMRuleEval.elements(list, root: doc), rules: rules, pageURL: pageURL)
        let kw = norm(keyword)
        guard items.contains(where: { norm($0.name).contains(kw) }) else { return nil }
        return SMSearchAnalysis(rules: rules, items: items, score: 0.7)
    }

    /// 用给定规则分析目录页（≥3 章才算通过）
    static func tocWithRules(html: String, pageURL: String, rules: [String: String]) -> SMTocAnalysis? {
        guard var list = rules["chapterList"], !list.isEmpty else { return nil }
        let reverse = list.hasPrefix("-")
        if reverse || list.hasPrefix("+") { list.removeFirst() }
        let doc = SMHTML.parse(html)
        var chapters = SMRuleEval.elements(list, root: doc).map { el in
            SMChapter(title: SMRuleEval.string(rules["chapterName"] ?? "text", root: el),
                      url: resolve(SMRuleEval.strings(rules["chapterUrl"] ?? "href", root: el).first ?? "", base: pageURL))
        }.filter { !$0.title.isEmpty && !$0.url.isEmpty }
        if reverse { chapters.reverse() }
        guard chapters.count >= 3 else { return nil }
        return SMTocAnalysis(rules: rules, chapters: chapters, score: chapters.count >= 10 ? 0.8 : 0.5, note: nil)
    }

    /// 用给定规则分析正文页（≥100 字才算通过）
    static func contentWithRules(html: String, rules: [String: String]) -> SMContentAnalysis? {
        guard let r = rules["content"], !r.isEmpty else { return nil }
        let doc = SMHTML.parse(html)
        let text: String
        if r.hasSuffix("@html") {
            text = SMRuleEval.elements(String(r.dropLast(5)), root: doc).map { $0.textContent }.joined(separator: "\n")
        } else {
            text = SMRuleEval.string(r, root: doc)
        }
        guard text.count >= 100 else { return nil }
        return SMContentAnalysis(rules: rules, text: text, score: text.count >= 500 ? 0.9 : 0.6)
    }

    /// 由「元素全文」与「目标值」推导 `##` 清洗正则（去掉 作者： 前缀 / | 连载 后缀）
    static func cleanupRegex(text: String, value: String) -> String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t != value, let r = t.range(of: value) else { return "" }
        var parts: [String] = []
        let prefix = String(t[..<r.lowerBound])
        let suffix = String(t[r.upperBound...]).trimmingCharacters(in: .whitespaces)
        if !prefix.isEmpty {
            if prefix.contains("：") || prefix.contains(":") { parts.append("^.*[：:]\\s*") }
            else { parts.append("^.*?\\s") }
        }
        if !suffix.isEmpty { parts.append("\\s*[|｜/／\\s·].*$") }
        return parts.isEmpty ? "" : "##" + parts.joined(separator: "|")
    }

    // MARK: ③ 详情页

    private static func meta(_ doc: SMNode, _ property: String) -> String? {
        doc.descendants(tag: "meta").first { $0.attr("property") == property || $0.attr("name") == property }
            .map { $0.attr("content").trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }
    }

    private static func metaRule(_ doc: SMNode, _ property: String) -> String? {
        guard meta(doc, property) != nil else { return nil }
        let useName = doc.descendants(tag: "meta").contains { $0.attr("name") == property } &&
            !doc.descendants(tag: "meta").contains { $0.attr("property") == property }
        return "[\(useName ? "name" : "property")=\"\(property)\"]@content"
    }

    static func analyzeBookInfo(html: String, pageURL: String, keyword: String) -> SMInfoAnalysis {
        let doc = SMHTML.parse(html)
        let kw = norm(keyword)
        var rules: [String: String] = [:]

        if let r = metaRule(doc, "og:novel:book_name") ?? metaRule(doc, "og:title") { rules["name"] = r }
        else if let h = doc.descendants().first(where: { ["h1", "h2"].contains($0.tag) && norm($0.textContent).contains(kw) }) {
            rules["name"] = docSelector(h, doc: doc) + "@text"
        } else if let el = doc.descendants().filter({ matches($0.attr("class") + " " + $0.id, "name|title|bookname|book-name") && norm($0.textContent).contains(kw) && $0.textContent.count <= keyword.count + 12 }).first {
            rules["name"] = docSelector(el, doc: doc) + "@text"
        }
        if let r = metaRule(doc, "og:novel:author") { rules["author"] = r }
        else if let el = doc.descendants().filter({ matches($0.ownText, "作\\s*者\\s*[：:]") && $0.textContent.count < 40 }).first {
            rules["author"] = docSelector(el, doc: doc) + "@text##^.*?者[：:]\\s*|\\s+.*$"
        }
        if let r = metaRule(doc, "og:description") { rules["intro"] = r }
        else if let el = doc.descendants().first(where: { matches($0.id + " " + $0.attr("class"), "intro|desc|summary|jianjie|brief") && $0.textContent.count > 10 }) {
            rules["intro"] = docSelector(el, doc: doc) + "@text"
        }
        if let r = metaRule(doc, "og:image") { rules["coverUrl"] = r }
        else if let img = doc.descendants(tag: "img").first(where: { norm($0.attr("alt")).contains(kw) || $0.ancestors.prefix(2).contains { matches($0.id + " " + $0.attr("class"), "fmimg|cover|bookimg|pic") } }) {
            rules["coverUrl"] = docSelector(img, doc: doc) + "@src"
        }
        if let r = metaRule(doc, "og:novel:category") { rules["kind"] = r }
        if let r = metaRule(doc, "og:novel:latest_chapter_name") { rules["lastChapter"] = r }

        var values: [String: String] = [:]
        for (k, r) in rules {
            let v = SMRuleEval.strings(r, root: doc).first ?? ""
            if v.isEmpty { rules[k] = nil } else { values[k] = k == "coverUrl" ? resolve(v, base: pageURL) : v }
        }
        return SMInfoAnalysis(rules: rules, values: values)
    }

    /// 详情页上的「目录」入口（目录单独一页的站点）
    static func tocLink(html: String, pageURL: String) -> (rule: String, url: String)? {
        let doc = SMHTML.parse(html)
        let words = "^(查看)?(完整|全部)?(章节)?目录|^章节列表|^全部章节|^查看全部章节|^点击阅读|^开始阅读|^在线阅读|^立即阅读|^最新章节列表"
        let cands = doc.descendants(tag: "a").filter {
            isUsableHref($0.attr("href")) && matches($0.textContent.trimmingCharacters(in: .whitespaces), words)
                && resolve($0.attr("href"), base: pageURL) != pageURL
        }
        // 「目录」字样优先于「开始阅读」
        guard let a = cands.first(where: { $0.textContent.contains("目录") || $0.textContent.contains("章节") }) ?? cands.first else { return nil }
        let rule: String
        if !a.id.isEmpty, doc.descendants().filter({ $0.id == a.id }).count == 1 {
            rule = "id.\(a.id)@href"
        } else {
            let own = a.ownText.isEmpty ? a.textContent : a.ownText
            rule = "text.\(own.trimmingCharacters(in: .whitespaces))@href"
        }
        // 回放确认取到同一地址
        let got = SMRuleEval.strings(rule, root: doc).first.map { resolve($0, base: pageURL) }
        let url = resolve(a.attr("href"), base: pageURL)
        return (got == url ? rule : docSelector(a, doc: doc) + "@href", url)
    }

    // MARK: ④ 目录

    static func analyzeToc(html: String, pageURL: String) -> SMTocAnalysis? {
        let doc = SMHTML.parse(html)
        let anchors = doc.descendants(tag: "a").filter { isUsableHref($0.attr("href")) && !$0.textContent.isEmpty }
        // 单元：链接若被 dd/li/span 单独包裹则上提；按容器分组
        var groups: [ObjectIdentifier: (container: SMNode, anchors: [SMNode])] = [:]
        var orderKeys: [ObjectIdentifier] = []
        for a in anchors {
            var unit = a
            while let p = unit.parent, p.tag != "#root", p.elementChildren.count == 1, ["dd", "li", "span", "p", "td", "div", "b", "strong"].contains(p.tag) {
                unit = p
            }
            guard let c = unit.parent else { continue }
            let key = ObjectIdentifier(c)
            if groups[key] == nil { groups[key] = (c, []); orderKeys.append(key) }
            groups[key]!.anchors.append(a)
        }
        var best: (container: SMNode, anchors: [SMNode], chapterLike: Int)?
        for key in orderKeys {
            let g = groups[key]!
            let ch = g.anchors.filter { isChapterLike($0.textContent) }.count
            // 无「第 N 章」编号的站点：同形链接 ≥ 10 也算
            let shapes = Dictionary(grouping: g.anchors, by: { shape(resolve($0.attr("href"), base: pageURL)) })
            let sameShape = shapes.values.map(\.count).max() ?? 0
            let eff = max(ch, sameShape >= 10 ? sameShape / 2 : 0)
            if eff >= 3, best == nil || eff > best!.chapterLike {
                best = (g.container, g.anchors, eff)
            }
        }
        guard let pick = best else { return nil }

        // 同一容器混入其它链接（分页 / 返回）时，只保留与多数章节同形的链接
        let shapes = Dictionary(grouping: pick.anchors, by: { shape(resolve($0.attr("href"), base: pageURL)) })
        let mainShape = shapes.max { $0.value.count < $1.value.count }!.key
        var items = pick.anchors.filter { shape(resolve($0.attr("href"), base: pageURL)) == mainShape || isChapterLike($0.textContent) }

        // 「最新章节」区块：开头几条在后文重复出现 → 跳过
        let hrefs = items.map { resolve($0.attr("href"), base: pageURL) }
        var k = 0
        while k < hrefs.count / 2, hrefs[(k + 1)...].contains(hrefs[k]) { k += 1 }
        var note: String?
        if k > 0 {
            items = Array(items[k...])
            note = "目录页开头的「最新章节」\(k) 条与正文目录重复，已按位置跳过（若该站最新章节条数会变，需要手动调整 [\(k):]）。"
        }
        var listRuleStr = listRule(items: items, container: pick.container, doc: doc)

        // 倒序目录检测（第 N 章 编号递减）
        let nums: [Int] = items.compactMap { a in
            guard let r = a.textContent.range(of: "[0-9]+", options: .regularExpression) else { return nil }
            return Int(a.textContent[r])
        }
        if nums.count >= 5 {
            var dec = 0, inc = 0
            for i in 1..<nums.count { if nums[i] < nums[i - 1] { dec += 1 } else if nums[i] > nums[i - 1] { inc += 1 } }
            if dec > inc * 2 { listRuleStr = "-" + listRuleStr }
        }
        var rules: [String: String] = ["chapterList": listRuleStr, "chapterName": "text", "chapterUrl": "href"]

        // 目录翻页
        if let next = nextPageRule(doc: doc, pageURL: pageURL, exclude: Set(hrefs)) {
            rules["nextTocUrl"] = next
        } else if let sel = doc.descendants(tag: "select").first(where: { s in
            let opts = s.descendants(tag: "option")
            return opts.count >= 2 && opts.allSatisfy { isUsableHref($0.attr("value")) && ($0.attr("value").contains("/") || $0.attr("value").contains(".")) }
        }) {
            rules["nextTocUrl"] = docSelector(sel, doc: doc) + "@tag.option@value"
        }

        // 回放
        let replay = SMRuleEval.elements(listRuleStr.hasPrefix("-") ? String(listRuleStr.dropFirst()) : listRuleStr, root: doc)
        var chapters = replay.map { SMChapter(title: $0.textContent, url: resolve($0.attr("href"), base: pageURL)) }
        if listRuleStr.hasPrefix("-") { chapters.reverse() }
        guard !chapters.isEmpty else { return nil }
        let likeRatio = Double(chapters.filter { isChapterLike($0.title) }.count) / Double(chapters.count)
        var score = chapters.count >= 10 ? 0.7 : 0.4
        score += 0.3 * likeRatio
        return SMTocAnalysis(rules: rules, chapters: chapters, score: min(1, score), note: note)
    }

    /// 「下一页」链接规则（排除章节本身的链接）
    static func nextPageRule(doc: SMNode, pageURL: String, exclude: Set<String>, sameChapterStem: String? = nil) -> String? {
        let nextWords = "^(下一页|下页|下一頁|后页|后一页|下一页>|下一页»|>|›|»)$"
        let cands = doc.descendants(tag: "a").filter { a in
            let t = a.textContent.trimmingCharacters(in: .whitespacesAndNewlines)
            guard matches(t, nextWords), isUsableHref(a.attr("href")) else { return false }
            let u = resolve(a.attr("href"), base: pageURL)
            if u == pageURL || exclude.contains(u) { return false }
            if let stem = sameChapterStem { return u.hasPrefix(stem) }
            return true
        }
        guard let a = cands.first else { return nil }
        if !a.id.isEmpty, doc.descendants().filter({ $0.id == a.id }).count == 1 { return "id.\(a.id)@href" }
        let own = a.ownText.isEmpty ? a.textContent : a.ownText
        let rule = "text.\(own.trimmingCharacters(in: .whitespaces))@href"
        // text. 是「包含」：若会同时命中「下一页」以外的链接（如「下一章」不会，但「点击下一页继续」会），改用位置
        let hits = SMRuleEval.elements("text.\(own.trimmingCharacters(in: .whitespaces))", root: doc).filter { $0.tag == "a" }
        return hits.count <= 2 ? rule : docSelector(a, doc: doc) + "@href"
    }

    // MARK: ⑤ 正文

    static let adPatterns: [String] = [
        "请记住本书首发域名[：:][^\\n。]*。?",
        "[^\\n。]*手机版阅读网址[：:][^\\n]*",
        "天才一秒记住[^\\n]*",
        "一秒记住[【「]?[^\\n]{0,40}[】」]?[^\\n]*",
        "本章未完[，,]?\\s*点击下一页继续阅读[^\\n]*",
        "请收藏本站[：:][^\\n]*",
        "最新网址[：:][^\\n]*",
        "笔趣阁[^\\n]{0,20}(最快更新|首发)[^\\n]*",
        "\\(?(https?://)?(www|m|wap)\\.[a-z0-9\\-]+\\.(com|net|org|cc|la|info|co|vip|me|xyz|tw)\\)?",
    ]

    static func analyzeContent(html: String, pageURL: String) -> SMContentAnalysis? {
        let doc = SMHTML.parse(html)
        var best: (SMNode, Double)?
        let inline: Set<String> = ["p", "span", "font", "b", "strong", "i", "em", "br"]
        for e in doc.descendants() where ["div", "article", "section", "td", "pre", "dd", "main"].contains(e.tag) {
            var direct = 0
            for c in e.children {
                if c.isText { direct += SMHTML.collapse(c.text).count }
                else if inline.contains(c.tag) && c.descendants(tag: "div").isEmpty && c.descendants(tag: "a").isEmpty { direct += c.textContent.count }
            }
            guard direct >= 50 else { continue }
            let total = max(1, e.textContent.count)
            let linkText = e.descendants(tag: "a").reduce(0) { $0 + $1.textContent.count }
            let score = Double(direct) * (1 - min(1, Double(linkText) / Double(total)))
            if best == nil || score > best!.1 { best = (e, score) }
        }
        guard let (el, _) = best else { return nil }
        var rules: [String: String] = ["content": docSelector(el, doc: doc) + "@html"]

        // 广告清洗：只收录样章里真正命中的模式
        let text = el.textContent
        let hits = adPatterns.filter { p in text.range(of: p, options: [.regularExpression, .caseInsensitive]) != nil }
        if !hits.isEmpty { rules["replaceRegex"] = "##" + hits.joined(separator: "|") }

        // 正文翻页：同一章节内的「下一页」（/123.html → /123_2.html）
        var stem = pageURL
        if let dot = stem.range(of: "\\.(s?html?|php|aspx?)$", options: .regularExpression) { stem = String(stem[..<dot.lowerBound]) }
        if stem.hasSuffix("/") { stem.removeLast() }
        if let next = nextPageRule(doc: doc, pageURL: pageURL, exclude: [], sameChapterStem: stem) {
            rules["nextContentUrl"] = next
        }
        let score = text.count >= 500 ? 1.0 : text.count >= 200 ? 0.7 : 0.4
        return SMContentAnalysis(rules: rules, text: text, score: score)
    }

    static func siteName(html: String, url: String) -> String {
        let doc = SMHTML.parse(html)
        let title = doc.descendants(tag: "title").first?.textContent ?? ""
        let first = title.components(separatedBy: CharacterSet(charactersIn: "-_|｜—–,，")).first?
            .trimmingCharacters(in: .whitespaces) ?? ""
        if !first.isEmpty && first.count <= 20 { return first }
        return URL(string: url)?.host ?? url
    }

    /// 页面是否像「书籍详情/目录页」（搜索精确命中时直接跳转的站点）
    static func looksLikeBookPage(html: String, keyword: String) -> Bool {
        let doc = SMHTML.parse(html)
        let kw = norm(keyword)
        let named = (meta(doc, "og:novel:book_name").map { norm($0).contains(kw) } ?? false)
            || doc.descendants(tag: "h1").contains { norm($0.textContent).contains(kw) }
        return named && (analyzeToc(html: html, pageURL: "") != nil || meta(doc, "og:novel:author") != nil)
    }

    // MARK: AI 骨架

    /// 给 AI 的精简 HTML：去 script/style/svg、文本截断、属性只留 id/class/href/src/name/property/content，限长
    static func skeleton(_ html: String, maxChars: Int = 12000) -> String {
        let doc = SMHTML.parse(html)
        func strip(_ n: SMNode) {
            n.children.removeAll { ["script", "style", "svg", "noscript", "iframe", "link"].contains($0.tag) || ($0.isText && SMHTML.collapse($0.text).isEmpty) }
            for c in n.children where c.isElement {
                c.attrs = c.attrs.filter { ["id", "class", "href", "src", "name", "property", "content", "data-original", "action", "method", "value", "type"].contains($0.key) }
                if c.attrs["href"].map({ $0.count > 80 }) == true { c.attrs["href"] = String(c.attrs["href"]!.prefix(80)) }
                strip(c)
            }
        }
        strip(doc)
        let body = doc.descendants(tag: "body").first ?? doc
        let s = body.outerHTML(maxText: 40)
        return s.count > maxChars ? String(s.prefix(maxChars)) : s
    }
}

// MARK: - 管线

/// 进度回调（阶段文案）
typealias SMProgress = @Sendable (String) -> Void

struct SourceMakerPipeline {
    let fetcher: SMFetcher
    var kind: SMContentKind = .text
    var progress: SMProgress = { _ in }
    /// 搜索入口最多尝试几个候选
    var maxSearchCandidates = 10
    /// 指定搜索地址与列表规则（AI 建议经校验后用它重跑后续阶段）
    var searchOverride: (rule: String, rules: [String: String])?

    func run(siteURL rawURL: String, keyword rawKeyword: String) async -> SMGeneratedSource {
        var out = SMGeneratedSource()
        out.kind = kind
        var url = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !url.lowercased().hasPrefix("http") { url = "https://" + url }
        let keyword = rawKeyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? kind.defaultSampleName : rawKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
        let root = SourceMakerCore.siteRoot(url)
        out.siteURL = root

        func fail(_ kind: SMStageKind, _ msg: String, url: String = "") {
            out.stages.append(SMStageReport(kind: kind, ok: false, score: 0, message: msg, pageURL: url))
        }
        func skipRest(after k: SMStageKind) {
            let all = SMStageKind.allCases
            guard let i = all.firstIndex(of: k) else { return }
            for r in all[(i + 1)...] where out.stage(r) == nil {
                fail(r, "前一阶段失败，未执行")
            }
        }

        // 首页
        progress("加载首页…")
        var home = await fetcher.fetch(SMPageRequest(rule: url, key: nil, baseUrl: root))
        if home.error != nil || (SourceMakerCore.detectBlock(home.html) != nil && !home.viaWebView) {
            progress("首页直连失败，改用浏览器内核加载…")
            let viaWeb = await fetcher.fetch(SMPageRequest(rule: url, key: nil, baseUrl: root, forceWebView: true))
            if viaWeb.error == nil && !viaWeb.html.isEmpty { home = viaWeb }
        }
        if let e = home.error {
            fail(.search, "无法打开网站：\(e)")
            skipRest(after: .search)
            return out
        }
        if let block = SourceMakerCore.detectBlock(home.html) {
            out.notes.append(block)
        }
        out.pages["home"] = home
        out.siteName = SourceMakerCore.siteName(html: home.html, url: root)
        let homeURL = home.url.isEmpty ? url : home.url

        // ① ② 搜索
        let cands = SourceMakerCore.searchCandidates(homeHTML: home.html, homeURL: homeURL).prefix(maxSearchCandidates)
        var found: (SourceMakerCore.SearchCandidate, SMPage, SMSearchAnalysis)?
        var directBookPage: (SourceMakerCore.SearchCandidate, SMPage)?
        var tried: [String] = []
        var sawJsOnly = false
        var sawLogin = false
        if let ov = searchOverride {
            progress("按指定规则搜索…")
            let page = await fetcher.fetch(SMPageRequest(rule: ov.rule, key: keyword, baseUrl: root))
            if page.error == nil, let a = SourceMakerCore.searchWithRules(html: page.html, pageURL: page.url, keyword: keyword, rules: ov.rules) {
                found = (SourceMakerCore.SearchCandidate(rule: ov.rule, label: "AI 建议"), page, a)
            }
        }
        for c in cands where found == nil {
            progress("尝试搜索：\(c.label)")
            let page = await fetcher.fetch(SMPageRequest(rule: c.rule, key: keyword, baseUrl: root))
            if page.url.contains("#/") { sawJsOnly = true }
            if SourceMakerCore.matches(URL(string: page.url)?.path ?? "", "login|signin|passport|logon") { sawLogin = true; tried.append("\(c.label)：跳转到登录页"); continue }
            if let e = page.error { tried.append("\(c.label)：\(e)"); continue }
            if let a = SourceMakerCore.analyzeSearch(html: page.html, pageURL: page.url, keyword: keyword) {
                found = (c, page, a)
                break
            }
            if SourceMakerCore.looksLikeBookPage(html: page.html, keyword: keyword) {
                directBookPage = directBookPage ?? (c, page)
                continue
            }
            // 结果页可能由 JS 渲染：浏览器内核再试一次
            if !page.viaWebView, c.label.hasPrefix("表单") {
                progress("结果页无命中，改用浏览器内核渲染…")
                let web = await fetcher.fetch(SMPageRequest(rule: c.rule, key: keyword, baseUrl: root, forceWebView: true))
                if web.error == nil, let a = SourceMakerCore.analyzeSearch(html: web.html, pageURL: web.url, keyword: keyword) {
                    var c2 = c
                    c2.rule = Self.addWebViewOption(c.rule)
                    found = (c2, web, a)
                    out.notes.append("搜索结果由页面脚本渲染，已为 searchUrl 加上 webView 选项（较慢）。")
                    break
                }
                sawJsOnly = true
            }
            tried.append("\(c.label)：无「\(keyword)」结果")
            if out.pages["search"] == nil, c.label.hasPrefix("表单") {
                out.pages["search"] = page
                out.searchUrl = c.rule   // 供 AI 辅助在此页上找列表规则；阶段仍记失败
            }
        }
        guard let (cand, searchPage, firstSearch) = found else {
            var msg = "没找到可用的搜索入口（试了 \(cands.count) 种）。"
            if sawLogin {
                msg += "站点的搜索要求先登录（提交后跳转到登录页）。自动生成的书源无法携带登录状态，需要手写 loginUrl。"
            } else if directBookPage != nil {
                msg += "站点在精确命中时直接跳转到书籍页，生成器暂不支持这种搜索（需手写 bookUrlPattern）。"
            } else if sawJsOnly {
                msg += "搜索表单提交后结果仍为空，可能是 JS 调用接口搜索，需手写 @js 搜索规则。"
            } else if SourceMakerCore.searchCandidates(homeHTML: home.html, homeURL: homeURL).allSatisfy({ !$0.label.hasPrefix("表单") })
                        && (home.html.contains("搜索") || home.html.lowercased().contains("search")) {
                msg += "首页的搜索框不在 <form> 里，由页面 JS 处理（常见于单页应用 / 接口搜索），需手写 @js 搜索规则。"
            } else if !SourceMakerCore.norm(home.html).contains("search") && !home.html.contains("搜索") {
                msg += "首页没有搜索框，站点可能不支持站内搜索。"
            }
            if !tried.isEmpty { msg += "\n" + tried.prefix(4).joined(separator: "\n") }
            fail(.search, msg, url: homeURL)
            skipRest(after: .search)
            return out
        }
        out.searchUrl = cand.rule
        out.pages["search"] = searchPage
        var search = firstSearch

        // 样书：书名完全一致优先
        let kwNorm = SourceMakerCore.norm(keyword)
        let sample = search.items.first { SourceMakerCore.norm($0.name) == kwNorm } ?? search.items[0]
        out.sampleBookUrl = sample.bookUrl

        // ③ 详情
        progress("打开《\(sample.name)》详情页…")
        let info = await fetcher.fetch(SMPageRequest(rule: sample.bookUrl, key: nil, baseUrl: root))
        var tocPageHTML = ""
        var tocPageURL = sample.bookUrl
        if let e = info.error {
            fail(.bookInfo, "详情页打开失败：\(e)", url: sample.bookUrl)
        } else {
            out.pages["bookInfo"] = info
            let infoA = SourceMakerCore.analyzeBookInfo(html: info.html, pageURL: info.url, keyword: keyword)
            out.ruleBookInfo = infoA.rules
            // 知道作者后重跑搜索分析，补出作者字段
            if let author = infoA.values["author"], search.rules["author"] == nil,
               let again = SourceMakerCore.analyzeSearch(html: searchPage.html, pageURL: searchPage.url, keyword: keyword, knownAuthor: author) {
                search = again
            }
            tocPageHTML = info.html
            tocPageURL = info.url.isEmpty ? sample.bookUrl : info.url
            let got = ["name", "author", "intro", "coverUrl"].filter { infoA.values[$0] != nil }
            let samples = ["name", "author", "kind", "lastChapter", "coverUrl", "intro"].compactMap { k in
                infoA.values[k].map { "\(Self.fieldTitle(k))：\(String($0.prefix(80)))" }
            }
            out.stages.append(SMStageReport(kind: .bookInfo, ok: true, score: Double(got.count) / 4.0,
                                            message: got.isEmpty ? "没识别出详情字段（不影响阅读，书名/作者沿用搜索结果）" : "识别 \(got.count)/4 项",
                                            samples: samples, pageURL: tocPageURL))
        }
        out.ruleSearch = search.rules
        let searchSamples = search.items.prefix(5).map { it in
            [it.name, it.author.isEmpty ? nil : it.author, it.lastChapter.isEmpty ? nil : it.lastChapter].compactMap { $0 }.joined(separator: " · ")
        }
        out.stages.insert(SMStageReport(kind: .search, ok: true, score: search.score,
                                        message: "\(cand.label)，\(search.items.count) 条结果",
                                        samples: Array(searchSamples), pageURL: searchPage.url), at: 0)

        // ④ 目录（音频 / 视频先按「选集」规则找播放列表，找不到再按章节目录）
        progress(kind == .text ? "分析目录…" : "分析选集…")
        func analyzeList(_ html: String, _ pageURL: String) -> SMTocAnalysis? {
            if kind != .text, let e = SMMedia.analyzeEpisodes(html: html, pageURL: pageURL) { return e.toc }
            return SourceMakerCore.analyzeToc(html: html, pageURL: pageURL)
        }
        var toc = tocPageHTML.isEmpty ? nil : analyzeList(tocPageHTML, tocPageURL)
        // 详情页上的章节常只是「最新章节」：有目录入口就再看一眼，取章节更多的一页
        if !tocPageHTML.isEmpty,
           let link = SourceMakerCore.tocLink(html: tocPageHTML, pageURL: tocPageURL) {
            progress("打开目录页…")
            let tp = link.url == tocPageURL ? SMPage(error: "same") : await fetcher.fetch(SMPageRequest(rule: link.url, key: nil, baseUrl: root))
            if tp.error == nil, let t2 = analyzeList(tp.html, tp.url.isEmpty ? link.url : tp.url),
               t2.chapters.count > (toc?.chapters.count ?? 0) {
                toc = t2
                out.ruleBookInfo["tocUrl"] = link.rule
                out.pages["toc"] = tp
                tocPageURL = tp.url.isEmpty ? link.url : tp.url
            }
        }
        guard let tocA = toc else {
            fail(.toc, kind == .text ? "没找到章节列表（可能目录由 JS 加载或需要登录）"
                 : "没找到选集 / 播放列表（可能由 JS 加载、需要登录，或该作品只有站外播放）", url: tocPageURL)
            skipRest(after: .toc)
            return out
        }
        out.ruleToc = tocA.rules
        if let n = tocA.note { out.notes.append(n) }
        out.stages.append(SMStageReport(kind: .toc, ok: true, score: tocA.score,
                                        message: "\(tocA.chapters.count) \(kind == .text ? "章" : "集")" + (tocA.rules["nextTocUrl"] != nil ? "（含目录翻页）" : ""),
                                        samples: tocA.chapters.prefix(5).map { $0.title }, pageURL: tocPageURL))

        // ⑤ 内容（按类型分派）
        switch kind {
        case .text:
            guard let first = tocA.chapters.first else { return out }
            out.sampleChapterUrl = first.url
            progress("打开首章《\(first.title)》…")
            let cp = await fetcher.fetch(SMPageRequest(rule: first.url, key: nil, baseUrl: root))
            if let e = cp.error {
                fail(.content, "章节页打开失败：\(e)", url: first.url)
                return out
            }
            out.pages["content"] = cp
            if let block = SourceMakerCore.detectBlock(cp.html) {
                fail(.content, block, url: first.url)
                return out
            }
            guard let c = SourceMakerCore.analyzeContent(html: cp.html, pageURL: cp.url.isEmpty ? first.url : cp.url) else {
                fail(.content, "章节页里没找到成段正文（可能由 JS 解密 / 需要登录 / 付费章节）", url: first.url)
                return out
            }
            out.ruleContent = c.rules
            var msg = "\(c.text.count) 字"
            if c.rules["nextContentUrl"] != nil { msg += "，含章内分页" }
            if c.rules["replaceRegex"] != nil { msg += "，已加广告清洗" }
            out.stages.append(SMStageReport(kind: .content, ok: true, score: c.score, message: msg,
                                            samples: [String(c.text.prefix(300))], pageURL: first.url))
        case .audio, .video:
            await mediaStage(&out, chapters: tocA.chapters, root: root)
        }
        return out
    }

    /// 媒体阶段：首集 → 静态探测（标签 / 苹果CMS / 脚本变量 / 正则 / iframe）→ 浏览器渲染再看一眼 → 嗅探兜底
    private func mediaStage(_ out: inout SMGeneratedSource, chapters: [SMChapter], root: String) async {
        guard let first = chapters.first else { return }
        let noun = kind == .audio ? "音频" : "视频"
        out.sampleChapterUrl = first.url
        if SMMedia.isMediaURL(first.url, kind: kind) {
            out.ruleContent = [:]
            out.notes.append("选集链接本身就是\(noun)直链，正文规则留空即可播放。")
            out.stages.append(SMStageReport(kind: .content, ok: true, score: 1, message: "选集即直链",
                                            samples: [first.url], pageURL: first.url))
            return
        }
        progress("打开首集《\(first.title)》…")
        let cp = await fetcher.fetch(SMPageRequest(rule: first.url, key: nil, baseUrl: root))
        if let e = cp.error {
            fail(&out, "播放页打开失败：\(e)", url: first.url)
            return
        }
        out.pages["content"] = cp
        if let block = SourceMakerCore.detectBlock(cp.html) {
            fail(&out, block, url: first.url)
            return
        }
        let pageURL = cp.url.isEmpty ? first.url : cp.url
        var m = SMMedia.analyzeMedia(html: cp.html, pageURL: pageURL, kind: kind)
        var extraNotes: [String] = []
        /// 播放页 + iframe 播放器页的 HTML（判断是否「点击才播放」）
        var playerHTML = cp.html
        if m.method == .iframe, let iframe = m.iframeURL {
            progress("播放器在 iframe 里，打开 iframe 页…")
            let ip = await fetcher.fetch(SMPageRequest(rule: iframe, key: nil, baseUrl: root))
            if ip.error == nil {
                playerHTML += "\n" + ip.html
                let inner = SMMedia.analyzeMedia(html: ip.html, pageURL: ip.url.isEmpty ? iframe : ip.url, kind: kind)
                if let u = inner.mediaURL, inner.method != .iframe {
                    m.mediaURL = u
                    m.label = "iframe 页内的" + inner.label
                }
                extraNotes += inner.notes
            }
            let host = URL(string: iframe)?.host ?? iframe
            extraNotes.append("播放器嵌在 iframe（\(host)）里：正文规则返回 iframe 地址，本 App 播放时嗅探该页"
                              + (m.mediaURL != nil ? "（iframe 页能静态看到地址，嗅探应很快）" : "") + "。")
        }
        if m.mediaURL == nil, m.blocked == nil, !cp.viaWebView {
            progress("静态页面没有\(noun)地址，改用浏览器内核渲染…")
            let web = await fetcher.fetch(SMPageRequest(rule: first.url, key: nil, baseUrl: root, forceWebView: true))
            if web.error == nil {
                playerHTML += "\n" + web.html
                let r = SMMedia.analyzeMedia(html: web.html, pageURL: web.url.isEmpty ? pageURL : web.url, kind: kind)
                if let u = r.mediaURL, r.method != .iframe {
                    m.mediaURL = u
                    m.label = "渲染后出现：" + r.label
                    extraNotes.append("\(noun)地址由页面脚本生成，直连抓不到：播放时用 WebView 嗅探（已写 sourceRegex）。")
                } else if r.method == .iframe, m.method == .sniff, let f = r.iframeURL {
                    m.method = .iframe
                    m.iframeURL = f
                    m.label = "渲染后出现播放器 iframe"
                    extraNotes.append("播放器 iframe 由脚本插入（\(URL(string: f)?.host ?? f)），播放时嗅探本页。")
                }
            }
        }
        out.ruleContent = m.rules
        out.notes.append(contentsOf: m.notes + extraNotes)
        if let b = m.blocked {
            fail(&out, b, url: first.url)
            return
        }
        let isStatic = m.isStatic && !m.label.hasPrefix("渲染后")
        if !isStatic {
            out.ruleContent["sourceRegex"] = SMMedia.sourceRegex(kind)
            if out.ruleContent["content"] == nil || m.label.hasPrefix("渲染后") && m.method != .iframe {
                out.ruleContent["content"] = SMMedia.sniffRule
            }
            out.notes.append("Android legado 播放这类源需手动给正文结果加 webView 选项；本 App 播放器会自动嗅探。")
            // 播放器要点一下才拉流（大播放按钮 / 无 src 的 video）：写 webJs 自动点播放，嗅探时执行
            if SMMedia.needsTapToPlay(playerHTML) {
                out.ruleContent["webJs"] = SMMedia.tapToPlayWebJs
                out.notes.append("播放器需点击才开始加载：已写 webJs 自动点击播放按钮并静音 play()，嗅探时执行。")
            }
        }
        let msg = isStatic ? "静态解析：\(m.label)" : "需嗅探：\(m.label)"
        out.stages.append(SMStageReport(kind: .content, ok: true, score: isStatic ? 0.9 : (m.mediaURL != nil ? 0.6 : 0.35),
                                        message: msg, samples: [m.mediaURL ?? pageURL], pageURL: first.url))
    }

    private func fail(_ out: inout SMGeneratedSource, _ msg: String, url: String) {
        out.stages.append(SMStageReport(kind: .content, ok: false, score: 0, message: msg, pageURL: url))
    }

    static func addWebViewOption(_ rule: String) -> String {
        if let brace = rule.range(of: ",{", options: .backwards), rule.hasSuffix("}") {
            return String(rule[..<brace.upperBound]) + "\"webView\":true," + String(rule[brace.upperBound...])
        }
        return rule + ",{\"webView\":true}"
    }

    static func fieldTitle(_ k: String) -> String {
        ["name": "书名", "author": "作者", "intro": "简介", "coverUrl": "封面", "kind": "分类",
         "lastChapter": "最新", "wordCount": "字数", "tocUrl": "目录页"][k] ?? k
    }
}

// MARK: - AI 辅助：提示词与解析（网络在 App 侧 SourceMakerAI）

enum SMAIPrompt {
    static let fields: [SMStageKind: [String]] = [
        .search: ["bookList", "name", "author", "bookUrl", "coverUrl", "intro", "lastChapter", "kind"],
        .bookInfo: ["name", "author", "intro", "coverUrl", "kind", "lastChapter", "tocUrl"],
        .toc: ["chapterList", "chapterName", "chapterUrl", "nextTocUrl"],
        .content: ["content", "nextContentUrl", "replaceRegex"],
    ]

    static let system = """
    你是 legado（阅读 3.x）书源规则专家。只输出一个 JSON 对象，不要解释、不要 markdown。
    规则使用 legado 默认 JSoup 语法：段之间用 @ 连接，段写法 class.X / id.X / tag.X / text.X / children，
    段尾索引 .N（第 N 个）、!N（排除第 N 个）、[N:]（从第 N 个起）；最后一段是取值：text / html / href / src / content / 属性名。
    列表规则（bookList、chapterList）返回元素列表；字段规则相对列表中的每个元素。可在规则末尾用 ##正则 删除多余文字。
    """

    static func user(stage: SMStageKind, pageURL: String, keyword: String, skeleton: String) -> String {
        let keys = (fields[stage] ?? []).joined(separator: ", ")
        let what: String
        switch stage {
        case .search: what = "这是用「\(keyword)」搜索后的结果页。给出搜索结果列表规则"
        case .bookInfo: what = "这是书籍详情页。给出详情字段规则（tocUrl 仅当目录在另一页时给出）"
        case .toc: what = "这是目录页。给出章节列表规则（chapterName 通常为 text，chapterUrl 通常为 href；倒序目录在 chapterList 前加 -）"
        case .content: what = "这是章节正文页。给出正文规则（content 通常以 @html 结尾；nextContentUrl 只用于同一章内的下一页）"
        }
        return "\(what)，JSON 键：\(keys)。没有的字段省略。\n页面地址：\(pageURL)\n页面骨架（已删 script/style，文字截断）：\n\(skeleton)"
    }

    /// 从模型回复里取出第一个 JSON 对象，只保留字符串值
    static func parse(_ content: String) -> [String: String] {
        guard let start = content.firstIndex(of: "{"), let end = content.lastIndex(of: "}"), start < end else { return [:] }
        let json = String(content[start...end])
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else { return [:] }
        var out: [String: String] = [:]
        for (k, v) in obj {
            if let s = v as? String, !s.trimmingCharacters(in: .whitespaces).isEmpty { out[k] = s }
        }
        return out
    }
}
