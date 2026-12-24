import Foundation

/// 替换净化规则（对齐 legado `ReplaceRule` 实体，可直接导入安卓「阅读」导出的规则 JSON）
///
/// 字段语义：
/// - `scope`：作用范围，`;` 分隔的书名或书源地址/名称，空 = 全局；
/// - `excludeScope`：排除范围，命中则不生效；
/// - `scopeTitle` / `scopeContent`：作用于章节标题 / 正文；
/// - `isRegex`：正则替换（replacement 支持 `$1` 分组引用）；否则按纯文本替换。
struct ReplaceRule: Codable, Identifiable, Equatable {
    var id: Int64
    var name: String
    var group: String?
    var pattern: String
    var replacement: String
    var scope: String?
    var scopeTitle: Bool
    var scopeContent: Bool
    var excludeScope: String?
    var isEnabled: Bool
    var isRegex: Bool
    var timeoutMillisecond: Int64
    var order: Int
    /// 原始 JSON 里是否显式带了 id（不参与编码）。导入时只对显式带 id 的规则按 id 去重，
    /// 缺 id 的规则一律视为新规则，避免同一毫秒生成的相同 id 把整批规则塌成 1 条。
    var hasExplicitId: Bool = true

    init(id: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
         name: String = "",
         group: String? = nil,
         pattern: String = "",
         replacement: String = "",
         scope: String? = nil,
         scopeTitle: Bool = false,
         scopeContent: Bool = true,
         excludeScope: String? = nil,
         isEnabled: Bool = true,
         isRegex: Bool = true,
         timeoutMillisecond: Int64 = 3000,
         order: Int = 0) {
        self.id = id
        self.name = name
        self.group = group
        self.pattern = pattern
        self.replacement = replacement
        self.scope = scope
        self.scopeTitle = scopeTitle
        self.scopeContent = scopeContent
        self.excludeScope = excludeScope
        self.isEnabled = isEnabled
        self.isRegex = isRegex
        self.timeoutMillisecond = timeoutMillisecond
        self.order = order
    }

    enum CodingKeys: String, CodingKey {
        case id, name, group, pattern, replacement, scope, scopeTitle, scopeContent
        case excludeScope, isEnabled, isRegex, timeoutMillisecond, order
    }

    /// 宽松解码：安卓导出的数字/布尔字段偶尔是字符串，缺字段按 legado 默认值补齐
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let explicit = Self.int64(c, .id) {
            id = explicit
            hasExplicitId = true
        } else {
            // 占位，`decode(from:)` / 导入时会按「基准毫秒 + 序号」重新分配唯一 id
            id = Int64(Date().timeIntervalSince1970 * 1000)
            hasExplicitId = false
        }
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        group = try? c.decodeIfPresent(String.self, forKey: .group)
        pattern = (try? c.decodeIfPresent(String.self, forKey: .pattern)) ?? ""
        replacement = (try? c.decodeIfPresent(String.self, forKey: .replacement)) ?? ""
        scope = try? c.decodeIfPresent(String.self, forKey: .scope)
        scopeTitle = Self.bool(c, .scopeTitle) ?? false
        scopeContent = Self.bool(c, .scopeContent) ?? true
        excludeScope = try? c.decodeIfPresent(String.self, forKey: .excludeScope)
        isEnabled = Self.bool(c, .isEnabled) ?? true
        isRegex = Self.bool(c, .isRegex) ?? true
        timeoutMillisecond = Self.int64(c, .timeoutMillisecond) ?? 3000
        order = Int(Self.int64(c, .order) ?? 0)
    }

    /// 相等比较忽略 hasExplicitId（它只是导入时的临时标记）
    static func == (lhs: ReplaceRule, rhs: ReplaceRule) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name && lhs.group == rhs.group
            && lhs.pattern == rhs.pattern && lhs.replacement == rhs.replacement
            && lhs.scope == rhs.scope && lhs.scopeTitle == rhs.scopeTitle
            && lhs.scopeContent == rhs.scopeContent && lhs.excludeScope == rhs.excludeScope
            && lhs.isEnabled == rhs.isEnabled && lhs.isRegex == rhs.isRegex
            && lhs.timeoutMillisecond == rhs.timeoutMillisecond && lhs.order == rhs.order
    }

    private static func int64(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> Int64? {
        if let v = try? c.decodeIfPresent(Int64.self, forKey: key) { return v }
        if let v = try? c.decodeIfPresent(Double.self, forKey: key) { return Int64(v) }
        if let s = try? c.decodeIfPresent(String.self, forKey: key) { return Int64(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    private static func bool(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> Bool? {
        if let v = try? c.decodeIfPresent(Bool.self, forKey: key) { return v }
        if let v = try? c.decodeIfPresent(Int.self, forKey: key) { return v != 0 }
        if let s = try? c.decodeIfPresent(String.self, forKey: key) {
            switch s.lowercased() {
            case "true", "1": return true
            case "false", "0": return false
            default: return nil
            }
        }
        return nil
    }

    var displayName: String {
        name.isEmpty ? pattern : name
    }

    /// 解析规则 JSON：单个对象或数组
    static func decode(from text: String) throws -> [ReplaceRule] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8) else {
            throw RuleError.invalidSource("文本编码无效")
        }
        let decoder = JSONDecoder()
        var rules: [ReplaceRule]
        if trimmed.hasPrefix("[") {
            rules = try decoder.decode([ReplaceRule].self, from: data)
        } else if trimmed.hasPrefix("{") {
            rules = [try decoder.decode(ReplaceRule.self, from: data)]
        } else {
            throw RuleError.invalidSource("不是替换规则 JSON（需以 [ 或 { 开头）")
        }
        assignMissingIds(&rules)
        return rules
    }

    /// 给缺 id 的规则分配「基准毫秒 + 序号」，并避开 `reserved` 与本批显式 id，保证互不相同
    static func assignMissingIds(_ rules: inout [ReplaceRule], avoiding reserved: Set<Int64> = []) {
        var used = reserved
        for rule in rules where rule.hasExplicitId { used.insert(rule.id) }
        var next = Int64(Date().timeIntervalSince1970 * 1000)
        for index in rules.indices where !rules[index].hasExplicitId {
            while used.contains(next) { next += 1 }
            rules[index].id = next
            used.insert(next)
            next += 1
        }
    }

    // MARK: - 作用范围

    /// 拆分范围条目：legado 用 `,` / `;` 分隔（兼容全角与换行）
    static func scopeItems(_ text: String?) -> [String] {
        guard let text else { return [] }
        return text
            .components(separatedBy: CharacterSet(charactersIn: ";；,，\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// 规范化 URL：去空白、小写、去 `#` 后的书源注释、去尾斜杠
    static func normalizedScopeURL(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hash = t.firstIndex(of: "#") { t = String(t[..<hash]) }
        return BookSource.normalizedURL(t)
    }

    /// 提取 host（小写、去 `www.` 前缀与端口）。条目可以是完整 URL，也可以是裸域名
    /// （如 `www.example.com` / `example.com/path`）；不像域名的条目返回 nil。
    static func scopeHost(_ s: String) -> String? {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let hash = t.firstIndex(of: "#") { t = String(t[..<hash]) }
        guard !t.isEmpty, !t.contains(" ") else { return nil }
        if !t.contains("://") {
            // 裸域名：至少要有一个点，且点不在首尾（排除 "com"、"www"、".cn" 这类片段）
            guard t.contains("."), !t.hasPrefix("."), !t.hasSuffix(".") else { return nil }
            t = "http://" + t
        }
        guard var host = URLComponents(string: t)?.host?.lowercased(), !host.isEmpty else { return nil }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        guard host.contains(".") || host == "localhost" else { return nil }
        return host
    }

    /// 单个范围条目是否命中当前书 / 书源（精确匹配，不再做子串包含）：
    /// - 与书名全等，或与书源名全等；
    /// - 条目是 URL / 域名：规范化后与书源地址全等，或两者 host 全等（忽略 www.）。
    static func scopeItem(_ item: String, matchesBook bookName: String,
                          sourceName: String?, sourceUrl: String?) -> Bool {
        if !bookName.isEmpty, item == bookName { return true }
        if let sourceName, !sourceName.isEmpty, item == sourceName { return true }
        guard let sourceUrl, !sourceUrl.isEmpty else { return false }
        let normalizedItem = normalizedScopeURL(item)
        if !normalizedItem.isEmpty, normalizedItem == normalizedScopeURL(sourceUrl) { return true }
        if let itemHost = scopeHost(item), let sourceHost = scopeHost(sourceUrl), itemHost == sourceHost {
            return true
        }
        return false
    }

    /// 是否作用于该书：scope 为空视为全局；任一条目命中（见 `scopeItem`）即生效；
    /// excludeScope 任一条目命中则排除。
    func applies(bookName: String, sourceName: String?, sourceUrl: String?) -> Bool {
        let hit: (String) -> Bool = { item in
            Self.scopeItem(item, matchesBook: bookName, sourceName: sourceName, sourceUrl: sourceUrl)
        }
        let includes = Self.scopeItems(scope)
        if !includes.isEmpty, !includes.contains(where: hit) { return false }
        if Self.scopeItems(excludeScope).contains(where: hit) { return false }
        return true
    }

    // MARK: - 执行

    /// 已编译正则缓存（按 pattern 字符串缓存；编辑规则改了 pattern 自然换 key，等于失效）。
    /// NSCache 与 NSRegularExpression 都是线程安全的，可在后台线程使用。
    private final class RegexBox {
        let regex: NSRegularExpression?
        init(_ regex: NSRegularExpression?) { self.regex = regex }
    }

    private static let regexCache: NSCache<NSString, RegexBox> = {
        let cache = NSCache<NSString, RegexBox>()
        cache.countLimit = 512
        return cache
    }()

    /// 取（或编译并缓存）pattern 对应的正则；无效正则缓存为 nil，避免反复编译失败
    static func compiledRegex(for pattern: String) -> NSRegularExpression? {
        let key = pattern as NSString
        if let box = regexCache.object(forKey: key) { return box.regex }
        let regex = try? NSRegularExpression(pattern: pattern, options: [])
        regexCache.setObject(RegexBox(regex), forKey: key)
        return regex
    }

    /// 本规则的已编译正则（非正则规则返回 nil）
    var compiledRegex: NSRegularExpression? {
        isRegex ? Self.compiledRegex(for: pattern) : nil
    }

    /// 有效超时（毫秒）：<= 0 时按 legado 默认 3000ms
    var effectiveTimeoutMillisecond: Int64 {
        timeoutMillisecond > 0 ? timeoutMillisecond : 3000
    }

    /// 替换结果
    enum ApplyOutcome {
        case replaced(String)
        case unchanged
        case timedOut
    }

    /// 带时间预算执行替换（对齐 legado ReplaceRule.timeoutMillisecond）。
    /// 正则用 `enumerateMatches(.reportProgress)` 逐次检查截止时间，超时立即停止并返回 `.timedOut`，
    /// 调用方应跳过该规则（原文不变）。`regex` 可传入预编译好的正则。
    func applyWithBudget(to text: String, regex precompiled: NSRegularExpression? = nil) -> ApplyOutcome {
        guard !pattern.isEmpty, !text.isEmpty else { return .unchanged }
        if replacement.hasPrefix("@js:") { return .unchanged }
        guard isRegex else {
            return .replaced(text.replacingOccurrences(of: pattern, with: replacement))
        }
        guard let regex = precompiled ?? compiledRegex else { return .unchanged }

        let deadline = Date().addingTimeInterval(Double(effectiveTimeoutMillisecond) / 1000)
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        var matches: [NSTextCheckingResult] = []
        var timedOut = false
        regex.enumerateMatches(in: text, options: [.reportProgress], range: fullRange) { result, _, stop in
            if Date() > deadline {
                timedOut = true
                stop.pointee = true
                return
            }
            if let result { matches.append(result) }
        }
        if timedOut { return .timedOut }
        if matches.isEmpty { return .unchanged }

        let template = Self.javaTemplate(replacement)
        var output = ""
        output.reserveCapacity(text.utf16.count)
        var cursor = 0
        for match in matches {
            let range = match.range
            guard range.location != NSNotFound, range.location >= cursor else { continue }
            if range.location > cursor {
                output += nsText.substring(with: NSRange(location: cursor, length: range.location - cursor))
            }
            output += regex.replacementString(for: match, in: text, offset: 0, template: template)
            cursor = range.location + range.length
        }
        if cursor < nsText.length {
            output += nsText.substring(from: cursor)
        }
        return .replaced(output)
    }

    /// 对文本执行替换。正则无效、超时或 replacement 为 `@js:` 脚本（暂不支持）时原样返回。
    func apply(to text: String) -> String {
        switch applyWithBudget(to: text) {
        case .replaced(let output): return output
        case .unchanged, .timedOut: return text
        }
    }

    /// Java replaceAll 的模板与 NSRegularExpression 基本一致（`$1`、`\$`），
    /// 仅把 Java 的 `${name}` 命名组引用保留原样（NSRegularExpression 同样支持）。
    private static func javaTemplate(_ template: String) -> String {
        template
    }

    /// 正则是否可编译（编辑页 / 列表行校验用，走缓存，不会每次渲染都编译）
    var isPatternValid: Bool {
        guard isRegex else { return !pattern.isEmpty }
        return Self.compiledRegex(for: pattern) != nil
    }
}
