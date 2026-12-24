import Foundation
import SwiftSoup

// MARK: - 抽取器（对应 legado Element 取值方式）

/// legado 规则尾部的抽取器关键字。
/// `attr(String)` 承载任意属性名（如 `a[data-bid]@data-bid`、`@onclick`）——
/// legado 对未知关键字按属性名处理，这里显式建模。
enum HtmlExtractor {
    case text
    case html
    case ownText
    case allText
    case textNodes
    /// legado `all`：元素 outerHtml 原样（不删 script / style）
    case all
    case href
    case src
    case srcset
    case dataSrc
    case className
    case id
    case tag
    case alt
    case title
    case attr(String)

    /// 关键字 → 抽取器。与 legado help/JsEncodeUtils 的常用取值对齐。
    static let table: [String: HtmlExtractor] = [
        "text": .text,
        "html": .html,
        "owntext": .ownText,
        "own_text": .ownText,
        "alltext": .allText,
        "all_text": .allText,
        "textnodes": .textNodes,
        "text_nodes": .textNodes,
        "all": .all,
        "href": .href,
        "src": .src,
        "srcset": .srcset,
        "data-src": .dataSrc,
        "datasrc": .dataSrc,
        "data_src": .dataSrc,
        "class": .className,
        "classname": .className,
        "id": .id,
        "tag": .tag,
        "tagname": .tag,
        "alt": .alt,
        "title": .title,
    ]

    /// 已知关键字判断（不含任意属性名路径）
    static func keyword(_ word: String) -> HtmlExtractor? {
        table[word.lowercased()]
    }
}

// MARK: - 翻译错误

enum CssTranslateError: LocalizedError {
    case emptyRule
    case invalidSegment(String)
    case selectError(String)

    var errorDescription: String? {
        switch self {
        case .emptyRule:
            return "CSS 规则串为空"
        case .invalidSegment(let segment):
            return "无法解析的 CSS 规则段：\(segment)"
        case .selectError(let selector):
            return "CSS 选择器无效：\(selector)"
        }
    }
}

// MARK: - 翻译结果

/// legado 默认（JSoup）规则 → SwiftSoup 可执行选择器链 + 段级索引 + 抽取器。
///
/// legado 规则段按 `@` 切分（括号 / 引号内的 `@` 不切），每段是一个选择器（可带索引后缀），
/// 最后一段可能是抽取器关键字或属性名。段与段之间是「对上一步每个元素分别选择」的链式语义。
struct CssTranslation {
    struct Segment {
        /// SwiftSoup 选择器；空串表示无选择器（保留当前元素集，仅做索引）
        var selector: String = ""
        /// legado `children`：取每个元素的直接子元素
        var childrenOnly = false
        /// 段级索引（legado `.N` / `!N` / `[N]` / `[a:b:c]` / `[!N,M]`）
        var index: IndexSpec?
    }

    /// 索引规格（对应 legado AnalyzeByJSoup.ElementsSingle 的 indexDefault / indexs / split）
    struct IndexSpec {
        /// true = 排除这些位置（`!` 写法），false = 只取这些位置
        var exclude = false
        var items: [IndexItem] = []
    }

    enum IndexItem {
        /// 单个位置（负数从末尾计）
        case index(Int)
        /// 区间 start:end:step（缺省端点为 nil；step 可为负，按 legado 规则归一）
        case range(Int?, Int?, Int)
    }

    var segments: [Segment] = []
    var extractor: HtmlExtractor = .text
    /// 是否显式指定了抽取器（决定无选择器时能否直接对当前元素取值）
    var hasExplicitExtractor = false
    /// 是否只有抽取器、没有任何选择器（如 `@text` / `text` / `@onclick`）
    var isExtractorOnly: Bool {
        segments.allSatisfy { $0.selector.isEmpty && !$0.childrenOnly && $0.index == nil } && hasExplicitExtractor
    }
}

// MARK: - 翻译器

/// legado AnalyzeByJSoup 的 iOS 复刻。
///
/// 2026-12 对齐（参考小浣熊阅读 HTMLRuleEvaluator 与 legado AnalyzeByJSoup.findIndexSet）：
/// - 索引新写法 `li[0]` / `li[-1]` / `li[1,3]` / `li[1:5]` / `li[1:5:2]` / `li[!0]` / `li[1:]`；
/// - 索引旧写法 `tag.li.0` / `tag.li.-1` / `tag.li.0:2:4`（多个位置）/ `tag.li!0:1`（排除多个）；
/// - 索引按「每个父元素」分别应用（legado getElements 对上一步每个元素单独 getElementsSingle）；
/// - 前缀 `children` / `class.` / `tag.` / `id.` / `text.`（含本文元素 → `:containsOwn`）；
/// - `@css:` 前缀为纯 CSS：容器整串 select，字段按最后一个 `@` 切出抽取器（不做 legado 索引解析）。
enum LegadoCssTranslator {

    // MARK: 入口

    /// 翻译 legado 规则体（已剥掉 `@css:` / `@@` 前缀）。
    /// - Parameters:
    ///   - forElements: 容器规则（bookList / chapterList）——纯选择器链，无抽取器语义。
    ///   - pureCss: 原规则带 `@css:` 前缀（legado isCss）——选择器按标准 CSS 原样执行。
    static func translate(_ body: String, forElements: Bool = false, pureCss: Bool = false) throws -> CssTranslation {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { throw CssTranslateError.emptyRule }

        var result = CssTranslation()

        if pureCss {
            // legado isCss：容器 → temp.select(整串)；字段 → lastIndexOf('@') 切出抽取器
            if forElements {
                result.segments = [CssTranslation.Segment(selector: trimmed)]
                return result
            }
            if let at = trimmed.lastIndex(of: "@") {
                let selector = String(trimmed[..<at]).trimmingCharacters(in: .whitespacesAndNewlines)
                let last = String(trimmed[trimmed.index(after: at)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if let extractor = parseExtractorSegment(last) {
                    if !selector.isEmpty { result.segments = [CssTranslation.Segment(selector: selector)] }
                    result.extractor = extractor
                    result.hasExplicitExtractor = true
                    return result
                }
            }
            result.segments = [CssTranslation.Segment(selector: trimmed)]
            return result
        }

        // `@` 平衡切分：`a[href*=@]`、`:contains(@)` 中的 @ 不切（对应 RuleAnalyzer.splitRule("@")）
        let parts = RuleSplitter.splitBalanced(trimmed, by: "@")

        for (index, rawPart) in parts.enumerated() {
            let part = rawPart.trimmingCharacters(in: .whitespacesAndNewlines)
            if part.isEmpty { continue }   // 前导空段（如 `@text` 切分后首段为空）

            let isLast = index == parts.count - 1

            // 容器规则：所有段都是选择器
            if forElements {
                result.segments.append(parseSelectorSegment(part))
                continue
            }

            // 字段规则：最后一段可能是抽取器 / 属性名
            if isLast, let extractor = parseExtractorSegment(part) {
                result.extractor = extractor
                result.hasExplicitExtractor = true
                continue
            }
            result.segments.append(parseSelectorSegment(part))
        }

        if result.segments.isEmpty && !result.hasExplicitExtractor {
            throw CssTranslateError.emptyRule
        }
        return result
    }

    /// 判断规则是否「看起来不是 CSS」（JSON / 正则 / JS / 模板），翻译前分流用。
    static func looksLikeNonCss(_ rule: String) -> Bool {
        let t = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = t.lowercased()
        if lower.hasPrefix("@css:") || lower.hasPrefix("@@") { return false }
        if lower.hasPrefix("@xpath:") { return true }
        if lower.hasPrefix("@json:") { return true }
        if lower.hasPrefix("@js:") || lower.hasPrefix("<js>") { return true }
        if lower.hasPrefix("@get:") || lower.hasPrefix("@put:") { return true }
        if t.hasPrefix(":") { return true }   // legado allInOne 正则（`:regex`）
        if t.hasPrefix("$.") || t.hasPrefix("$[") { return true }
        if t.hasPrefix("/") || t.hasPrefix("//") { return true }
        if t.contains("{{") { return true }
        return false
    }

    // MARK: 段解析

    /// 最后一段解析为抽取器：已知关键字 → 关键字抽取器；纯属性名形态（字母数字连字符）→ 属性抽取器。
    private static func parseExtractorSegment(_ part: String) -> HtmlExtractor? {
        if let keyword = HtmlExtractor.keyword(part) { return keyword }
        // 属性名形态：仅 [A-Za-z0-9_-]，且不含选择器特征字符（避免把 `.foo`、`#x`、`tag.a` 当属性）
        // `abs:href` 形态（Jsoup 绝对地址取值）也按属性处理
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        let name = part.lowercased().hasPrefix("abs:") ? String(part.dropFirst(4)) : part
        if name.rangeOfCharacter(from: allowed.inverted) == nil, !name.isEmpty {
            return .attr(part)
        }
        return nil
    }

    /// 选择器段解析：先剥离索引后缀（legado findIndexSet），再翻译 `children` / `class.` / `tag.` / `id.` / `text.` 前缀。
    static func parseSelectorSegment(_ part: String) -> CssTranslation.Segment {
        var segment = CssTranslation.Segment()
        let parsed = splitIndex(part)
        var base = parsed.0
        segment.index = parsed.1

        // 后缀剥离后可能残留尾点（legado 写法 `tag.p.!-1` 剥离 `!-1` 后剩 `tag.p.`）
        while base.hasSuffix(".") {
            base = String(base.dropLast())
        }
        base = base.trimmingCharacters(in: .whitespacesAndNewlines)

        if base.isEmpty {
            // 纯索引段（如 `[0]`、`.1`）：对当前元素集取位置
            return segment
        }
        if base == "children" {
            segment.childrenOnly = true
            return segment
        }
        segment.selector = translateSelector(base)
        return segment
    }

    /// 剥离段尾索引，返回（选择器部分，索引规格）。无索引时规格为 nil。
    ///
    /// 新写法 `[...]`：方括号内只含 `!-0123456789:, ` 才视为索引（`[data-id]` / `[href=1]` 等属性选择器不受影响）；
    /// 旧写法：自尾部逆向读取「数字 / 负号 / `:`」直到遇到 `.` 或 `!`（legado findIndexSet 原本写法）。
    static func splitIndex(_ raw: String) -> (String, CssTranslation.IndexSpec?) {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return (value, nil) }

        // ① 新写法 [index...]
        if value.hasSuffix("]"), let open = value.lastIndex(of: "[") {
            var content = String(value[value.index(after: open)..<value.index(before: value.endIndex)])
                .trimmingCharacters(in: .whitespaces)
            let allowed = CharacterSet(charactersIn: "!-0123456789:, ")
            if !content.isEmpty, content.rangeOfCharacter(from: allowed.inverted) == nil,
               content.rangeOfCharacter(from: CharacterSet.decimalDigits) != nil || content.contains(":") {
                var spec = CssTranslation.IndexSpec()
                if content.hasPrefix("!") {
                    spec.exclude = true
                    content.removeFirst()
                }
                var valid = true
                for piece in content.split(separator: ",", omittingEmptySubsequences: true) {
                    if let item = parseIndexItem(String(piece)) {
                        spec.items.append(item)
                    } else {
                        valid = false
                        break
                    }
                }
                if valid, !spec.items.isEmpty {
                    let head = String(value[..<open])
                    return (head, spec)
                }
            }
        }

        // ② 旧写法：`.N` / `!N` / `.N:M:K` / `!N:M`（逆向扫描，与 legado 一致）
        let chars = Array(value)
        var cursor = chars.count - 1
        var digits = ""
        var negative = false
        var collected: [Int] = []
        while cursor >= 0 {
            let c = chars[cursor]
            if c == " " { cursor -= 1; continue }
            if c.isASCII, c.isNumber {
                digits = String(c) + digits
            } else if c == "-" {
                negative = true
            } else if c == "!" || c == "." || c == ":" {
                guard let number = Int(digits) else { break }
                collected.append(negative ? -number : number)
                if c != ":" {
                    // legado indexDefault 逆序压入，取用时再逆回原顺序
                    let spec = CssTranslation.IndexSpec(
                        exclude: c == "!",
                        items: collected.reversed().map { .index($0) }
                    )
                    return (String(chars[0..<cursor]), spec)
                }
                digits = ""
                negative = false
            } else {
                break
            }
            cursor -= 1
        }
        return (value, nil)
    }

    /// `N` / `a:b` / `a:b:c`（端点可省略）→ IndexItem
    private static func parseIndexItem(_ source: String) -> CssTranslation.IndexItem? {
        let values = source.split(separator: ":", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        if values.count == 1 {
            guard let index = Int(values[0]) else { return nil }
            return .index(index)
        }
        guard (2...3).contains(values.count) else { return nil }
        if !values[0].isEmpty && Int(values[0]) == nil { return nil }
        if !values[1].isEmpty && Int(values[1]) == nil { return nil }
        let start = values[0].isEmpty ? nil : Int(values[0])
        let end = values[1].isEmpty ? nil : Int(values[1])
        let step = values.count == 3 ? (Int(values[2]) ?? 1) : 1
        return .range(start, end, step == 0 ? 1 : step)
    }

    /// legado 记法 → 标准 CSS（对应 getElementsSingle 的 `rules = beforeRule.split(".")` 分支）：
    /// - `tag.a` → `a`；`id.bar` → `[id="bar"]`（容忍 id 含特殊字符）
    /// - `class.foo` → `.foo`；`class.a b` → `.a.b`（Jsoup getElementsByClass 对多类名的近似，参考小浣熊）
    /// - `text.下一页` → `:containsOwn(下一页)`（Jsoup getElementsContainingOwnText）
    /// - 其余（`.foo`、`#x`、`a[data-bid]`、`.a li b`）原样透传
    private static func translateSelector(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        func secondPart(_ prefixLength: Int) -> String {
            // legado 只取 split(".") 的第二段
            let rest = String(s.dropFirst(prefixLength))
            return rest.components(separatedBy: ".").first ?? rest
        }
        if s.hasPrefix("tag.") {
            return secondPart(4)
        }
        if s.hasPrefix("class.") {
            let tokens = secondPart(6).split(whereSeparator: { $0 == " " || $0 == "\t" })
                .map(String.init).filter { !$0.isEmpty }
            guard !tokens.isEmpty else { return s }
            return tokens.map { "." + $0 }.joined()
        }
        if s.hasPrefix("id.") {
            let id = secondPart(3).replacingOccurrences(of: "\"", with: "\\\"")
            return "[id=\"\(id)\"]"
        }
        if s.hasPrefix("text.") {
            // text. 的值可能含 `.`（如「下一页.」），整段保留
            let text = String(s.dropFirst(5))
            return ":containsOwn(\(text))"
        }
        return s
    }

    // MARK: 求值

    /// 按翻译结果在根元素内逐段选择，返回最终元素集。
    /// 根可以是 Document（整页）或 Element（per-element）。
    static func elements(_ translation: CssTranslation, root: Element) throws -> [Element] {
        var current: [Element] = [root]
        for segment in translation.segments {
            var next: [Element] = []
            for element in current {
                // 每个父元素单独选择 + 单独索引（legado 语义：`class.list@tag.li.0` 取每个 list 的首个 li）
                var selected: [Element]
                if segment.childrenOnly {
                    selected = Array(element.children())
                } else if segment.selector.isEmpty {
                    selected = [element]
                } else {
                    // SwiftSoup select 抛异常时返回空（与现有调用点一致）
                    selected = (try? element.select(segment.selector)).map { Array($0) } ?? []
                }
                if let index = segment.index {
                    selected = apply(index, to: selected)
                }
                next.append(contentsOf: selected)
            }
            // 去重保序（跨父元素选择可能重复命中同一节点）
            var seen = Set<ObjectIdentifier>()
            var unique: [Element] = []
            for element in next where seen.insert(ObjectIdentifier(element)).inserted {
                unique.append(element)
            }
            current = unique
            if current.isEmpty { return [] }
        }
        return current
    }

    /// 应用索引规格（对应 legado getElementsSingle 尾部的 indexSet 计算；区间越界钳制规则与 legado 一致）
    static func apply(_ spec: CssTranslation.IndexSpec, to elements: [Element]) -> [Element] {
        guard !spec.items.isEmpty, !elements.isEmpty else { return spec.exclude ? elements : [] }
        let count = elements.count
        var indexes: [Int] = []
        func append(_ index: Int) {
            let resolved = index < 0 ? count + index : index
            if resolved >= 0, resolved < count, !indexes.contains(resolved) { indexes.append(resolved) }
        }
        for item in spec.items {
            switch item {
            case .index(let index):
                append(index)
            case .range(let rawStart, let rawEnd, let rawStep):
                var start = rawStart ?? 0
                var end = rawEnd ?? (count - 1)
                if start < 0 { start += count }
                if end < 0 { end += count }
                if (start < 0 && end < 0) || (start >= count && end >= count) { continue }
                start = min(max(start, 0), count - 1)
                end = min(max(end, 0), count - 1)
                if start == end || rawStep >= count {
                    append(start)
                    continue
                }
                let normalized: Int
                if rawStep > 0 {
                    normalized = rawStep
                } else if -rawStep < count {
                    normalized = rawStep + count
                } else {
                    normalized = 1
                }
                let step = max(normalized, 1)
                if end > start {
                    var cursor = start
                    while cursor <= end { append(cursor); cursor += step }
                } else {
                    // a > b：倒序（legado `[-1:0]` 取法）
                    var cursor = start
                    while cursor >= end { append(cursor); cursor -= step }
                }
            }
        }
        if spec.exclude {
            let excluded = Set(indexes)
            return elements.enumerated().compactMap { excluded.contains($0.offset) ? nil : $0.element }
        }
        return indexes.map { elements[$0] }
    }
}
