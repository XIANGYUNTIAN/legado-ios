import Foundation

/// 书内全文搜索的匹配逻辑（纯 Foundation，无 UI 依赖，可在 tools/book_search_harness 单独测试）。
///
/// - 不区分大小写、全角 / 半角（ＡＢＣ == abc、１２３ == 123）、拉丁字母变音符；
/// - 偏移一律是**正文**内的 UTF-16 偏移（与 SpeechController / PagePositionStore 的正文坐标一致，
///   不含阅读器注入的「章节名 + 两个换行」标题头），跳转时由阅读器自己加标题头长度；
/// - 上下文按「字」截取（不会把 emoji / 组合字符切成半个），换行折叠为空格，便于在结果行里单行显示。
struct BookTextSearchHit: Equatable, Identifiable {
    let chapter: Int
    /// 命中在正文中的起点（UTF-16）
    let offset: Int
    /// 命中长度（UTF-16）
    let length: Int
    /// 命中前的上下文（已折叠换行）
    let before: String
    /// 命中的原文（保留原文大小写 / 全半角）
    let match: String
    /// 命中后的上下文（已折叠换行）
    let after: String

    var id: String { "\(chapter):\(offset)" }
}

enum BookTextSearch {
    /// 关键词规范化：去首尾空白；空串返回 nil（不搜）
    static func normalizedQuery(_ raw: String) -> String? {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return q.isEmpty ? nil : q
    }

    static let compareOptions: String.CompareOptions = [.caseInsensitive, .widthInsensitive, .diacriticInsensitive]

    /// 在一章正文里找全部命中（不重叠，从左到右）。
    /// - Parameters:
    ///   - limit: 本章最多返回多少条（防止「的」这类关键词在长章里刷出上千条）
    ///   - context: 前后上下文各取多少个字（按字素簇计）
    static func find(_ query: String, in text: String, chapter: Int,
                     context: Int = 18, limit: Int = 200) -> [BookTextSearchHit] {
        guard let q = normalizedQuery(query), limit > 0, !text.isEmpty else { return [] }
        let ns = text as NSString
        var hits: [BookTextSearchHit] = []
        var searchFrom = 0
        while searchFrom < ns.length, hits.count < limit {
            let window = NSRange(location: searchFrom, length: ns.length - searchFrom)
            let found = ns.range(of: q, options: compareOptions, range: window)
            guard found.location != NSNotFound, found.length > 0 else { break }
            hits.append(makeHit(ns, found, chapter: chapter, context: context))
            searchFrom = found.location + found.length
        }
        return hits
    }

    /// 一章是否含关键词（只判断，不构造结果）
    static func contains(_ query: String, in text: String) -> Bool {
        guard let q = normalizedQuery(query) else { return false }
        return (text as NSString).range(of: q, options: compareOptions).location != NSNotFound
    }

    private static func makeHit(_ ns: NSString, _ found: NSRange, chapter: Int, context: Int) -> BookTextSearchHit {
        let before = contextBefore(ns, upTo: found.location, count: context)
        let after = contextAfter(ns, from: found.location + found.length, count: context)
        return BookTextSearchHit(chapter: chapter, offset: found.location, length: found.length,
                                 before: before, match: flatten(ns.substring(with: found)), after: after)
    }

    /// 命中前 count 个字（按字素簇回退，不切半个 emoji）
    static func contextBefore(_ ns: NSString, upTo location: Int, count: Int) -> String {
        guard location > 0, count > 0 else { return "" }
        var start = location
        var taken = 0
        while start > 0, taken < count {
            let r = ns.rangeOfComposedCharacterSequence(at: start - 1)
            start = r.location
            taken += 1
        }
        let text = flatten(ns.substring(with: NSRange(location: start, length: location - start)))
        return start > 0 ? "…" + text : text
    }

    /// 命中后 count 个字
    static func contextAfter(_ ns: NSString, from location: Int, count: Int) -> String {
        guard location < ns.length, count > 0 else { return "" }
        var end = location
        var taken = 0
        while end < ns.length, taken < count {
            let r = ns.rangeOfComposedCharacterSequence(at: end)
            end = r.location + r.length
            taken += 1
        }
        let text = flatten(ns.substring(with: NSRange(location: location, length: end - location)))
        return end < ns.length ? text + "…" : text
    }

    /// 换行 / 制表 / 连续空白折叠为单个空格（结果行单行显示）
    static func flatten(_ s: String) -> String {
        var out = ""
        var lastWasSpace = false
        for ch in s {
            if ch.isWhitespace || ch.isNewline {
                if !lastWasSpace { out.append(" ") }
                lastWasSpace = true
            } else {
                out.append(ch)
                lastWasSpace = false
            }
        }
        return out
    }

    /// 偏移所在段落的起点（UTF-16）：向前找最近的换行。点段朗读 / 段落书签用。
    static func paragraphStart(in text: String, at offset: Int) -> Int {
        let ns = text as NSString
        let clamped = min(max(offset, 0), ns.length)
        guard clamped > 0 else { return 0 }
        let r = ns.range(of: "\n", options: [.backwards, .literal], range: NSRange(location: 0, length: clamped))
        return r.location == NSNotFound ? 0 : r.location + 1
    }

    /// 正文按换行切段，带每段在正文中的起点（UTF-16）。滚动模式逐段渲染（长按段落）用；
    /// 段起点与 paragraphStart 的结果一致，可直接当滚动定位 id。空行保留（占一行高度，版面与整段 Text 一致）。
    static func lines(_ text: String) -> [(offset: Int, text: String)] {
        let ns = text as NSString
        var result: [(offset: Int, text: String)] = []
        var start = 0
        while start <= ns.length {
            let rest = NSRange(location: start, length: ns.length - start)
            let nl = ns.range(of: "\n", options: .literal, range: rest)
            let end = nl.location == NSNotFound ? ns.length : nl.location
            var line = ns.substring(with: NSRange(location: start, length: end - start))
            if line.hasSuffix("\r") { line.removeLast() }
            result.append((start, line))
            if nl.location == NSNotFound { break }
            start = end + 1
        }
        return result
    }

    /// 从偏移起取一小段摘录（书签列表显示用），跳过开头空白，折叠换行
    static func excerpt(of text: String, at offset: Int, count: Int = 40) -> String {
        let ns = text as NSString
        var start = min(max(offset, 0), ns.length)
        while start < ns.length, let scalar = Unicode.Scalar(ns.character(at: start)),
              CharacterSet.whitespacesAndNewlines.contains(scalar) {
            start += 1
        }
        let raw = contextAfter(ns, from: start, count: count)
        return raw.trimmingCharacters(in: .whitespaces)
    }
}
