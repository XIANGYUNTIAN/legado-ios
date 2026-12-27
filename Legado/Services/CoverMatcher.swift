import Foundation

// MARK: - 自动封面：书名 / 作者匹配与封面地址校验（纯逻辑，只依赖 Foundation）
//
// 公子 2026-12-27 需求：书架上没有封面 / 封面加载失败的书（本地 TXT/EPUB/CBZ、书源没给 coverUrl、
// 远程地址失效）自动从已启用书源按书名搜索取封面。参考 legado-E：
//   - ChangeCoverViewModel：遍历启用书源按「书名 + 作者」搜索，取结果里的 coverUrl；
//   - BookCover.searchCover：「封面规则」= 自定义搜索地址 + 封面规则。
// 本文件只放可单测的判定逻辑，tools/cover_match_harness 在 CI 构建前用 swiftc 跑。
//
// 匹配分级（高 → 低）：
//   exact            书名完全一致 + 作者一致
//   coreNameAuthor   去装饰后书名一致（全本 / 精校版 / 《》 / 括号注记）+ 作者一致
//   exactName        书名完全一致，但任一方作者未知
//   coreName         去装饰后书名一致，任一方作者未知
//   reject           书名不同，或双方作者都已知且不同（同名不同书，封面必错）

enum CoverMatcher {

    enum Grade: Int, Comparable {
        case reject = 0
        case coreName = 1
        case exactName = 2
        case coreNameAuthor = 3
        case exact = 4

        static func < (a: Grade, b: Grade) -> Bool { a.rawValue < b.rawValue }

        /// 界面角标
        var label: String {
            switch self {
            case .exact: return "书名作者一致"
            case .coreNameAuthor: return "作者一致"
            case .exactName: return "书名一致"
            case .coreName: return "书名相近"
            case .reject: return "不匹配"
            }
        }
    }

    /// 某书源搜到的一个封面候选
    struct Candidate: Equatable {
        var sourceName: String
        var sourceOrder: Int
        var name: String
        var author: String
        var coverUrl: String
        /// 取图时附带的请求头（legado `url,{"headers":{}}` 选项 + 书源 Referer）
        var headers: [String: String] = [:]
    }

    struct Ranked: Equatable {
        var candidate: Candidate
        var grade: Grade
    }

    // MARK: 规范化

    /// 全角转半角、去空白、去标点符号、小写
    static func normalizeTitle(_ s: String) -> String {
        let folded = s.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? s
        let scalars = folded.unicodeScalars.filter {
            !CharacterSet.whitespacesAndNewlines.contains($0)
                && !CharacterSet.punctuationCharacters.contains($0)
                && !CharacterSet.symbols.contains($0)
        }
        return String(String.UnicodeScalarView(scalars)).lowercased()
    }

    private static let decorationWords = [
        "精校版", "精校", "校对版", "修订版", "完整版", "全文阅读", "最新章节", "无弹窗",
        "全本", "完本", "全集", "完结", "连载中", "txt", "epub", "未删节", "无删节"
    ]

    /// 去装饰后的书名核心：去书名号外壳、括号注记（「（全本）」「[精校]」「【完结】」）、
    /// 常见装饰词与末尾「作者：xx」，再规范化。
    static func coreTitle(_ s: String) -> String {
        var t = s.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? s
        // 「斗破苍穹 作者：天蚕土豆」只要书名
        if let r = t.range(of: #"\s*(作者|作\s*者|著者)\s*[:：].*$"#, options: .regularExpression) {
            t.removeSubrange(r)
        }
        // 括号注记：( ) [ ] 【 】 〔 〕 〖 〗 （书名号《》只去外壳不去内容）
        t = t.replacingOccurrences(of: #"[\(\[【〔〖][^\)\]】〕〗]*[\)\]】〕〗]"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: "《", with: "").replacingOccurrences(of: "》", with: "")
        var n = normalizeTitle(t)
        for d in decorationWords { n = n.replacingOccurrences(of: d, with: "") }
        return n
    }

    /// 规范化作者；「未知 / 佚名」等视为未知返回 nil
    static func normalizeAuthor(_ raw: String) -> String? {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        t = t.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? t
        for prefix in ["作者:", "作者", "作 者:", "著者:"] where t.hasPrefix(prefix) {
            t = String(t.dropFirst(prefix.count))
        }
        // 「张三 著」「张三/连载中」「张三|玄幻」只取作者本身
        if let cut = t.firstIndex(where: { "/|｜丨".contains($0) }) { t = String(t[..<cut]) }
        t = t.trimmingCharacters(in: .whitespaces)
        if t.hasSuffix("著") { t.removeLast() }
        let n = normalizeTitle(t)
        switch n {
        case "", "未知", "未知作者", "佚名", "不详", "无名氏", "unknown", "null", "none", "nil": return nil
        default: return n
        }
    }

    // MARK: 分级

    static func grade(bookName: String, bookAuthor: String,
                      candidateName: String, candidateAuthor: String) -> Grade {
        let a = normalizeTitle(bookName), b = normalizeTitle(candidateName)
        guard !a.isEmpty, !b.isEmpty else { return .reject }
        let exactName = a == b
        let ca = coreTitle(bookName), cb = coreTitle(candidateName)
        let coreEqual = !ca.isEmpty && ca == cb
        guard exactName || coreEqual else { return .reject }
        let x = normalizeAuthor(bookAuthor), y = normalizeAuthor(candidateAuthor)
        if let x, let y {
            guard x == y else { return .reject }
            return exactName ? .exact : .coreNameAuthor
        }
        return exactName ? .exactName : .coreName
    }

    /// 排序 + 过滤：拒掉不匹配 / 不可用封面地址，按「分级高 → 书源顺序前」，同一封面地址去重
    static func rank(_ candidates: [Candidate], bookName: String, bookAuthor: String) -> [Ranked] {
        var out: [Ranked] = []
        for c in candidates {
            guard isUsableCoverUrl(c.coverUrl) else { continue }
            let g = grade(bookName: bookName, bookAuthor: bookAuthor,
                          candidateName: c.name, candidateAuthor: c.author)
            guard g != .reject else { continue }
            out.append(Ranked(candidate: c, grade: g))
        }
        out.sort {
            if $0.grade != $1.grade { return $0.grade > $1.grade }
            return $0.candidate.sourceOrder < $1.candidate.sourceOrder
        }
        var seen = Set<String>()
        return out.filter { seen.insert(stripOptions($0.candidate.coverUrl).url).inserted }
    }

    /// 自动取封面时可接受的最低分级：书名一致即可（作者两边都已知时 grade 已保证一致）
    static let autoMinimumGrade: Grade = .coreName

    /// 拿到这一级的封面就不必再等其余书源
    static func isDecisive(_ g: Grade) -> Bool { g == .exact }

    // MARK: 封面地址

    private static let placeholderMarkers = [
        "nocover", "no_cover", "no-cover", "nopic", "no_pic", "no-pic", "noimg", "no_img", "no-img",
        "nophoto", "defaultcover", "default_cover", "default-cover", "cover_default", "coverdefault",
        "/default.jpg", "/default.png", "/default.gif", "loading.gif", "lazyload", "placeholder",
        "blank.gif", "spacer.gif", "1x1.", "nopicture", "none.jpg", "error.jpg"
    ]

    /// 是否可当封面地址：http(s) 或 // 开头，非 data:/js、非明显占位图
    static func isUsableCoverUrl(_ raw: String) -> Bool {
        let u = stripOptions(raw).url
        guard !u.isEmpty else { return false }
        let lower = u.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("//") else { return false }
        if lower.hasSuffix(".svg") { return false }
        return !placeholderMarkers.contains { lower.contains($0) }
    }

    /// 拆 legado 地址选项：`https://x/a.jpg,{"headers":{"Referer":"..."}}` → (地址, 请求头)
    static func stripOptions(_ raw: String) -> (url: String, headers: [String: String]) {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let r = t.range(of: ",{") else { return (t, [:]) }
        let url = String(t[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
        let json = String(t[t.index(after: r.lowerBound)...])
        var headers: [String: String] = [:]
        if let data = json.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let h = obj["headers"] as? [String: Any] {
                for (k, v) in h { headers[k] = "\(v)" }
            } else if let hs = obj["headers"] as? String, let hd = hs.data(using: .utf8),
                      let h = try? JSONSerialization.jsonObject(with: hd) as? [String: Any] {
                for (k, v) in h { headers[k] = "\(v)" }
            }
        }
        return (url, headers)
    }

    /// 绝对化：`//x` 补 https，相对地址按 base 解析
    static func absoluteCoverUrl(_ raw: String, base: String?) -> String {
        let t = stripOptions(raw).url
        if t.hasPrefix("//") { return "https:" + t }
        if t.lowercased().hasPrefix("http") { return t }
        guard let base, let b = URL(string: base), let u = URL(string: t, relativeTo: b) else { return t }
        return u.absoluteString
    }

    // MARK: 图片校验

    /// 按魔数判断图片类型；不是图片（HTML 错误页 / 防盗链提示）返回 nil
    static func imageKind(_ d: Data) -> String? {
        guard d.count >= 12 else { return nil }
        let b = [UInt8](d.prefix(12))
        if b[0] == 0xFF, b[1] == 0xD8, b[2] == 0xFF { return "jpeg" }
        if b[0] == 0x89, b[1] == 0x50, b[2] == 0x4E, b[3] == 0x47 { return "png" }
        if b[0] == 0x47, b[1] == 0x49, b[2] == 0x46 { return "gif" }
        if b[0] == 0x52, b[1] == 0x49, b[2] == 0x46, b[3] == 0x46,
           b[8] == 0x57, b[9] == 0x45, b[10] == 0x42, b[11] == 0x50 { return "webp" }
        if b[0] == 0x42, b[1] == 0x4D { return "bmp" }
        if b[4] == 0x66, b[5] == 0x74, b[6] == 0x79, b[7] == 0x70 { return "heic" }
        return nil
    }

    /// 尺寸像封面：不小于 40px，宽高比在 0.4 ~ 1.6（排除 1x1 追踪图与横幅）
    static func isPlausibleCoverSize(width: Double, height: Double) -> Bool {
        guard width >= 40, height >= 40 else { return false }
        let r = width / height
        return r >= 0.4 && r <= 1.6
    }

    /// 旧版把生成封面（300×420 点，按屏幕倍率 1~3x 渲染）写进了磁盘缓存，用尺寸认出来，迁移时删掉
    static func looksLikeLegacyGeneratedCover(width: Double, height: Double) -> Bool {
        (1...3).contains { k in width == Double(300 * k) && height == Double(420 * k) }
    }

    // MARK: 失败重试

    static let retryInterval: TimeInterval = 3 * 24 * 3600

    /// 上次自动获取失败后是否到了重试时间
    static func retryDue(lastFailure: Date?, now: Date = Date(), interval: TimeInterval = retryInterval) -> Bool {
        guard let lastFailure else { return true }
        return now.timeIntervalSince(lastFailure) >= interval
    }

    // MARK: 本地文件名 → 搜索用书名 / 作者

    /// 「《斗破苍穹》作者：天蚕土豆」「斗破苍穹 作者:天蚕土豆（精校版）」「[天蚕土豆]斗破苍穹」→ (书名, 作者)
    static func parseFileName(_ raw: String) -> (title: String, author: String?) {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for ext in [".txt", ".epub", ".cbz", ".zip", ".pdf", ".mobi", ".azw3", ".docx"] where t.lowercased().hasSuffix(ext) {
            t = String(t.dropLast(ext.count))
        }
        var author: String?
        if let r = t.range(of: #"(作者|作\s*者|著者)\s*[:：]\s*"#, options: .regularExpression) {
            var a = String(t[r.upperBound...])
            if let cut = a.range(of: #"[\(（\[【\s_]"#, options: .regularExpression) { a = String(a[..<cut.lowerBound]) }
            a = a.trimmingCharacters(in: .whitespaces)
            if !a.isEmpty { author = a }
            t = String(t[..<r.lowerBound])
        }
        // 书名号优先
        if let open = t.range(of: "《"), let close = t.range(of: "》", range: open.upperBound..<t.endIndex) {
            let inner = String(t[open.upperBound..<close.lowerBound]).trimmingCharacters(in: .whitespaces)
            if !inner.isEmpty { return (inner, author) }
        }
        // 「[作者]书名」：开头方括号且后面还有内容，括号内当作者（「[精校]书名」这类注记不算）
        if author == nil,
           let re = try? NSRegularExpression(pattern: #"^[\[【]([^\]】]+)[\]】]\s*(.+)$"#),
           let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
           let r1 = Range(m.range(at: 1), in: t), let r2 = Range(m.range(at: 2), in: t) {
            let inside = String(t[r1]).trimmingCharacters(in: .whitespaces)
            let rest = String(t[r2]).trimmingCharacters(in: .whitespaces)
            let isNote = decorationWords.contains { inside.lowercased().contains($0) }
            if !rest.isEmpty && !isNote {
                author = inside
                t = rest
            } else if isNote {
                t = rest
            }
        }
        // 去尾部括号注记
        t = t.replacingOccurrences(of: #"\s*[\(（\[【][^\)）\]】]*[\)）\]】]\s*$"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"[_\-\s]+$"#, with: "", options: .regularExpression)
        t = t.trimmingCharacters(in: .whitespaces)
        return (t.isEmpty ? raw : t, author)
    }

    // MARK: EPUB 封面定位（OPF 已解析成条目后的纯逻辑）

    struct ManifestItem: Equatable {
        var id: String
        var href: String
        var mediaType: String
        var properties: String
    }

    /// 按 EPUB3 properties=cover-image → EPUB2 <meta name="cover"> → guide type=cover（图片）→
    /// id/href 含 cover 的图片 → 清单中第一张图片 的顺序找封面图片 href（相对 OPF）
    static func epubCoverHref(manifest: [ManifestItem], metaCoverId: String?, guideCoverHref: String?) -> String? {
        func isImage(_ m: ManifestItem) -> Bool {
            m.mediaType.lowercased().hasPrefix("image/")
                || ["jpg", "jpeg", "png", "gif", "webp"].contains((m.href as NSString).pathExtension.lowercased())
        }
        if let m = manifest.first(where: { $0.properties.split(separator: " ").contains("cover-image") && isImage($0) }) {
            return m.href
        }
        if let id = metaCoverId?.trimmingCharacters(in: .whitespaces), !id.isEmpty {
            if let m = manifest.first(where: { $0.id == id && isImage($0) }) { return m.href }
            // 有的书 content 直接写的是 href
            if let m = manifest.first(where: { $0.href == id && isImage($0) }) { return m.href }
        }
        if let g = guideCoverHref, ["jpg", "jpeg", "png", "gif", "webp"].contains((g as NSString).pathExtension.lowercased()) {
            return g
        }
        if let m = manifest.first(where: { isImage($0) && ($0.id.lowercased().contains("cover") || $0.href.lowercased().contains("cover")) }) {
            return m.href
        }
        return manifest.first(where: isImage)?.href
    }

    /// 相对 href 解析为 zip 内路径：去 #片段、百分号解码、处理 ./ 与 ../
    static func resolveZipPath(baseDir: String, href: String) -> String {
        var h = href
        if let hash = h.firstIndex(of: "#") { h = String(h[..<hash]) }
        h = h.removingPercentEncoding ?? h
        var parts: [Substring] = h.hasPrefix("/") ? [] : baseDir.split(separator: "/")
        for p in h.split(separator: "/") {
            if p == "." || p.isEmpty { continue }
            if p == ".." { if !parts.isEmpty { parts.removeLast() }; continue }
            parts.append(p)
        }
        return parts.joined(separator: "/")
    }
}
