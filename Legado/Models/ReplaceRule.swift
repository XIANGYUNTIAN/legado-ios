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
        id = Self.int64(c, .id) ?? Int64(Date().timeIntervalSince1970 * 1000)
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
        if trimmed.hasPrefix("[") {
            return try decoder.decode([ReplaceRule].self, from: data)
        }
        if trimmed.hasPrefix("{") {
            return [try decoder.decode(ReplaceRule.self, from: data)]
        }
        throw RuleError.invalidSource("不是替换规则 JSON（需以 [ 或 { 开头）")
    }

    // MARK: - 作用范围

    private static func scopeItems(_ text: String?) -> [String] {
        guard let text else { return [] }
        return text
            .components(separatedBy: CharacterSet(charactersIn: ";；,，\n"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// 是否作用于该书：scope 为空视为全局；任一条目等于书名或包含于书源名/地址即命中；
    /// excludeScope 命中则排除。
    func applies(bookName: String, sourceName: String?, sourceUrl: String?) -> Bool {
        func hit(_ item: String) -> Bool {
            if item == bookName { return true }
            if let sourceName, !sourceName.isEmpty, item == sourceName { return true }
            if let sourceUrl, !sourceUrl.isEmpty,
               sourceUrl.localizedCaseInsensitiveContains(item) || item.localizedCaseInsensitiveContains(sourceUrl) {
                return true
            }
            return false
        }
        let includes = Self.scopeItems(scope)
        if !includes.isEmpty, !includes.contains(where: hit) { return false }
        if Self.scopeItems(excludeScope).contains(where: hit) { return false }
        return true
    }

    // MARK: - 执行

    /// 对文本执行替换。正则无效或 replacement 为 `@js:` 脚本（暂不支持）时原样返回。
    func apply(to text: String) -> String {
        guard !pattern.isEmpty, !text.isEmpty else { return text }
        if replacement.hasPrefix("@js:") { return text }
        guard isRegex else {
            return text.replacingOccurrences(of: pattern, with: replacement)
        }
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return text
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range,
                                              withTemplate: Self.javaTemplate(replacement))
    }

    /// Java replaceAll 的模板与 NSRegularExpression 基本一致（`$1`、`\$`），
    /// 仅把 Java 的 `${name}` 命名组引用保留原样（NSRegularExpression 同样支持）。
    private static func javaTemplate(_ template: String) -> String {
        template
    }

    /// 正则是否可编译（编辑页校验用）
    var isPatternValid: Bool {
        guard isRegex else { return !pattern.isEmpty }
        return (try? NSRegularExpression(pattern: pattern, options: [])) != nil
    }
}
