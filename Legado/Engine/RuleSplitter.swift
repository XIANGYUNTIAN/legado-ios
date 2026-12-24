import Foundation

enum RuleSplitter {

    /// 平衡组 + 引号感知的规则切分（对应 Android 端 RuleAnalyzer.splitRule）
    /// 括号 [] () {} 内与引号内的分隔符不生效。
    static func splitBalanced(_ text: String, by separator: String) -> [String] {
        var parts: [String] = []
        var current = Substring()
        var depth = 0
        var quote: Character? = nil
        var rest = Substring(text)

        while let character = rest.first {
            if let activeQuote = quote {
                current.append(character)
                if character == activeQuote {
                    quote = nil
                }
                rest = rest.dropFirst()
                continue
            }
            switch character {
            case "'", "\"":
                quote = character
                current.append(character)
            case "[", "(", "{":
                depth += 1
                current.append(character)
            case "]", ")", "}":
                depth = max(0, depth - 1)
                current.append(character)
            default:
                if depth == 0 && rest.hasPrefix(separator) {
                    parts.append(String(current))
                    current = ""
                    rest = rest.dropFirst(separator.count)
                    continue
                }
                current.append(character)
            }
            rest = rest.dropFirst()
        }
        parts.append(String(current))
        return parts
    }

    /// 提取 @put:{"k":"v"} 并从规则串中移除（对应 splitPutRule）
    static func extractPutRules(_ rule: inout String) -> [(key: String, value: String)] {
        var result: [(key: String, value: String)] = []
        var guardCount = 0
        while let range = rule.range(of: "@put:(\\{[^}]+?\\})", options: .regularExpression) {
            let token = String(rule[range])
            rule.removeSubrange(range)
            let json = String(token.dropFirst(5))
            // legado 用 GSON 宽松解析：`@put:{bid:"@text"}` / 单引号写法同样合法
            guard let object = lenientJSONObject(json) else {
                continue
            }
            if let dict = object as? [String: String] {
                for (key, value) in dict {
                    result.append((key, value))
                }
            } else if let dict = object as? [String: Any] {
                for (key, value) in dict {
                    result.append((key, "\(value)"))
                }
            }
            guardCount += 1
            if guardCount > 50 { break }
        }
        return result
    }

    /// 宽松 JSON 对象解析（对应 legado GSON lenient）：
    /// 先按标准 JSON；失败则把单引号换成双引号、给未加引号的键补引号后重试。
    static func lenientJSONObject(_ text: String) -> [String: Any]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        func parse(_ s: String) -> [String: Any]? {
            guard let data = s.data(using: .utf8) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) as? [String: Any]
        }
        if let object = parse(trimmed) { return object }
        var converted = trimmed
        if !converted.contains("\"") {
            converted = converted.replacingOccurrences(of: "'", with: "\"")
        }
        if let object = parse(converted) { return object }
        // 未加引号的键：`{a:1, b_c:"x"}` → `{"a":1, "b_c":"x"}`
        let quotedKeys = converted.replacingOccurrences(
            of: #"([\{,]\s*)([A-Za-z_$][A-Za-z0-9_$\-]*)\s*:"#,
            with: "$1\"$2\":",
            options: .regularExpression
        )
        if let object = parse(quotedKeys) { return object }
        // 单引号值 + 未引号键混用
        let mixed = quotedKeys.replacingOccurrences(of: "'", with: "\"")
        return parse(mixed)
    }
}
