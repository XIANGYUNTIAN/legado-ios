import Foundation

/// JSONPath 求值（对应 Android 端 AnalyzeByJSonPath，底层 Jayway JsonPath 的常用子集）
///
/// 支持：
/// - `$.a.b` / `a.b`（无 `$` 前缀等价于 `$.`，Jayway 语义）/ `@.a`（相对当前节点）
/// - `['a']` / `["a"]` / `['a','b']`（多键）
/// - `[0]` / `[-1]`（负索引从末尾计）/ `[0,2]`（多索引）/ `[1:3]` / `[-2:]` / `[::2]`（切片）
/// - `[*]` / `.*`（通配：数组成员或字典全部值）
/// - `..a` / `..[0]` / `..*`（递归下降）
/// - 过滤器 `[?(@.k)]` / `[?(@.k == 'v')]` / `!= > < >= <=` / `=~ /re/i`，可用 `&&` / `||` 组合
/// - 脚本索引 `[(@.length-1)]`
/// - 尾部函数 `.length()` / `.size()`
///
/// 2026-12 扩充（参考小浣熊阅读 JSONPathEvaluator 与 Jayway 语义）：
/// 旧实现仅支持 `.key` / `[n]` / `[*]` / `..key`，负索引、切片、过滤器、多键在流通书源中很常见
/// （如 `$.data[-1]`、`$.list[?(@.type==1)]`），此前一律返回空。
enum JsonPath {

    // MARK: 公开入口

    static func evaluate(_ path: String, root: Any) -> Any? {
        var text = path.trimmingCharacters(in: .whitespacesAndNewlines)
        var lengthCall = false
        for suffix in [".length()", ".size()"] where text.hasSuffix(suffix) {
            lengthCall = true
            text = String(text.dropLast(suffix.count))
        }
        guard let tokens = tokenize(text) else { return nil }

        var current: [Any] = [root]
        for token in tokens {
            current = apply(token, to: current)
            if current.isEmpty { break }
        }

        if lengthCall {
            if current.count == 1 {
                if let list = current[0] as? [Any] { return NSNumber(value: list.count) }
                if let dict = current[0] as? [String: Any] { return NSNumber(value: dict.count) }
                if let string = current[0] as? String { return NSNumber(value: string.count) }
            }
            return NSNumber(value: current.count)
        }
        if current.isEmpty { return nil }
        // Jayway 语义：不定路径（`..` 递归 / `*` 通配 / 过滤器 / 切片 / 多键多索引）**恒返回列表**，
        // 哪怕只命中一个值。影视采集源普遍写 `$..vod_play_url` + `@js: res=String(result[0])`：
        // 旧实现命中一条时解包成字符串，`result[0]` 取到的是首字符（"第"），整张目录变成一集空地址。
        if current.count == 1 && !tokens.contains(where: isIndefinite) { return current[0] }
        return current
    }

    /// 该 token 是否让路径成为 Jayway「不定路径」（结果恒为列表）
    private static func isIndefinite(_ token: Token) -> Bool {
        switch token {
        case .descend, .wildcard, .filter, .slice: return true
        case .keys(let names): return names.count > 1
        case .indexes(let list): return list.count > 1
        case .key: return false
        }
    }

    // MARK: 词法

    private indirect enum Token {
        case key(String)
        case keys([String])
        case wildcard
        case indexes([Int])
        case slice(Int?, Int?, Int)
        case filter(String)
        /// `..` 递归下降，作用于紧随其后的 token
        case descend(Token)
    }

    private static func tokenize(_ path: String) -> [Token]? {
        let chars = Array(path)
        var index = 0
        var tokens: [Token] = []

        // 根 / 相对前缀
        if index < chars.count, chars[index] == "$" || chars[index] == "@" {
            index += 1
        }

        func readName() -> String {
            var name = ""
            while index < chars.count, chars[index] != ".", chars[index] != "[" {
                name.append(chars[index])
                index += 1
            }
            return name.trimmingCharacters(in: .whitespaces)
        }

        func readBracket() -> Token? {
            // chars[index] == "["
            guard let close = matchingBracket(chars, from: index) else { return nil }
            let inner = String(chars[(index + 1)..<close]).trimmingCharacters(in: .whitespaces)
            index = close + 1
            return bracketToken(inner)
        }

        while index < chars.count {
            let c = chars[index]
            if c == "." {
                if index + 1 < chars.count, chars[index + 1] == "." {
                    index += 2
                    var next: Token?
                    if index < chars.count, chars[index] == "[" {
                        next = readBracket()
                    } else if index < chars.count, chars[index] == "*" {
                        index += 1
                        next = .wildcard
                    } else {
                        let name = readName()
                        next = name.isEmpty ? nil : .key(name)
                    }
                    guard let next else { return nil }
                    tokens.append(.descend(next))
                    continue
                }
                index += 1
                if index < chars.count, chars[index] == "*" {
                    index += 1
                    tokens.append(.wildcard)
                    continue
                }
                if index < chars.count, chars[index] == "[" { continue }
                let name = readName()
                if name.isEmpty { continue }
                tokens.append(.key(name))
                continue
            }
            if c == "[" {
                guard let token = readBracket() else { return nil }
                tokens.append(token)
                continue
            }
            // 无 `$` 前缀的首段裸名（Jayway 自动补 `$.`）
            let name = readName()
            if name.isEmpty { index += 1; continue }
            tokens.append(name == "*" ? .wildcard : .key(name))
        }
        return tokens
    }

    /// 找到与 `[` 配对的 `]`（跳过引号与圆括号内部，过滤器表达式里可能含 `]`）
    private static func matchingBracket(_ chars: [Character], from start: Int) -> Int? {
        var depth = 0
        var paren = 0
        var quote: Character?
        var index = start
        while index < chars.count {
            let c = chars[index]
            if let q = quote {
                if c == "\\" { index += 2; continue }
                if c == q { quote = nil }
            } else if c == "'" || c == "\"" {
                quote = c
            } else if c == "(" {
                paren += 1
            } else if c == ")" {
                paren = max(0, paren - 1)
            } else if c == "[" {
                depth += 1
            } else if c == "]" {
                depth -= 1
                if depth == 0 && paren == 0 { return index }
            }
            index += 1
        }
        return nil
    }

    private static func bracketToken(_ inner: String) -> Token? {
        if inner == "*" { return .wildcard }
        if inner.hasPrefix("?") {
            var expr = String(inner.dropFirst()).trimmingCharacters(in: .whitespaces)
            if expr.hasPrefix("(") && expr.hasSuffix(")") {
                expr = String(expr.dropFirst().dropLast())
            }
            return .filter(expr)
        }
        if inner.hasPrefix("(") && inner.hasSuffix(")") {
            // 脚本索引：仅支持 (@.length-N)
            let body = inner.dropFirst().dropLast().replacingOccurrences(of: " ", with: "")
            if body.hasPrefix("@.length-"), let n = Int(body.dropFirst("@.length-".count)) {
                return .indexes([-n])
            }
            if body == "@.length" { return .indexes([Int.max]) }
            return nil
        }
        if inner.hasPrefix("'") || inner.hasPrefix("\"") {
            let keys = splitTopLevel(inner, by: ",").map { unquote($0) }
            return keys.count == 1 ? .key(keys[0]) : .keys(keys)
        }
        if inner.contains(":") {
            let parts = inner.split(separator: ":", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count <= 3 else { return nil }
            let start = parts[0].isEmpty ? nil : Int(parts[0])
            let end = parts.count > 1 && !parts[1].isEmpty ? Int(parts[1]) : nil
            let step = parts.count > 2 && !parts[2].isEmpty ? (Int(parts[2]) ?? 1) : 1
            return .slice(start, end, step == 0 ? 1 : step)
        }
        let pieces = inner.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        let ints = pieces.compactMap { Int($0) }
        if !ints.isEmpty, ints.count == pieces.count { return .indexes(ints) }
        // 裸键（`[name]`）
        return inner.isEmpty ? nil : .key(inner)
    }

    private static func unquote(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespaces)
        if s.count >= 2, let f = s.first, let l = s.last, (f == "'" && l == "'") || (f == "\"" && l == "\"") {
            s = String(s.dropFirst().dropLast())
        }
        return s
    }

    /// 顶层切分（忽略引号与括号内的分隔符）
    private static func splitTopLevel(_ text: String, by separator: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var quote: Character?
        var depth = 0
        let chars = Array(text)
        let sep = Array(separator)
        var index = 0
        while index < chars.count {
            let c = chars[index]
            if let q = quote {
                current.append(c)
                if c == q { quote = nil }
                index += 1
                continue
            }
            if c == "'" || c == "\"" { quote = c; current.append(c); index += 1; continue }
            if c == "(" || c == "[" { depth += 1 }
            if c == ")" || c == "]" { depth -= 1 }
            if depth == 0, index + sep.count <= chars.count, Array(chars[index..<(index + sep.count)]) == sep {
                parts.append(current)
                current = ""
                index += sep.count
                continue
            }
            current.append(c)
            index += 1
        }
        parts.append(current)
        return parts
    }

    // MARK: 求值

    private static func apply(_ token: Token, to nodes: [Any]) -> [Any] {
        switch token {
        case .key(let name):
            return nodes.flatMap { node -> [Any] in
                if let dict = node as? [String: Any] {
                    guard let value = dict[name], !(value is NSNull) else { return [] }
                    return [value]
                }
                // 宽松：对数组按成员取键（`$.list.name` 等价 `$.list[*].name`）
                if let list = node as? [Any] {
                    return list.compactMap { ($0 as? [String: Any])?[name] }.filter { !($0 is NSNull) }
                }
                return []
            }
        case .keys(let names):
            return nodes.flatMap { node -> [Any] in
                guard let dict = node as? [String: Any] else { return [] }
                return names.compactMap { dict[$0] }.filter { !($0 is NSNull) }
            }
        case .wildcard:
            return nodes.flatMap { children(of: $0) }
        case .indexes(let indexes):
            return nodes.flatMap { node -> [Any] in
                guard let list = node as? [Any] else { return [] }
                return indexes.compactMap { raw -> Any? in
                    let i = raw == Int.max ? list.count : (raw < 0 ? list.count + raw : raw)
                    return list.indices.contains(i) ? list[i] : nil
                }
            }
        case .slice(let start, let end, let step):
            return nodes.flatMap { node -> [Any] in
                guard let list = node as? [Any] else { return [] }
                return slice(list, start: start, end: end, step: step)
            }
        case .filter(let expr):
            return nodes.flatMap { node -> [Any] in
                let candidates: [Any]
                if let list = node as? [Any] {
                    candidates = list
                } else if let dict = node as? [String: Any] {
                    // Jayway：过滤器作用于对象时按其自身判断
                    candidates = [dict]
                } else {
                    candidates = []
                }
                return candidates.filter { matches(expr, $0) }
            }
        case .descend(let next):
            var all: [Any] = []
            for node in nodes { collectDescendants(node, into: &all) }
            switch next {
            case .key(let name):
                // 只在字典上取键，避免数组宽松取键造成重复
                return all.compactMap { ($0 as? [String: Any])?[name] }.filter { !($0 is NSNull) }
            case .wildcard:
                return all.flatMap { children(of: $0) }
            default:
                return apply(next, to: all)
            }
        }
    }

    private static func children(of node: Any) -> [Any] {
        if let list = node as? [Any] { return list }
        if let dict = node as? [String: Any] { return dict.keys.sorted().compactMap { dict[$0] } }
        return []
    }

    /// 自身 + 全部子孙（文档序，字典按键排序以保证结果稳定）
    private static func collectDescendants(_ node: Any, into output: inout [Any]) {
        output.append(node)
        if let list = node as? [Any] {
            for value in list { collectDescendants(value, into: &output) }
        } else if let dict = node as? [String: Any] {
            for key in dict.keys.sorted() {
                if let value = dict[key] { collectDescendants(value, into: &output) }
            }
        }
    }

    private static func slice(_ list: [Any], start: Int?, end: Int?, step: Int) -> [Any] {
        let count = list.count
        guard count > 0 else { return [] }
        func normalize(_ value: Int, _ fallback: Int) -> Int {
            let v = value < 0 ? count + value : value
            return min(max(v, 0), count)
        }
        if step > 0 {
            let s = start.map { normalize($0, 0) } ?? 0
            let e = end.map { normalize($0, count) } ?? count
            guard s < e else { return [] }
            return stride(from: s, to: e, by: step).map { list[$0] }
        }
        // 负步长：倒序
        let s = start.map { min(normalize($0, count - 1), count - 1) } ?? count - 1
        let e = end.map { normalize($0, -1) } ?? -1
        guard s > e else { return [] }
        return stride(from: s, to: e, by: step).map { list[$0] }
    }

    // MARK: 过滤器

    private static func matches(_ expr: String, _ item: Any) -> Bool {
        let trimmed = expr.trimmingCharacters(in: .whitespaces)
        let orParts = splitTopLevel(trimmed, by: "||")
        if orParts.count > 1 { return orParts.contains { matches($0, item) } }
        let andParts = splitTopLevel(trimmed, by: "&&")
        if andParts.count > 1 { return andParts.allSatisfy { matches($0, item) } }

        var body = trimmed
        if body.hasPrefix("(") && body.hasSuffix(")") {
            body = String(body.dropFirst().dropLast())
            return matches(body, item)
        }
        var negate = false
        if body.hasPrefix("!") && !body.hasPrefix("!=") {
            negate = true
            body = String(body.dropFirst()).trimmingCharacters(in: .whitespaces)
        }

        for op in ["=~", "==", "!=", ">=", "<=", ">", "<"] {
            let parts = splitTopLevel(body, by: op)
            guard parts.count == 2 else { continue }
            let left = operand(parts[0], item)
            let rightRaw = parts[1].trimmingCharacters(in: .whitespaces)
            let result: Bool
            if op == "=~" {
                result = regexMatch(left, rightRaw)
            } else {
                result = compare(left, operand(rightRaw, item), op)
            }
            return negate ? !result : result
        }
        // 存在性判断 `@.key`
        let value = operand(body, item)
        let exists: Bool
        switch value {
        case nil, is NSNull: exists = false
        default: exists = true
        }
        return negate ? !exists : exists
    }

    /// 过滤器操作数：`@...` 相对路径 / 字面量（数字、字符串、true/false/null）
    private static func operand(_ raw: String, _ item: Any) -> Any? {
        let t = raw.trimmingCharacters(in: .whitespaces)
        if t == "@" { return item }
        if t.hasPrefix("@") || t.hasPrefix("$") {
            return evaluate(t, root: item)
        }
        if (t.hasPrefix("'") && t.hasSuffix("'")) || (t.hasPrefix("\"") && t.hasSuffix("\"")), t.count >= 2 {
            return String(t.dropFirst().dropLast())
        }
        if t == "true" { return true }
        if t == "false" { return false }
        if t == "null" { return NSNull() }
        if let d = Double(t) { return d }
        return t
    }

    private static func number(_ value: Any?) -> Double? {
        switch value {
        case let n as NSNumber: return n.doubleValue
        case let d as Double: return d
        case let i as Int: return Double(i)
        case let s as String: return Double(s)
        default: return nil
        }
    }

    private static func text(_ value: Any?) -> String? {
        switch value {
        case nil, is NSNull: return nil
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        case let b as Bool: return b ? "true" : "false"
        default: return String(describing: value!)
        }
    }

    private static func compare(_ left: Any?, _ right: Any?, _ op: String) -> Bool {
        if right is NSNull || left is NSNull || left == nil {
            let leftNull = left == nil || left is NSNull
            let rightNull = right == nil || right is NSNull
            switch op {
            case "==": return leftNull && rightNull
            case "!=": return leftNull != rightNull
            default: return false
            }
        }
        if let l = number(left), let r = number(right), !(left is String && right is String) {
            switch op {
            case "==": return l == r
            case "!=": return l != r
            case ">": return l > r
            case "<": return l < r
            case ">=": return l >= r
            case "<=": return l <= r
            default: return false
            }
        }
        guard let l = text(left), let r = text(right) else { return false }
        switch op {
        case "==": return l == r
        case "!=": return l != r
        case ">": return l > r
        case "<": return l < r
        case ">=": return l >= r
        case "<=": return l <= r
        default: return false
        }
    }

    /// `=~ /pattern/flags`
    private static func regexMatch(_ left: Any?, _ raw: String) -> Bool {
        guard let value = text(left) else { return false }
        var pattern = raw
        var options: NSRegularExpression.Options = []
        if pattern.hasPrefix("/"), let close = pattern.lastIndex(of: "/"), close > pattern.startIndex {
            let flags = pattern[pattern.index(after: close)...]
            if flags.contains("i") { options.insert(.caseInsensitive) }
            pattern = String(pattern[pattern.index(after: pattern.startIndex)..<close])
        }
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return false }
        let range = NSRange(location: 0, length: (value as NSString).length)
        // Jayway =~ 为整串匹配
        guard let match = regex.firstMatch(in: value, range: range) else { return false }
        return match.range.location == 0 && match.range.length == range.length
    }
}
