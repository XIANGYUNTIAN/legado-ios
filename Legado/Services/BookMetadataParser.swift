import Foundation
#if canImport(CoreFoundation)
import CoreFoundation
#endif

/// 本地书籍元数据（书名 / 作者）解析：纯逻辑，只依赖 Foundation。
/// tools/book_meta_harness 在 Linux / macOS 上直接编译测试。
///
/// 来源优先级（resolve）：
/// - 书名：EPUB dc:title → 文件名（可用）→ 正文开头「书名：」/《》 → 文件名（弱：纯数字 / download 之类）
///   → 正文第一行非空文本 → 原始文件名主干 → 「未命名」
/// - 作者：EPUB dc:creator → 文件名里的作者 → 正文开头「作者：」 → PDF 属性 → nil（调用方写「未知」）
enum BookMetadataParser {

    struct Meta: Equatable {
        var title: String
        var author: String?
    }

    /// 文件名解析结果。title 为 nil 表示文件名里拿不到可用书名（空 / 只有扩展名 / 全是符号）。
    struct FileNameMeta: Equatable {
        var title: String?
        var author: String?
        /// 书名可用但很弱（纯数字、download、新建文本文档…）：正文里有书名时让给正文
        var weak: Bool = false
        /// 书名 / 作者只靠「_」「-」等分隔符切出（没有《》、作者：、by 等明确标记），先后顺序可能反了：
        /// 导入后按书源搜索结果交叉核对（LocalMetaVerifier）
        var orderAmbiguous: Bool = false
    }

    /// 正文开头扫描结果
    struct TextHeadMeta: Equatable {
        var title: String?
        var author: String?
        /// 第一行像样的非空文本（已清洗），书名兜底用
        var firstLine: String?
    }

    // MARK: - 常量

    static let knownExtensions: Set<String> = [
        "txt", "epub", "pdf", "docx", "doc", "mobi", "azw3", "azw", "cbz", "zip", "rar", "7z", "umd", "text", "md"
    ]

    /// 生成的通用文件名：当作弱书名
    private static let genericNames: Set<String> = [
        "download", "downloads", "book", "books", "file", "document", "untitled", "noname", "unknown",
        "新建文本文档", "新建文本", "未命名", "未知", "无标题", "文档", "小说", "电子书", "temp", "tmp", "index", "default", "comic"
    ]

    /// 注记关键字（多字）：括号里出现这些就是注记（去掉），不是作者
    private static let noteKeywords: [String] = [
        "完结", "完本", "全本", "全文", "全集", "精校", "校对", "校订", "精排", "修订", "典藏", "珍藏", "合集", "番外",
        "连载", "更新", "无删", "未删", "删减", "出版", "实体", "精品", "高清", "插图", "插画", "整理", "制作", "收藏",
        "最新", "下载", "首发", "txt", "epub", "pdf", "mobi", "azw", "cbz", "vip", "complete", "版本", "完整",
        "精编", "新版", "旧版", "修正", "文字版", "扫描", "汉化", "中文版", "繁体", "简体"
    ]
    /// 单字注记：只有括号内容很短（≤3 字）时才算，如（全）（完）【上】（精）
    private static let shortNoteChars: [Character] = ["全", "完", "上", "中", "下", "精", "校", "版", "卷", "册", "集", "部", "章", "回", "话", "篇", "附"]

    /// 书名末尾可去掉的无括号注记
    private static let trailingNotePattern =
        #"(?i)[\s_\-—·.]*(精校版|精校|校对版|全本|全集|完结版|完结|完本|全文|无删减版?|未删减版?|精排版|修订版|典藏版|珍藏版|合集|最新章节|txt全集下载|txt下载|txt|epub|全文阅读|全文免费阅读|免费阅读|在线阅读|下载)$"#

    // MARK: - 字符清洗

    /// 去零宽 / 控制 / BOM / 方向符，统一全角空格，NFC 归一
    static func sanitize(_ raw: String) -> String {
        var scalars = String.UnicodeScalarView()
        for s in raw.precomposedStringWithCanonicalMapping.unicodeScalars {
            switch s.value {
            case 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x2064, 0x2066...0x206F, 0xFEFF, 0x00AD, 0xFFFC, 0xFFFD:
                continue
            case 0x3000, 0x00A0, 0x2000...0x200A, 0x202F, 0x205F:
                scalars.append(" ")
            default:
                if CharacterSet.controlCharacters.contains(s) {
                    if s == "\n" || s == "\t" { scalars.append(" ") }
                    continue
                }
                scalars.append(s)
            }
        }
        var out = String(scalars)
        out = out.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// 是否「有内容」：至少一个字母 / 数字 / 汉字
    static func hasWordCharacter(_ s: String) -> Bool {
        s.unicodeScalars.contains { CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0) }
    }

    /// 书名是否不可用（空 / 只有扩展名 / 没有任何文字）
    static func isUnusableTitle(_ s: String?) -> Bool {
        guard let s else { return true }
        let t = sanitize(s).trimmingCharacters(in: CharacterSet(charactersIn: " ._-—·~"))
        if t.isEmpty || !hasWordCharacter(t) { return true }
        return knownExtensions.contains(t.lowercased())
    }

    private static func isWeakTitle(_ s: String) -> Bool {
        let t = s.lowercased()
        if genericNames.contains(t) { return true }
        if t.range(of: #"^[0-9\s_\-.]+$"#, options: .regularExpression) != nil { return true }
        // 新建文本文档 (2) / download(1)
        let stripped = t.replacingOccurrences(of: #"\s*[\(（][0-9０-９]+[\)）]$"#, with: "", options: .regularExpression)
        return genericNames.contains(stripped)
    }

    /// 作者是否像个人名（不是注记 / 不是数字 / 不太长）
    static func plausibleAuthor(_ s: String?) -> String? {
        guard var a = s.map(sanitize) else { return nil }
        a = a.trimmingCharacters(in: CharacterSet(charactersIn: " :：_-—·.,，。;；「」『』\"'“”"))
        if a.isEmpty || a.count > 24 || !hasWordCharacter(a) { return nil }
        if ["未知", "佚名", "unknown", "未知作者", "作者", "null", "none"].contains(a.lowercased()) { return nil }
        if a.range(of: #"^[0-9\s_\-.]+$"#, options: .regularExpression) != nil { return nil }
        if isNote(a) { return nil }
        if a.lowercased().hasPrefix("http") || a.contains("www.") || a.contains(".com") { return nil }
        return a
    }

    /// 括号里的内容是否是注记（章节范围、完结、精校、txt…）
    static func isNote(_ s: String) -> Bool {
        let t = s.lowercased().trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return true }
        // 只认阿拉伯数字（含全角）：Apple 平台上正则 \d 会匹配「三」「四」「一」等汉字数字，把「张三」「李四」误判为注记
        if t.range(of: #"[0-9０-９]"#, options: .regularExpression) != nil { return true }
        if noteKeywords.contains(where: { t.contains($0) }) { return true }
        if t.range(of: #"[零〇一二三四五六七八九十百千两]+\s*[章卷册集部回话篇季]"#, options: .regularExpression) != nil { return true }
        if t.range(of: #"^(fin|end)$"#, options: .regularExpression) != nil { return true }
        if t.count <= 3, t.contains(where: { shortNoteChars.contains($0) }) { return true }
        return false
    }

    // MARK: - 书名清洗

    /// 去掉展示书名里的注记：（1-500章）(1-500章)【完结】[全本] 精校版 txt 等；保留书名号内文字
    static func cleanTitle(_ raw: String) -> String {
        var t = sanitize(raw)
        t = stripExtensions(t)
        // 《书名》优先
        if let inner = bookTitleMarks(t) { t = inner }
        var changed = true
        var guardCount = 0
        while changed && guardCount < 8 {
            changed = false
            guardCount += 1
            let before = t
            // 尾部括号注记
            t = t.replacingOccurrences(of: #"\s*[\(（\[【<〈「『][^\)）\]】>〉」』]*[\)）\]】>〉」』]\s*$"#,
                                       with: "", options: .regularExpression, range: nil)
            if t.isEmpty || !hasWordCharacter(t) { t = before; break }
            // 开头注记括号：【完结】书名 / [精校]书名
            if let re = try? NSRegularExpression(pattern: #"^\s*[\(（\[【][^\)）\]】]*[\)）\]】]\s*"#),
               let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
               let r = Range(m.range, in: t) {
                let inside = String(t[r]).trimmingCharacters(in: CharacterSet(charactersIn: " ()（）[]【】"))
                let rest = String(t[r.upperBound...])
                if isNote(inside), hasWordCharacter(rest) { t = rest }
            }
            t = t.replacingOccurrences(of: trailingNotePattern, with: "", options: .regularExpression)
            t = t.trimmingCharacters(in: CharacterSet(charactersIn: " _-—·.~,，、:："))
            if t.isEmpty || !hasWordCharacter(t) { t = before; break }
            if t != before { changed = true }
        }
        return t
    }

    /// 反复去掉已知扩展名：xxx.txt.txt → xxx；".txt" → ""
    static func stripExtensions(_ raw: String) -> String {
        var t = raw.trimmingCharacters(in: .whitespaces)
        while let dot = t.lastIndex(of: ".") {
            let ext = String(t[t.index(after: dot)...]).lowercased().trimmingCharacters(in: .whitespaces)
            guard knownExtensions.contains(ext) else { break }
            t = String(t[..<dot]).trimmingCharacters(in: .whitespaces)
        }
        return t
    }

    /// 取第一对书名号里的文字
    private static func bookTitleMarks(_ t: String) -> String? {
        guard let open = t.range(of: "《"),
              let close = t.range(of: "》", range: open.upperBound..<t.endIndex) else { return nil }
        let inner = sanitize(String(t[open.upperBound..<close.lowerBound]))
        return hasWordCharacter(inner) ? inner : nil
    }

    // MARK: - 文件名

    /// 解析文件名（可带扩展名，也可不带）：
    /// 《斗破苍穹》作者：天蚕土豆 / 斗破苍穹 作者:天蚕土豆 / 书名_作者 / 书名-作者 / [作者]书名 / 书名(作者) / 书名 by 作者
    static func parseFileName(_ raw: String) -> FileNameMeta {
        var t = stripExtensions(sanitize(raw))
        // 路径只取最后一段
        if let slash = t.lastIndex(where: { $0 == "/" || $0 == "\\" }) { t = String(t[t.index(after: slash)...]) }
        t = stripExtensions(t)
        if isUnusableTitle(t) { return FileNameMeta(title: nil, author: nil) }

        var author: String?

        // 1. 显式「作者：」
        if let r = t.range(of: #"(作\s*者|著\s*者|作者名)\s*[:：]\s*"#, options: .regularExpression) {
            var a = String(t[r.upperBound...])
            if let cut = a.range(of: #"[\(（\[【《_\s]"#, options: .regularExpression) { a = String(a[..<cut.lowerBound]) }
            author = plausibleAuthor(a)
            t = String(t[..<r.lowerBound])
        }

        // 2. 书名号：书名号外的方括号 / 括号可能是作者
        if let inner = bookTitleMarks(t) {
            if author == nil {
                let outside = t.replacingOccurrences(of: "《" + inner + "》", with: " ")
                author = authorFromLeftovers(outside)
            }
            return finish(title: inner, author: author)
        }

        // 3. by 作者
        if author == nil, let r = t.range(of: #"(?i)\s+by\s+"#, options: .regularExpression) {
            let a = plausibleAuthor(String(t[r.upperBound...]))
            let left = String(t[..<r.lowerBound])
            if let a, hasWordCharacter(left) { author = a; t = left }
        }

        // 4. [作者]书名 / 【作者】书名（注记不算作者，直接去掉）
        if let re = try? NSRegularExpression(pattern: #"^\s*[\[【\(（]([^\]】\)）]+)[\]】\)）]\s*(.+)$"#),
           let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
           let r1 = Range(m.range(at: 1), in: t), let r2 = Range(m.range(at: 2), in: t) {
            let inside = sanitize(String(t[r1]))
            let rest = sanitize(String(t[r2]))
            if hasWordCharacter(rest) {
                if isNote(inside) {
                    t = rest
                } else if author == nil, let a = plausibleAuthor(inside) {
                    author = a
                    t = rest
                }
            }
        }

        // 5. 书名(作者)：尾部括号，非注记且像人名；注记照删
        var guardCount = 0
        while guardCount < 6,
              let re = try? NSRegularExpression(pattern: #"^(.+?)\s*[\(（\[【]([^\)）\]】]*)[\)）\]】]\s*$"#),
              let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
              let r1 = Range(m.range(at: 1), in: t), let r2 = Range(m.range(at: 2), in: t) {
            guardCount += 1
            let left = String(t[r1])
            let inside = sanitize(String(t[r2]))
            guard hasWordCharacter(left) else { break }
            if !isNote(inside), author == nil, let a = plausibleAuthor(inside), a.count <= 12 {
                author = a
            }
            t = left
        }

        // 去掉尾部无括号注记后再看分隔符
        t = cleanTitle(t)

        // 6. 书名_作者 / 书名-作者 / 书名 - 作者（只切最后一个分隔符，右侧必须像人名）
        if author == nil {
            for sep in [" - ", " — ", "_", "——", "-", "—", "／", "|", "｜"] {
                guard let r = t.range(of: sep, options: .backwards) else { continue }
                let left = sanitize(String(t[..<r.lowerBound]))
                let right = sanitize(String(t[r.upperBound...]))
                let asciiOnly = (left + right).unicodeScalars.allSatisfy { $0.isASCII }
                if asciiOnly && (sep == "-" || sep == "_") { continue }
                guard hasWordCharacter(left), left.count >= 1,
                      let a = plausibleAuthor(right), a.count <= 12,
                      !a.contains(" ") || a.range(of: #"^[A-Za-z .]+$"#, options: .regularExpression) != nil
                else { continue }
                // 作者_书名（会说话的肘子_第一序列）：右边明显像书名、左边明显像笔名时对调
                if shouldSwapAuthorFirst(left: left, right: a), let la = plausibleAuthor(left), la.count <= 12 {
                    var m = finish(title: a, author: la)
                    m.orderAmbiguous = true
                    return m
                }
                author = a
                t = left
                var m = finish(title: t, author: author)
                m.orderAmbiguous = plausibleAuthor(left).map { $0.count <= 12 } ?? false
                return m
            }
        }
        return finish(title: t, author: author)
    }

    // MARK: - 书名 / 作者先后判定（分隔符切分时）

    private static let titlePrefixes = ["我的", "我在", "我有", "重生", "穿越", "全球", "全民", "都市", "末世", "无限", "修真",
                                        "万古", "星际", "诸天", "异世", "大明", "大唐", "大宋", "三国", "斗罗", "斗破", "神级",
                                        "超级", "最强", "绝世", "史上", "从零", "开局", "快穿", "盗墓", "鬼吹灯", "诡秘"]
    private static let titleSuffixes = ["记", "传", "录", "志", "诀", "经", "纪", "序列", "之主", "时代", "世界", "天下",
                                        "江湖", "帝国", "纪元", "系统", "人生", "日常", "物语", "王座", "战记", "神座",
                                        "仙途", "大道", "帝尊", "至尊", "神帝", "武神", "剑神", "仙帝", "天尊", "传说",
                                        "传奇", "时光", "岁月", "之旅", "之路", "大陆", "苍穹", "乾坤", "长生", "修仙"]
    private static let authorPrefixes = ["爱", "会", "一只", "我吃", "我是", "唐家", "辰东", "猫腻", "耳根", "天蚕"]
    private static let authorSuffixes = ["君", "郎", "公子", "大大", "先生", "居士", "散人", "土豆", "乌贼", "肘子",
                                         "西红柿", "三少", "老妖", "小妖", "喵", "猫", "鱼", "熊", "狐狸", "兔子", "道长",
                                         "和尚", "书生", "老白", "老鬼", "小生", "酱", "桑", "大叔", "少爷"]

    /// 「像书名」分：第X开头、书名常见前后缀、含「之」。负分 = 像笔名
    static func titleLikeness(_ raw: String) -> Int {
        let s = sanitize(raw)
        guard !s.isEmpty else { return 0 }
        var score = 0
        if s.range(of: #"^第[0-9０-９零〇一二三四五六七八九十百千两]"#, options: .regularExpression) != nil { score += 2 }
        if titlePrefixes.contains(where: { s.hasPrefix($0) }) { score += 1 }
        if titleSuffixes.contains(where: { s.hasSuffix($0) }) { score += 1 }
        if s.count >= 3, let r = s.range(of: "之"), r.lowerBound != s.startIndex, r.upperBound != s.endIndex { score += 1 }
        // 笔名：「会说话的肘子」「爱潜水的乌贼」式 X的Y（Y 1~3 字、不以「我的」开头）
        if !s.hasPrefix("我的"), s.range(of: #"^[^的]{1,5}的[^的]{1,3}$"#, options: .regularExpression) != nil { score -= 2 }
        if authorPrefixes.contains(where: { s.hasPrefix($0) }) { score -= 1 }
        if authorSuffixes.contains(where: { s.hasSuffix($0) }) { score -= 1 }
        return score
    }

    /// 分隔符切分「左_右」：右边比左边像书名至少 2 分，且右边本身偏书名或左边明显是笔名（≤ -2）时，按「作者_书名」对调
    static func shouldSwapAuthorFirst(left: String, right: String) -> Bool {
        let l = titleLikeness(left), r = titleLikeness(right)
        return r - l >= 2 && (r > 0 || l <= -2)
    }

    // MARK: - 书源交叉核对（LocalMetaVerifier 调用，纯逻辑）

    enum OrderVerdict: Equatable { case keep, swap, unknown }

    /// 比较用归一：去空白 / 标点 / 书名号，小写
    static func matchKey(_ raw: String) -> String {
        let s = sanitize(raw).lowercased()
        return String(s.unicodeScalars.filter {
            CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0)
        }.map(Character.init))
    }

    /// 当前 (title, author) 与对调后的 (author, title) 哪个在书源搜索结果里成立。
    /// 书名 + 作者都一致计 2 分；只有书名一致（结果没写作者）计 1 分；书名一致但作者是别人不计。
    /// 一方 ≥ 2 分且领先 ≥ 2 分才下结论，否则 unknown（不动）。
    static func orderVerdict(title: String, author: String, results: [(name: String, author: String)]) -> OrderVerdict {
        let t = matchKey(title), a = matchKey(author)
        guard !t.isEmpty, !a.isEmpty, t != a else { return .unknown }
        var keep = 0, swap = 0
        for r in results {
            let n = matchKey(r.name), au = matchKey(r.author)
            if n == t {
                if au == a { keep += 2 } else if au.isEmpty { keep += 1 }
            } else if n == a {
                if au == t { swap += 2 } else if au.isEmpty { swap += 1 }
            }
        }
        if keep >= 2, keep - swap >= 2 { return .keep }
        if swap >= 2, swap - keep >= 2 { return .swap }
        return .unknown
    }

    /// 书名号外剩下的文字里找作者：[作者] / （作者） / 「作者」
    private static func authorFromLeftovers(_ s: String) -> String? {
        let re = try? NSRegularExpression(pattern: #"[\[【\(（「]([^\]】\)）」]+)[\]】\)）」]"#)
        let ns = NSRange(s.startIndex..., in: s)
        for m in re?.matches(in: s, range: ns) ?? [] {
            guard let r = Range(m.range(at: 1), in: s) else { continue }
            let inside = sanitize(String(s[r]))
            if !isNote(inside), let a = plausibleAuthor(inside) { return a }
        }
        let bare = s.replacingOccurrences(of: #"[\[【\(（「][^\]】\)）」]*[\]】\)）」]"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " _-—·"))
        if !bare.isEmpty, !isNote(bare), let a = plausibleAuthor(bare), a.count <= 12 { return a }
        return nil
    }

    private static func finish(title raw: String, author: String?) -> FileNameMeta {
        let title = cleanTitle(raw)
        guard !isUnusableTitle(title) else { return FileNameMeta(title: nil, author: author) }
        return FileNameMeta(title: title, author: author, weak: isWeakTitle(title))
    }

    // MARK: - 正文开头

    /// 扫描正文开头（约前 4KB / 40 行）：书名：/ 作者：/ 《书名》 / 第一行非空文本
    static func scanTextHead(_ text: String) -> TextHeadMeta {
        var meta = TextHeadMeta()
        let lines = text.split(whereSeparator: { $0.isNewline })
            .prefix(40).map { sanitize(String($0)) }.filter { !$0.isEmpty }
        let titleRe = try? NSRegularExpression(pattern: #"^\s*[【\[]?\s*(书\s*名|書\s*名|标\s*题|小说名|名\s*称)\s*[】\]]?\s*[:：]\s*(.+)$"#)
        let authorRe = try? NSRegularExpression(pattern: #"(作\s*者|著\s*者|作者名)\s*[】\]]?\s*[:：]\s*([^\s，,。;；|｜]+)"#)
        for line in lines {
            let ns = NSRange(line.startIndex..., in: line)
            if meta.title == nil, let m = titleRe?.firstMatch(in: line, range: ns),
               let r = Range(m.range(at: 2), in: line) {
                var v = String(line[r])
                // 同一行可能还有「作者：」
                if let cut = v.range(of: #"\s*(作\s*者|著\s*者)\s*[:：]"#, options: .regularExpression) {
                    v = String(v[..<cut.lowerBound])
                }
                let c = cleanTitle(v)
                if !isUnusableTitle(c) { meta.title = c }
            }
            if meta.author == nil, let m = authorRe?.firstMatch(in: line, range: ns),
               let r = Range(m.range(at: 2), in: line) {
                meta.author = plausibleAuthor(String(line[r]))
            }
            if meta.title == nil, line.count <= 60, let inner = bookTitleMarks(line) {
                let c = cleanTitle(inner)
                if !isUnusableTitle(c) { meta.title = c }
            }
            if meta.firstLine == nil, line.count <= 40, !isBoilerplate(line) {
                let c = cleanTitle(line)
                if !isUnusableTitle(c), !looksLikeChapterHeading(c) { meta.firstLine = c }
            }
            if meta.title != nil && meta.author != nil { break }
        }
        return meta
    }

    private static func isBoilerplate(_ line: String) -> Bool {
        let l = line.lowercased()
        if l.contains("http") || l.contains("www.") || l.contains(".com") || l.contains(".net") || l.contains(".cc") { return true }
        let words = ["正文", "目录", "作者", "著者", "书名", "标题", "简介", "内容简介", "本书", "整理", "下载", "声明", "版权", "更多",
                     "txt", "免费", "收藏", "仅供", "交流", "上传", "排版", "校对", "-----", "=====", "*****", "分类", "字数", "状态"]
        return words.contains { l.contains($0) }
    }

    private static func looksLikeChapterHeading(_ s: String) -> Bool {
        s.range(of: #"^(第\s*[0-9零〇一二三四五六七八九十百千两]+\s*[章节回卷集部篇]|序章|楔子|序言|前言|引子|chapter\s*[0-9０-９])"#,
                options: [.regularExpression, .caseInsensitive]) != nil
    }

    // MARK: - 文本解码（只看开头）

    /// 解码文件开头若干字节：BOM（UTF-8 / UTF-16LE / UTF-16BE）→ 无 BOM UTF-16 嗅探 → UTF-8（容忍截断的尾字节）→ GB18030
    static func decodeHead(_ data: Data) -> String? {
        let bytes = [UInt8](data)
        if bytes.isEmpty { return nil }
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            return decodeUTF8Lenient(Array(bytes.dropFirst(3)))
        }
        if bytes.count >= 2, bytes[0] == 0xFF, bytes[1] == 0xFE {
            return decodeUTF16(Array(bytes.dropFirst(2)), littleEndian: true)
        }
        if bytes.count >= 2, bytes[0] == 0xFE, bytes[1] == 0xFF {
            return decodeUTF16(Array(bytes.dropFirst(2)), littleEndian: false)
        }
        if let le = sniffUTF16(bytes) {
            return decodeUTF16(bytes, littleEndian: le)
        }
        if let s = decodeUTF8Lenient(bytes) { return s }
        return decodeGB18030(Data(bytes))
    }

    /// UTF-8：4KB 截断可能切开一个多字节字符，去掉末尾最多 3 个字节再试
    static func decodeUTF8Lenient(_ bytes: [UInt8]) -> String? {
        for drop in 0...min(3, bytes.count) {
            if let s = String(bytes: bytes.dropLast(drop), encoding: .utf8) { return s }
        }
        return nil
    }

    private static func decodeUTF16(_ bytes: [UInt8], littleEndian: Bool) -> String? {
        let even = bytes.count - bytes.count % 2
        var units = [UInt16]()
        units.reserveCapacity(even / 2)
        var i = 0
        while i < even {
            let a = UInt16(bytes[i]), b = UInt16(bytes[i + 1])
            units.append(littleEndian ? (b << 8 | a) : (a << 8 | b))
            i += 2
        }
        // 截断在代理对中间：丢掉末尾孤立的高代理
        if let last = units.last, (0xD800...0xDBFF).contains(last) { units.removeLast() }
        return String(decoding: units, as: UTF16.self)
    }

    /// 无 BOM 的 UTF-16：大量 0 字节集中在奇数位（LE）或偶数位（BE）
    private static func sniffUTF16(_ bytes: [UInt8]) -> Bool? {
        let n = min(bytes.count, 512) / 2 * 2
        guard n >= 8 else { return nil }
        var zeroEven = 0, zeroOdd = 0
        for i in 0..<n where bytes[i] == 0 { if i % 2 == 0 { zeroEven += 1 } else { zeroOdd += 1 } }
        let half = n / 2
        if zeroOdd > half / 3 && zeroEven < half / 20 { return true }
        if zeroEven > half / 3 && zeroOdd < half / 20 { return false }
        return nil
    }

    static func decodeGB18030(_ data: Data) -> String? {
        #if canImport(Darwin)
        let gb = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        let enc = String.Encoding(rawValue: gb)
        // 截断在双字节 / 四字节中间：去掉末尾 1~3 字节再试
        for drop in 0...min(3, data.count) {
            if let s = String(data: data.dropLast(drop), encoding: enc) { return s }
        }
        return nil
        #else
        return nil
        #endif
    }

    // MARK: - EPUB OPF

    /// 从 OPF 文本取 dc:title / dc:creator（第一个非空；兼容无前缀、带属性、CDATA、实体）
    static func epubMetadata(opfXML: String) -> (title: String?, author: String?) {
        func first(_ tag: String) -> String? {
            let pattern = #"<(?:[A-Za-z0-9_]+:)?"# + tag + #"\b[^>]*>([\s\S]*?)</(?:[A-Za-z0-9_]+:)?"# + tag + #"\s*>"#
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
            let ns = NSRange(opfXML.startIndex..., in: opfXML)
            for m in re.matches(in: opfXML, range: ns) {
                guard let r = Range(m.range(at: 1), in: opfXML) else { continue }
                var v = String(opfXML[r])
                v = v.replacingOccurrences(of: "<![CDATA[", with: "").replacingOccurrences(of: "]]>", with: "")
                v = v.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
                v = decodeEntities(v)
                v = sanitize(v)
                if !v.isEmpty { return v }
            }
            return nil
        }
        // 只在 <metadata> 里找，避免 <title> 混进别处
        let title = first("title").map(cleanTitle).flatMap { isUnusableTitle($0) ? nil : $0 }
        let author = plausibleAuthor(first("creator"))
        return (title, author)
    }

    private static func decodeEntities(_ s: String) -> String {
        var t = s
        for (k, v) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'"), ("&#39;", "'"), ("&nbsp;", " ")] {
            t = t.replacingOccurrences(of: k, with: v)
        }
        if let re = try? NSRegularExpression(pattern: #"&#(x?)([0-9A-Fa-f]+);"#) {
            let ns = NSRange(t.startIndex..., in: t)
            var out = ""
            var last = t.startIndex
            for m in re.matches(in: t, range: ns) {
                guard let whole = Range(m.range, in: t), let hx = Range(m.range(at: 1), in: t),
                      let num = Range(m.range(at: 2), in: t) else { continue }
                out += t[last..<whole.lowerBound]
                let radix = t[hx].isEmpty ? 10 : 16
                if let v = UInt32(t[num], radix: radix), let sc = Unicode.Scalar(v) { out.unicodeScalars.append(sc) }
                last = whole.upperBound
            }
            out += t[last...]
            t = out
        }
        return t.replacingOccurrences(of: "&amp;", with: "&")
    }

    // MARK: - 合并

    /// 合并各来源。fileName 为原始文件名（可带扩展名）。
    static func resolve(fileName: String,
                        textHead: String? = nil,
                        embeddedTitle: String? = nil,
                        embeddedAuthor: String? = nil,
                        weakEmbeddedTitle: String? = nil,
                        weakEmbeddedAuthor: String? = nil) -> Meta {
        let fn = parseFileName(fileName)
        let head = textHead.map(scanTextHead) ?? TextHeadMeta()

        var title: String?
        if let t = embeddedTitle.map(cleanTitle), !isUnusableTitle(t) { title = t }
        if title == nil, let t = fn.title, !fn.weak { title = t }
        if title == nil, let t = head.title { title = t }
        if title == nil, let t = weakEmbeddedTitle.map(cleanTitle), !isUnusableTitle(t), !isWeakTitle(t) { title = t }
        if title == nil, let t = fn.title { title = t }
        if title == nil, let t = head.firstLine { title = t }
        if title == nil {
            let stem = sanitize(stripExtensions(fileName))
            if !isUnusableTitle(stem) { title = stem }
        }

        let author = plausibleAuthor(embeddedAuthor) ?? fn.author ?? head.author ?? plausibleAuthor(weakEmbeddedAuthor)
        return Meta(title: title ?? "未命名", author: author)
    }

    /// 书架上旧书是否需要重新解析：作者空 / 未知，或书名为空 / 只是扩展名
    static func needsMigration(title: String, author: String) -> Bool {
        let a = author.trimmingCharacters(in: .whitespacesAndNewlines)
        return a.isEmpty || a == "未知" || isUnusableTitle(title)
    }

    /// 旧版落盘文件名 "<去空白书名>_<8位UUID>.<ext>" → 去掉 UUID 段
    static func storedFileStem(_ fileName: String) -> String {
        let stem = stripExtensions((fileName as NSString).lastPathComponent)
        return stem.replacingOccurrences(of: #"_[0-9A-Fa-f]{8}$"#, with: "", options: .regularExpression)
    }
}
