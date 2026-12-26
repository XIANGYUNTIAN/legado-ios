import Foundation

/// 搜索结果「同书多源合并」逻辑（纯 Foundation，无 UI 依赖，tools/search_merge_harness 直接编译测试）。
///
/// 对齐 legado SearchModel：同一本书 = 书名 + 作者（规范化后）相同，合并为一条并记来源数；
/// 排序分三档——书名/作者与关键词全等 > 包含关键词 > 其余，每档内按来源数降序，同数保持到达顺序。
///
/// 规范化（`normalizeTitle` / `normalizeAuthor`）：
/// - 去 HTML 标签与常见实体；NFKC（全角→半角、兼容字）；小写；
/// - 书名：去《》书名号；去「（全本）【完结】[精校版]」这类**内容是装饰词**的括号段（其余括号只去括号保留内容）；
///   去末尾裸装饰词（全本/完本/完结/精校版…，剩余至少 1 字时）；最后去全部空白与标点符号；
/// - 作者：去「作者：」「文/」前缀与「著」后缀；「未知 / 佚名 / unknown / 暂无」视为空。
/// - 作者为空的结果：若同名书只有一个有作者的分组，并入它；否则归入「同名 + 无作者」组。
enum SearchResultMerger {

    struct Group<T> {
        /// 合并键：规范化书名 | 规范化作者（作者空时为空串）
        let key: String
        let normalizedTitle: String
        let normalizedAuthor: String
        var items: [T]
        /// 去重后的来源（书源）数：同一书源返回两条同书只算 1
        var sourceCount: Int
        /// 首条到达序号（稳定排序用）
        let firstIndex: Int
    }

    // MARK: - 规范化

    static let titleDecorations: [String] = [
        "全本", "完本", "完结", "已完结", "完结版", "连载", "连载中", "精校", "精校版", "校对版",
        "修订版", "未删节", "无删节", "无删减", "未删减", "全集", "txt", "最新", "最新版", "新版",
        "番外", "含番外", "全文", "完整版", "出版", "实体版", "精品", "免费", "vip"
    ]

    private static let unknownAuthors: Set<String> = ["未知", "佚名", "unknown", "暂无", "无", "null", "none", "匿名"]

    /// 书名规范化（合并键用，不用于显示）
    static func normalizeTitle(_ raw: String) -> String {
        var s = baseClean(raw)
        s = s.replacingOccurrences(of: "《", with: "").replacingOccurrences(of: "》", with: "")
        // 括号段：内容为装饰词（或空）整段去掉；否则只去括号
        if let rx = try? NSRegularExpression(pattern: "[(\\[【〔{〈「『]([^()\\[\\]【】〔〕{}〈〉「」『』]*)[)\\]】〕}〉」』]") {
            var changed = true
            var guardCount = 0
            while changed && guardCount < 8 {
                changed = false
                guardCount += 1
                let ns = s as NSString
                guard let m = rx.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { break }
                let inner = ns.substring(with: m.range(at: 1))
                let innerKey = stripSymbols(inner)
                let replacement = (innerKey.isEmpty || isDecoration(innerKey)) ? "" : inner
                s = ns.replacingCharacters(in: m.range, with: " " + replacement + " ")
                changed = true
            }
        }
        var key = stripSymbols(s)
        // 末尾裸装饰词（如「诛仙全本」「斗破苍穹 完结」）
        var trimmed = true
        while trimmed {
            trimmed = false
            for d in titleDecorations.sorted(by: { $0.count > $1.count }) where key.hasSuffix(d) && key.count > d.count {
                key = String(key.dropLast(d.count))
                trimmed = true
                break
            }
        }
        return key
    }

    /// 作者规范化（合并键用）；未知类返回空串
    static func normalizeAuthor(_ raw: String) -> String {
        var s = baseClean(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        for p in ["作者：", "作者:", "作者", "文/", "文／", "著者："] where s.hasPrefix(p) {
            s = String(s.dropFirst(p.count))
            break
        }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        for suf in ["编著", "著", "/著"] where s.hasSuffix(suf) && s.count > suf.count {
            s = String(s.dropLast(suf.count))
            break
        }
        let key = stripSymbols(s)
        return unknownAuthors.contains(key) ? "" : key
    }

    private static func isDecoration(_ key: String) -> Bool {
        if titleDecorations.contains(key) { return true }
        // 「全本精校」「完结+番外」等组合
        var rest = key
        var progressed = true
        while progressed && !rest.isEmpty {
            progressed = false
            for d in titleDecorations.sorted(by: { $0.count > $1.count }) where rest.hasPrefix(d) {
                rest = String(rest.dropFirst(d.count))
                progressed = true
                break
            }
        }
        return rest.isEmpty
    }

    /// 去标签、实体，NFKC，小写
    private static func baseClean(_ raw: String) -> String {
        var s = raw
        if s.contains("<"), let rx = try? NSRegularExpression(pattern: "<[^>]+>") {
            s = rx.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: " ")
        }
        for (k, v) in ["&nbsp;": " ", "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'"] {
            s = s.replacingOccurrences(of: k, with: v)
        }
        return s.precomposedStringWithCompatibilityMapping.lowercased()
    }

    /// 只留字母 / 数字（含中日韩字）
    private static func stripSymbols(_ s: String) -> String {
        var v = String.UnicodeScalarView()
        v.append(contentsOf: s.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
        return String(v)
    }

    // MARK: - 合并

    /// merge 的中间槽（泛型函数内不能嵌套类型，放在外层）
    private struct MergeSlot<U> {
        var key: String; var t: String; var a: String
        var items: [U]; var sources: [String]; var first: Int
    }

    /// 合并同书。`source` 返回条目所属书源标识（计来源数用）。
    /// 结果按首条到达顺序返回（未排序，排序见 `ranked`）。
    static func merge<T>(_ items: [T],
                         name: (T) -> String,
                         author: (T) -> String,
                         source: (T) -> String) -> [Group<T>] {
        var slots: [MergeSlot<T>] = []
        var index: [String: Int] = [:]
        var authoredByTitle: [String: [Int]] = [:]

        let normalized: [(t: String, a: String)] = items.map { (normalizeTitle(name($0)), normalizeAuthor(author($0))) }

        let srcs = items.map(source)
        func add(_ i: Int, toSlot s: Int) {
            slots[s].items.append(items[i])
            let src = srcs[i]
            if !slots[s].sources.contains(src) { slots[s].sources.append(src) }
        }

        // 第一趟：有书名且有作者
        for (i, n) in normalized.enumerated() where !n.t.isEmpty && !n.a.isEmpty {
            let key = n.t + "|" + n.a
            if let s = index[key] {
                add(i, toSlot: s)
            } else {
                index[key] = slots.count
                authoredByTitle[n.t, default: []].append(slots.count)
                slots.append(MergeSlot(key: key, t: n.t, a: n.a, items: [], sources: [], first: i))
                add(i, toSlot: slots.count - 1)
            }
        }
        // 第二趟：作者空 → 同名唯一有作者分组则并入，否则「同名无作者」组；书名空 → 各自独立
        for (i, n) in normalized.enumerated() where n.t.isEmpty || n.a.isEmpty {
            if n.t.isEmpty {
                let key = "#\(i)"
                index[key] = slots.count
                slots.append(MergeSlot(key: key, t: "", a: n.a, items: [], sources: [], first: i))
                add(i, toSlot: slots.count - 1)
                continue
            }
            if let authored = authoredByTitle[n.t], authored.count == 1 {
                add(i, toSlot: authored[0])
                continue
            }
            let key = n.t + "|"
            if let s = index[key] {
                add(i, toSlot: s)
            } else {
                index[key] = slots.count
                slots.append(MergeSlot(key: key, t: n.t, a: "", items: [], sources: [], first: i))
                add(i, toSlot: slots.count - 1)
            }
        }
        return slots
            .sorted { $0.first < $1.first }
            .map { Group(key: $0.key, normalizedTitle: $0.t, normalizedAuthor: $0.a,
                         items: $0.items, sourceCount: $0.sources.count, firstIndex: $0.first) }
    }

    /// 相关档位：0 = 书名或作者与关键词全等；1 = 包含；2 = 其余
    static func tier(title: String, author: String, keyword: String) -> Int {
        let k = normalizeTitle(keyword)
        let ka = normalizeAuthor(keyword)
        guard !k.isEmpty else { return 2 }
        if title == k || (!author.isEmpty && author == ka) { return 0 }
        if title.contains(k) || (!author.isEmpty && !ka.isEmpty && author.contains(ka)) { return 1 }
        return 2
    }

    /// legado 式排序：档位升序 → 来源数降序 → 到达顺序
    static func ranked<T>(_ groups: [Group<T>], keyword: String) -> [Group<T>] {
        groups
            .map { ($0, tier(title: $0.normalizedTitle, author: $0.normalizedAuthor, keyword: keyword)) }
            .sorted { l, r in
                if l.1 != r.1 { return l.1 < r.1 }
                if l.0.sourceCount != r.0.sourceCount { return l.0.sourceCount > r.0.sourceCount }
                return l.0.firstIndex < r.0.firstIndex
            }
            .map { $0.0 }
    }
}

/// 搜索历史（UserDefaults 持久化，最新在前，去重，上限 30）
enum SearchHistoryLogic {
    static let limit = 30

    /// 记入一条关键词：去首尾空白，空串忽略；同词（忽略大小写/全半角）移到最前
    static func adding(_ keyword: String, to history: [String], limit: Int = limit) -> [String] {
        let k = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return history }
        let norm = k.precomposedStringWithCompatibilityMapping.lowercased()
        var out = history.filter { $0.precomposedStringWithCompatibilityMapping.lowercased() != norm }
        out.insert(k, at: 0)
        if out.count > limit { out = Array(out.prefix(limit)) }
        return out
    }
}

/// 书源分组 / 筛选 / 排序的纯逻辑（书源管理与搜索范围共用）
enum SourceGroupLogic {
    /// legado 分组分隔：英文/中文逗号、分号、顿号
    static func split(_ raw: String?) -> [String] {
        guard let raw, !raw.isEmpty else { return [] }
        let seps = CharacterSet(charactersIn: ",;，；、")
        var out: [String] = []
        for part in raw.components(separatedBy: seps) {
            let g = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if !g.isEmpty && !out.contains(g) { out.append(g) }
        }
        return out
    }

    /// 全部分组（按首次出现顺序去重）
    static func allGroups(_ raws: [String?]) -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        for r in raws { for g in split(r) where seen.insert(g).inserted { out.append(g) } }
        return out
    }

    static func contains(_ raw: String?, group: String) -> Bool {
        split(raw).contains(group)
    }

    /// 书源列表搜索框：名称 / 地址 / 分组 / 备注 任一包含（忽略大小写、全半角）
    static func matches(query: String, fields: [String]) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCompatibilityMapping.lowercased()
        guard !q.isEmpty else { return true }
        return fields.contains { $0.precomposedStringWithCompatibilityMapping.lowercased().contains(q) }
    }
}
