import Foundation

/// legado AnalyzeUrl 的解析结果（一次可发出的请求）
struct AnalyzedUrl {
    /// 最终请求地址（已绝对化、已按 charset 编码查询参数）
    var url: URL
    /// 请求方法（GET / POST）
    var method: String
    /// 请求体原文（POST；表单字段已按 charset 编码）
    var bodyText: String?
    /// 请求体字节（按 charset 编码）
    var body: Data?
    /// 请求头（书源 header 打底，选项 headers 覆盖）
    var headers: [String: String]
    /// 选项 charset（响应解码 + 参数编码）；nil 表示未声明
    var charset: String?
    /// 选项 webView：需在浏览器环境加载
    var useWebView: Bool
    /// 选项 webJs：WebView 加载完成后执行的脚本（返回值作为响应内容）
    var webJs: String?
    /// 选项 retry：失败重试次数
    var retry: Int
    /// 选项 type（如 zip / 图片等二进制类型，调用方自行处理）
    var type: String?
    /// 回填后的地址文本（未编码，调试 / 探针用）
    var ruleUrl: String
}

/// legado AnalyzeUrl 的 iOS 复刻（2026-12 新增，参考小浣熊阅读 LegadoURLBuilder 与 legado AnalyzeUrl.kt）。
///
/// 处理顺序与 legado 一致：
/// 1. 旧格式兼容：`searchKey` → `{{key}}`、`searchPage±1` → `{{page±1}}`（legado ImportOldData）；
/// 2. `<js>…</js>` / `@js:…`：逐段求值，非 JS 段中的 `@result` 替换为上一段结果（analyzeJs）；
/// 3. `{{…}}`：`key` / `page` 直接回填，其余按 JS 求值（key / page 已绑定）（replaceKeyPageJs）；
/// 4. `<a,b,c>` 分页标记：第 page 项，超出取最后一项；
/// 5. `,{…}` 选项：method / body / headers / charset / webView / webJs / js / retry / type（宽松 JSON）；
/// 6. 选项 `js`：以地址为 result 再求值一次；
/// 7. 相对地址按 baseUrl 绝对化；
/// 8. GET 查询参数 / POST 表单逐字段编码：声明 charset（如 gbk）时按该字符集 URLEncoder 编码，
///    否则 UTF-8（已编码的值不重复编码）；`charset: "escape"` 走 JS escape。
///
/// 旧实现的关键缺口：关键词恒按 UTF-8 编码（GBK 站点搜到乱码 → 0 命中）、`{{(page-1)*20}}` /
/// `{{java.encodeURI(key)}}` 等 JS 模板不求值（变成 %7B%7B 发出）、body 为对象时被丢弃、
/// JSON body 以表单 Content-Type 发出、选项中的 charset / webView 被当成请求头发送。
enum AnalyzeUrl {

    // MARK: 主入口

    /// 解析规则地址为请求。
    /// - Parameters:
    ///   - rule: 书源中的地址规则（searchUrl / exploreUrl / bookUrl / java.ajax 参数等）
    ///   - key: 搜索关键词（原文，未编码）；非搜索场景为 nil
    ///   - page: 页码；nil 时不处理 `<a,b>` 分页标记
    ///   - baseUrl: 相对地址的基准（书源地址或当前页地址）
    ///   - headers: 书源 header 解析后的请求头（被选项 headers 覆盖）
    ///   - engine: JS 求值引擎；nil 时跳过 JS（`{{key}}` / `{{page}}` 仍会回填）
    static func analyze(_ rule: String,
                        key: String? = nil,
                        page: Int? = nil,
                        baseUrl: String,
                        headers: [String: String] = [:],
                        engine: RuleEngine?) throws -> AnalyzedUrl {
        // ① ~ ④ 模板求值
        let rendered = try render(rule, key: key, page: page, engine: engine)

        // ⑤ 选项切分
        let (urlPartRaw, optionText) = splitOptions(rendered)
        let options = optionText.map(parseOptions) ?? Options()
        var urlPart = urlPartRaw

        // ⑥ 选项 js：以地址为 result 再求值
        if let js = options.js, !js.isEmpty, let engine {
            urlPart = try engine.evalUrlJS(js, result: urlPart, key: key, page: page)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // ⑦ 绝对化
        var absolute = absoluteURL(base: baseUrl, relative: urlPart)

        // 请求头：书源 header 打底，选项覆盖（大小写不敏感去重）
        var mergedHeaders = headers
        for (name, value) in options.headers {
            for existing in Array(mergedHeaders.keys) where existing.caseInsensitiveCompare(name) == .orderedSame {
                mergedHeaders.removeValue(forKey: existing)
            }
            mergedHeaders[name] = value
        }

        let charset = options.charset?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveCharset = (charset?.isEmpty == false) ? charset : nil
        let method = options.method ?? "GET"

        // ⑧ 字段编码
        var bodyText: String?
        if method == "POST" {
            if let body = options.body {
                let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
                let structured = RuleEngine.looksLikeJSON(trimmedBody) || trimmedBody.hasPrefix("<")
                let hasContentType = mergedHeaders.keys.contains { $0.caseInsensitiveCompare("Content-Type") == .orderedSame }
                if structured || hasContentType {
                    bodyText = body
                } else {
                    bodyText = encodeFields(body, charset: effectiveCharset)
                }
                if !hasContentType {
                    if RuleEngine.looksLikeJSON(trimmedBody) {
                        mergedHeaders["Content-Type"] = "application/json; charset=UTF-8"
                    } else if trimmedBody.hasPrefix("<") {
                        mergedHeaders["Content-Type"] = "text/xml; charset=UTF-8"
                    } else {
                        mergedHeaders["Content-Type"] = "application/x-www-form-urlencoded"
                    }
                }
            }
            // POST 地址里的查询串同样编码（legado 对 POST 不解析 url 查询，但 OkHttp 会 UTF-8 编码非法字符）
            absolute = encodeQuery(absolute, charset: nil)
        } else {
            absolute = encodeQuery(absolute, charset: effectiveCharset)
        }

        guard let url = makeURL(absolute) else {
            throw RuleError.ruleFailed("链接格式不正确：\(absolute)")
        }

        var bodyData: Data?
        if let bodyText {
            let encoding = effectiveCharset.flatMap { $0.lowercased() == "escape" ? nil : NetworkService.encoding(named: $0) } ?? .utf8
            bodyData = bodyText.data(using: encoding) ?? Data(bodyText.utf8)
        }

        return AnalyzedUrl(
            url: url,
            method: method,
            bodyText: bodyText,
            body: bodyData,
            headers: mergedHeaders,
            charset: effectiveCharset,
            useWebView: options.webView,
            webJs: options.webJs,
            retry: options.retry,
            type: options.type,
            ruleUrl: rendered
        )
    }

    // MARK: 模板求值（① ~ ④）

    /// 规则地址模板求值，返回带 `,{选项}` 的完整文本（未编码）
    static func render(_ rule: String, key: String?, page: Int?, engine: RuleEngine?) throws -> String {
        var text = rule.trimmingCharacters(in: .whitespacesAndNewlines)

        // ① 旧格式（legado ImportOldData：仅「无 {{}} 模板、无 JS」的旧规则，且只在搜索场景）
        //    已用 `{{key}}` 的新规则里若有名为 searchKey 的参数（`?searchKey={{key}}`），不能被误替换
        if key != nil, !containsJS(text), !text.contains("{{") {
            text = text.replacingOccurrences(of: "{{searchKey}}", with: "{{key}}")
            text = text.replacingOccurrences(of: "{{searchPage}}", with: "{{page}}")
            text = text.replacingOccurrences(
                of: #"(?<![\w{])searchPage([-+]1)?"#, with: "{{page$1}}", options: .regularExpression
            )
            text = text.replacingOccurrences(of: #"(?<![\w{])searchKey"#, with: "{{key}}", options: .regularExpression)
        }

        // ② JS 段
        if containsJS(text) {
            guard let engine else {
                throw RuleError.unsupportedMode("js")
            }
            text = try evaluateJS(text, key: key, page: page, engine: engine)
        }

        // ③ {{…}}
        text = try fillInlineTemplates(text, key: key, page: page, engine: engine)

        // ④ <a,b,c> 分页
        if let page {
            text = replacePageMarkers(text, page: page)
        }
        return text
    }

    private static func containsJS(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("<js>") || lower.contains("@js:")
    }

    /// legado analyzeJs：`<js>` / `@js:`（@js: 吞到末尾）逐段求值，非 JS 段的 `@result` 回填上一段结果。
    ///
    /// result 初值：剥离 JS 标记后的规则串——部分书源（如 69书吧）写成 `<js>URL,{options};result;</js>`，
    /// 靠 result 初值取出地址（沿用旧实现的兼容行为）。
    static func evaluateJS(_ rule: String, key: String?, page: Int?, engine: RuleEngine) throws -> String {
        guard let regex = try? NSRegularExpression(
            pattern: #"<js>([\w\W]*?)</js>|@js:([\w\W]*)"#, options: [.caseInsensitive]
        ) else { return rule }
        let ns = rule as NSString
        let matches = regex.matches(in: rule, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return rule }

        var result = rule
            .replacingOccurrences(of: "<js>", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "</js>", with: "", options: .caseInsensitive)
        if result.lowercased().hasPrefix("@js:") {
            result = String(result.dropFirst(4))
        }
        var cursor = 0
        for match in matches {
            if match.range.location > cursor {
                let plain = ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !plain.isEmpty {
                    result = plain.replacingOccurrences(of: "@result", with: result)
                }
            }
            let jsRange = match.range(at: 2).location != NSNotFound ? match.range(at: 2) : match.range(at: 1)
            let js = jsRange.location != NSNotFound ? ns.substring(with: jsRange) : ""
            result = try engine.evalUrlJS(js, result: result, key: key, page: page)
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length {
            let plain = ns.substring(from: cursor).trimmingCharacters(in: .whitespacesAndNewlines)
            if !plain.isEmpty {
                result = plain.replacingOccurrences(of: "@result", with: result)
            }
        }
        return result
    }

    /// `{{…}}` 回填：`key` / `page` 直接替换（不经 JS，保证无 JS 环境也可用）；其余按 JS 求值
    static func fillInlineTemplates(_ text: String, key: String?, page: Int?, engine: RuleEngine?) throws -> String {
        guard text.contains("{{"), text.contains("}}") else { return text }
        var output = ""
        var rest = Substring(text)
        while let open = rest.range(of: "{{") {
            output += rest[..<open.lowerBound]
            let after = rest[open.upperBound...]
            guard let close = matchingTemplateEnd(after) else {
                output += rest[open.lowerBound...]
                rest = ""
                break
            }
            let inner = String(after[..<close.lowerBound])
            let expression = inner.trimmingCharacters(in: .whitespacesAndNewlines)
            let value: String
            switch expression {
            case "key", "searchKey":
                value = key ?? ""
            case "page", "searchPage":
                value = page.map(String.init) ?? "1"
            default:
                if let simple = simplePageArithmetic(expression, page: page) {
                    value = simple
                } else if let engine {
                    value = try engine.evalUrlJS(expression, result: "", key: key, page: page)
                } else {
                    value = "{{\(inner)}}"
                }
            }
            output += value
            rest = after[close.upperBound...]
        }
        output += rest
        return output
    }

    /// 与 `{{` 配对的 `}}`（跳过内部嵌套的 `{…}`，如 `{{JSON.stringify({a:1})}}`）
    static func matchingTemplateEnd(_ text: Substring) -> Range<Substring.Index>? {
        var depth = 0
        var index = text.startIndex
        while index < text.endIndex {
            let c = text[index]
            if c == "{" {
                depth += 1
            } else if c == "}" {
                if depth == 0 {
                    let next = text.index(after: index)
                    if next < text.endIndex, text[next] == "}" {
                        return index..<text.index(after: next)
                    }
                } else {
                    depth -= 1
                }
            }
            index = text.index(after: index)
        }
        return nil
    }

    /// `page-1` / `page+1` / `(page-1)*20` / `page*10` 等纯算术（无 JS 环境时也能分页）
    private static func simplePageArithmetic(_ expression: String, page: Int?) -> String? {
        let compact = expression.replacingOccurrences(of: " ", with: "")
        guard compact.contains("page"),
              compact.range(of: #"^[\dpage()+\-*/]+$"#, options: .regularExpression) != nil else { return nil }
        let substituted = compact.replacingOccurrences(of: "page", with: String(page ?? 1))
        guard substituted.range(of: #"^[\d()+\-*/]+$"#, options: .regularExpression) != nil else { return nil }
        var parser = ArithmeticParser(Array(substituted))
        guard let value = parser.parse(), parser.atEnd else { return nil }
        if value == value.rounded() { return String(Int(value)) }
        return String(value)
    }

    /// legado pagePattern `<a,b,c>`：取第 page 项（从 1 计），超出取最后一项。
    /// 仅处理含逗号、且不含代码 / JSON 特征字符的标记，避免误伤 XML body 与 JS 比较运算（参考小浣熊）。
    static func replacePageMarkers(_ text: String, page: Int) -> String {
        guard text.contains("<"), let regex = try? NSRegularExpression(pattern: #"<([^<>]*?)>"#) else { return text }
        var output = text
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length))
        for match in matches.reversed() {
            guard let full = Range(match.range, in: output), let inner = Range(match.range(at: 1), in: output) else { continue }
            let content = output[inner]
            guard content.contains(","),
                  !content.contains(where: { ";{}\"'\n\r=".contains($0) }) else { continue }
            let choices = content.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            let selected = page >= 1 && page < choices.count ? choices[page - 1] : (choices.last ?? "")
            output.replaceSubrange(full, with: selected)
        }
        return output
    }

    // MARK: 选项（⑤）

    struct Options {
        var method: String?
        var body: String?
        var headers: [String: String] = [:]
        var charset: String?
        var webView = false
        var webJs: String?
        var js: String?
        var retry = 0
        var type: String?
    }

    /// 切出 `,{…}` 选项（legado paramPattern `\s*,\s*(?=\{)`，取第一个匹配）
    static func splitOptions(_ text: String) -> (String, String?) {
        guard let regex = try? NSRegularExpression(pattern: #"\s*,\s*(?=\{)"#) else { return (text, nil) }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else {
            return (text.trimmingCharacters(in: .whitespacesAndNewlines), nil)
        }
        let url = ns.substring(to: match.range.location).trimmingCharacters(in: .whitespacesAndNewlines)
        let option = ns.substring(from: match.range.location + match.range.length).trimmingCharacters(in: .whitespacesAndNewlines)
        return (url, option)
    }

    /// 宽松解析选项 JSON（单引号 / 未加引号的键均可）
    static func parseOptions(_ text: String) -> Options {
        var options = Options()
        guard let object = RuleSplitter.lenientJSONObject(text) else { return options }
        func string(_ value: Any?) -> String? {
            switch value {
            case nil, is NSNull: return nil
            case let s as String: return s
            case let n as NSNumber: return n.stringValue
            default:
                if let value, JSONSerialization.isValidJSONObject(value),
                   let data = try? JSONSerialization.data(withJSONObject: value),
                   let text = String(data: data, encoding: .utf8) {
                    return text
                }
                return String(describing: value!)
            }
        }
        for (rawKey, value) in object {
            switch rawKey.lowercased() {
            case "method":
                options.method = string(value)?.uppercased()
            case "body":
                // body 可为字符串或对象（legado：非字符串 → GSON.toJson）
                options.body = string(value)
            case "headers", "header":
                if let dict = value as? [String: Any] {
                    for (k, v) in dict { options.headers[k] = string(v) ?? "" }
                } else if let text = value as? String, let dict = RuleSplitter.lenientJSONObject(text) {
                    for (k, v) in dict { options.headers[k] = string(v) ?? "" }
                }
            case "charset":
                options.charset = string(value)
            case "webview":
                if let flag = value as? Bool {
                    options.webView = flag
                } else if let text = string(value) {
                    options.webView = !text.isEmpty && text.lowercased() != "false" && text != "0"
                }
            case "webjs":
                options.webJs = string(value)
            case "js":
                options.js = string(value)
            case "retry":
                options.retry = min(max(Int(string(value) ?? "") ?? 0, 0), 5)
            case "type":
                options.type = string(value)
            default:
                break
            }
        }
        return options
    }

    // MARK: 地址（⑦ ⑧）

    /// legado NetworkUtils.getAbsoluteURL：http(s) 原样；`//host` 补协议；其余按 base 解析
    static func absoluteURL(base: String, relative: String) -> String {
        let trimmed = relative.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") { return trimmed }
        if lower.hasPrefix("data:") || lower.hasPrefix("javascript:") { return trimmed }
        // 书源地址可能带 `#备注` 或 `,{选项}`
        var baseText = splitOptions(base).0
        if let hash = baseText.firstIndex(of: "#") { baseText = String(baseText[..<hash]) }
        guard let baseURL = makeURL(baseText) else { return trimmed }
        if trimmed.hasPrefix("//") {
            return (baseURL.scheme ?? "https") + ":" + trimmed
        }
        if trimmed.isEmpty { return baseURL.absoluteString }
        // 查询串原样保留（交给 encodeQuery 按 charset 编码，避免这里先按 UTF-8 编码后 GBK 无法再编码）；
        // 路径部分做最小编码再解析（中文 / 空格会让 URL(string:relativeTo:) 失败）
        var pathPart = trimmed
        var queryPart = ""
        if let question = trimmed.firstIndex(of: "?") {
            pathPart = String(trimmed[..<question])
            queryPart = String(trimmed[question...])
        }
        let safe = pathPart.addingPercentEncoding(withAllowedCharacters: urlSafeCharacters) ?? pathPart
        if safe.isEmpty {
            // 只有查询串（`?q=…`）：拼到 base 路径上
            var comps = baseURL.absoluteString
            if let q = comps.firstIndex(of: "?") { comps = String(comps[..<q]) }
            if baseURL.path.isEmpty { comps += "/" }
            return comps + queryPart
        }
        if let resolved = URL(string: safe, relativeTo: baseURL)?.absoluteURL {
            return resolved.absoluteString + queryPart
        }
        return trimmed
    }

    /// 合法 URL 字符 + `%`（保留已有的百分号编码）
    private static let urlSafeCharacters: CharacterSet = {
        CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~:/?#[]@!$&'()*+,;=%")
    }()

    /// 对查询串逐字段编码（GET）
    static func encodeQuery(_ urlText: String, charset: String?) -> String {
        guard let question = urlText.firstIndex(of: "?") else {
            return urlText
        }
        var query = String(urlText[urlText.index(after: question)...])
        var fragment = ""
        if let hash = query.firstIndex(of: "#") {
            fragment = String(query[hash...])
            query = String(query[..<hash])
        }
        return String(urlText[...question]) + encodeFields(query, charset: charset) + fragment
    }

    /// legado analyzeFields：`k=v&k2=v2` 逐字段编码值（键原样）
    static func encodeFields(_ fields: String, charset: String?) -> String {
        let lowerCharset = charset?.lowercased()
        let encoding: String.Encoding? = {
            guard let charset, lowerCharset != "escape" else { return nil }
            return NetworkService.encoding(named: charset)
        }()
        return fields.split(separator: "&", omittingEmptySubsequences: true).map { pair -> String in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = String(parts[0])
            guard parts.count > 1 else { return name }
            let value = String(parts[1])
            let encoded: String
            if lowerCharset == "escape" {
                encoded = jsEscape(value)
            } else if let encoding, encoding != .utf8 {
                // 显式非 UTF-8 字符集（gbk 等）：legado 一律 URLEncoder.encode(value, charset)
                encoded = hasUrlEncoded(value) && !value.contains(where: { !$0.isASCII }) && value.contains("%")
                    ? value
                    : urlEncode(value, encoding: encoding)
            } else {
                encoded = hasUrlEncoded(value) ? value : urlEncode(value, encoding: .utf8)
            }
            return name + "=" + encoded
        }.joined(separator: "&")
    }

    /// Java URLEncoder.encode：保留 `A-Za-z0-9.-*_`，空格 → `+`，其余按字符集字节 %XX（大写）
    static func urlEncode(_ value: String, encoding: String.Encoding) -> String {
        var output = ""
        for character in value {
            if character == " " {
                output += "+"
                continue
            }
            if character.isASCII, let ascii = character.asciiValue,
               (ascii >= 0x30 && ascii <= 0x39) || (ascii >= 0x41 && ascii <= 0x5A) || (ascii >= 0x61 && ascii <= 0x7A)
                || character == "." || character == "-" || character == "*" || character == "_" {
                output.append(character)
                continue
            }
            let bytes = String(character).data(using: encoding) ?? Data(String(character).utf8)
            for byte in bytes {
                output += String(format: "%%%02X", byte)
            }
        }
        return output
    }

    /// legado NetworkUtils.hasUrlEncoded：只含免编码字符与合法 %XX 即视为已编码
    static func hasUrlEncoded(_ value: String) -> Bool {
        let notNeed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+-_.$:()!*@&#,[]")
        let chars = Array(value.unicodeScalars)
        var index = 0
        while index < chars.count {
            let c = chars[index]
            if notNeed.contains(c) { index += 1; continue }
            if c == "%", index + 2 < chars.count,
               chars[index + 1].properties.isASCIIHexDigit, chars[index + 2].properties.isASCIIHexDigit {
                index += 3
                continue
            }
            return false
        }
        return true
    }

    /// JS escape()（charset: "escape"）
    static func jsEscape(_ value: String) -> String {
        var output = ""
        let keep = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789@*_+-./")
        for unit in value.utf16 {
            if unit < 128, let scalar = Unicode.Scalar(unit), keep.contains(scalar) {
                output.unicodeScalars.append(scalar)
            } else if unit < 256 {
                output += String(format: "%%%02X", unit)
            } else {
                output += String(format: "%%u%04X", unit)
            }
        }
        return output
    }

    /// 文本 → URL：先直接构造，失败则对非法字符（中文 / 空格）做 UTF-8 百分号编码（OkHttp HttpUrl 语义）
    static func makeURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed), url.scheme != nil, url.host != nil { return url }
        let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: urlSafeCharacters) ?? trimmed
        if let url = URL(string: encoded), url.scheme != nil, url.host != nil { return url }
        return URLSanitizer.sanitize(trimmed)
    }

    // MARK: 书源 header

    /// 书源请求头 + Cookie 策略：`enabledCookieJar == false` 时附带 `CookieStore.jarOffHeader` 内部标记，
    /// NetworkService 据此不保存响应 Cookie（标记不会发给服务器）。
    static func sourceHeaders(for source: BookSource?, engine: RuleEngine?) -> [String: String] {
        var headers = sourceHeaders(source?.header, engine: engine)
        if source?.enabledCookieJar == false {
            headers[CookieStore.jarOffHeader] = "1"
        }
        return headers
    }

    /// 书源 header 字段 → 请求头。支持 JSON（宽松）与 `@js:` / `<js>` 动态 header（legado getHeaderMap）。
    static func sourceHeaders(_ raw: String?, engine: RuleEngine?) -> [String: String] {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return [:] }
        let lower = text.lowercased()
        if lower.hasPrefix("@js:") || lower.hasPrefix("<js>") {
            guard let engine else { return [:] }
            var js = text
            if lower.hasPrefix("@js:") {
                js = String(text.dropFirst(4))
            } else {
                js = js.replacingOccurrences(of: "<js>", with: "", options: .caseInsensitive)
                    .replacingOccurrences(of: "</js>", with: "", options: .caseInsensitive)
            }
            guard let evaluated = try? engine.evalUrlJS(js, result: "", key: nil, page: nil) else { return [:] }
            text = evaluated
        }
        guard let object = RuleSplitter.lenientJSONObject(text) else { return [:] }
        var result: [String: String] = [:]
        for (key, value) in object {
            if let s = value as? String {
                result[key] = s
            } else if let n = value as? NSNumber {
                result[key] = n.stringValue
            } else {
                result[key] = String(describing: value)
            }
        }
        return result
    }
}

// MARK: - 算术解析（分页表达式）

/// 极简四则运算（`(page-1)*20` 之类），仅用于无 JS 环境的分页回填
private struct ArithmeticParser {
    let chars: [Character]
    var index = 0
    init(_ chars: [Character]) { self.chars = chars }
    var atEnd: Bool { index >= chars.count }

    mutating func parse() -> Double? { expression() }

    private mutating func expression() -> Double? {
        guard var value = term() else { return nil }
        while index < chars.count, chars[index] == "+" || chars[index] == "-" {
            let op = chars[index]; index += 1
            guard let rhs = term() else { return nil }
            value = op == "+" ? value + rhs : value - rhs
        }
        return value
    }

    private mutating func term() -> Double? {
        guard var value = factor() else { return nil }
        while index < chars.count, chars[index] == "*" || chars[index] == "/" {
            let op = chars[index]; index += 1
            guard let rhs = factor() else { return nil }
            if op == "/" && rhs == 0 { return nil }
            value = op == "*" ? value * rhs : value / rhs
        }
        return value
    }

    private mutating func factor() -> Double? {
        guard index < chars.count else { return nil }
        if chars[index] == "(" {
            index += 1
            let value = expression()
            guard index < chars.count, chars[index] == ")" else { return nil }
            index += 1
            return value
        }
        if chars[index] == "-" {
            index += 1
            return factor().map { -$0 }
        }
        var digits = ""
        while index < chars.count, chars[index].isNumber {
            digits.append(chars[index]); index += 1
        }
        return Double(digits)
    }
}
