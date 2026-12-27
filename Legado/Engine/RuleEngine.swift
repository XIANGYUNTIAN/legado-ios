import Foundation
import SwiftSoup
#if canImport(JavaScriptCore)
import JavaScriptCore
#endif

/// legado AnalyzeRule 的 iOS 复刻核心
///
/// 与 Android 原版的对应关系（语义对齐，2026-10-25 按 legado 源码重校准）：
/// - splitSourceRule(_:)          → splitSourceRule（`<js>…</js>` / `@js:…` 任意位置切分）
/// - RuleSplitter.splitBalanced   → RuleAnalyzer.splitRule（&& / || / %% 平衡组切分）
/// - detectMode(_:)               → SourceRule.init（默认 CSS；`@get:`/`{{}}`/`$N` 强制改判 Regex）
/// - substituteTemplate           → makeUpRule（@get / {{}} / $n 回填，先于求值）
/// - applyRule 的 ## 切分          → makeUpRule 尾部切分（rule##replaceRegex##replacement）
/// - applyCssOrXPath              → AnalyzeByJSoup / AnalyzeByXPath（默认 CSS，legado 扩展语法经翻译层）
/// - JsonPath.evaluate            → AnalyzeByJSonPath（JSONPath 子集，含 `..` 递归下降）
/// - applyRegex                   → AnalyzeByRegex（分组提取）
/// - evalJS                       → AnalyzeRule.evalJS（JavaScriptCore + java.* / source / book / cookie 桥）
/// - put(_:_:)                    → AnalyzeRule.put / get
final class RuleEngine {

    // MARK: - 内部状态

    /// 规则变量（@put / @get / java.put / java.get），同一实例跨字段共享
    private var variables: [String: String] = [:]
    /// 书籍级变量表 key（setBook 时绑定）：put 写穿 BookVariableStore，get 本地缺失时回落读取，
    /// 使「搜索 / 目录阶段 put、正文阶段 get」跨引擎实例、跨会话生效（legado book.variable 语义）
    private var bookVariableKey: String?
    /// 最近一次正则求值的分组（$N 回填来源，per-element 时按元素更新）
    private var lastRegexGroups: [String] = []
    /// java.setContent 设置的当前内容（优先级高于调用方传入的 content）
    var jsContent: String?
    /// 最近一次求值使用的 content（java.getElement 用）
    private var lastContent: String = ""

    private let jsBridge = JsJavaBridge()

    /// 最近一次未捕获 JS 异常（exceptionHandler 写入，每次求值前清空）
    final class ExceptionBox { var message: String? }
    private let lastExceptionBox = ExceptionBox()

    #if canImport(JavaScriptCore)
    private var jsContext: JSContext?
    #endif

    init() {
        #if canImport(JavaScriptCore)
        let context = JSContext()
        // 自定义 exceptionHandler 会让 context.exception 不再被赋值——旧实现因此把所有
        // 未捕获的 JS 异常（如 `Packages.org.jsoup` 未定义的 TypeError）吞掉，表现为笼统的
        // 「规则求值为空」。这里记下最后一次异常，求值结果为空时据此抛出真实原因。
        context?.exceptionHandler = { [weak box = lastExceptionBox] _, exception in
            if let message = exception?.toString() {
                print("[RuleEngine] JS 异常: \(message)")
                box?.message = message
            }
        }
        jsBridge.engine = self
        jsBridge.jsContext = context
        context?.setObject(jsBridge, forKeyedSubscript: "java" as NSString)
        // legado 全局 cache 对象（CacheManager：put / get / putMemory / getFromMemory …）
        context?.setObject(JsCache(), forKeyedSubscript: "cache" as NSString)
        // legado Rhino 可直接调用的 Jsoup（Packages.org.jsoup.Jsoup.parse 等），由 contextHelpers 挂到 Packages.org
        context?.setObject(JsJsoupFactory(), forKeyedSubscript: "__legadoJsoup" as NSString)
        jsContext = context
        #endif
    }

    // MARK: - 上下文绑定（搜索 / 目录 / 正文场景注入）

    func setSource(_ source: BookSource?) { jsBridge.source = source }
    func setBook(_ book: Book?) {
        jsBridge.book = book
        bookVariableKey = BookVariableStore.key(for: book?.bookUrl)
    }

    /// 清掉上一次求值残留的瞬时状态（java.setContent 内容、正则分组）。
    /// 引擎按书复用（每章不再 new）时，每次章节 / 目录求值前调用，避免串章。
    func resetTransientState() {
        jsContent = nil
        lastRegexGroups = []
    }

    /// 当前实例的变量快照（搜索阶段按结果 bookUrl 持久化用）
    var variableSnapshot: [String: String] { variables }
    func setBaseUrl(_ url: String?) { jsBridge.baseUrl = url ?? "" }

    // MARK: - 发现控件 infoMap（legado-E InfoMap）

    /// 发现 / 发现控件动作的 toast 回调
    func setToastHandler(_ handler: ((String) -> Void)?) { jsBridge.toastHandler = handler }

    /// 读取并清零 java.refreshExplore() 标记
    func takeExploreRefreshRequest() -> Bool {
        defer { jsBridge.exploreRefreshRequested = false }
        return jsBridge.exploreRefreshRequested
    }

    /// infoMap 的 JS 实现：数据为自有可枚举属性（`infoMap['键']` 读写），方法挂在原型上不可枚举；
    /// get() / get(k) / put / remove / putAll / set / clear / containsKey / size / isEmpty / keySet / save(秒, need) / saveNow()
    private static let infoMapFactory = #"""
if (typeof __lgMakeInfoMap === 'undefined') {
  var __lgInfoMapMeta = { seconds: 0, need: null, snapshot: null };
  var __lgMakeInfoMap = function(data){
    function InfoMap(){}
    var P = InfoMap.prototype;
    function def(n, f){ Object.defineProperty(P, n, { value: f, enumerable: false, writable: true, configurable: true }); }
    function str(v){ return v === null || v === undefined ? v : String(v); }
    def('get', function(k){ if (arguments.length === 0) return this; var v = Object.prototype.hasOwnProperty.call(this, k) ? this[k] : undefined; return v === undefined ? null : v; });
    def('put', function(k, v){ var old = this.get(k); this[String(k)] = str(v); return old; });
    def('remove', function(k){ var old = this.get(k); delete this[String(k)]; return old; });
    def('putAll', function(o){ if (o) { for (var k in o) { if (Object.prototype.hasOwnProperty.call(o, k) && typeof o[k] !== 'function') this[k] = str(o[k]); } } });
    def('clear', function(){ for (var k in this) { if (Object.prototype.hasOwnProperty.call(this, k)) delete this[k]; } });
    def('set', function(o){ this.clear(); this.putAll(o); });
    def('containsKey', function(k){ return Object.prototype.hasOwnProperty.call(this, String(k)); });
    def('size', function(){ return Object.keys(this).length; });
    def('isEmpty', function(){ return Object.keys(this).length === 0; });
    def('keySet', function(){ return Object.keys(this); });
    def('toJSON', function(){ var o = {}; for (var k in this) { if (Object.prototype.hasOwnProperty.call(this, k)) o[k] = this[k]; } return o; });
    def('save', function(sec, need){ __lgInfoMapMeta.seconds = Number(sec) || 0; __lgInfoMapMeta.need = (need === undefined) ? true : !!need; });
    def('saveNow', function(){ __lgInfoMapMeta.snapshot = JSON.parse(JSON.stringify(this.toJSON())); });
    var m = new InfoMap();
    if (data) { for (var k in data) { if (Object.prototype.hasOwnProperty.call(data, k)) m[k] = str(data[k]); } }
    __lgInfoMapMeta = { seconds: 0, need: null, snapshot: null };
    return m;
  };
  var __lgInfoMapDump = function(){
    var src = (typeof infoMap !== 'undefined' && infoMap) ? infoMap : {};
    var o = {};
    for (var k in src) { if (Object.prototype.hasOwnProperty.call(src, k) && typeof src[k] !== 'function' && src[k] !== undefined) o[k] = (src[k] === null) ? null : String(src[k]); }
    return JSON.stringify({ map: o, seconds: __lgInfoMapMeta.seconds, need: __lgInfoMapMeta.need, snapshot: __lgInfoMapMeta.snapshot });
  };
}
"""#

    /// 把发现控件值装进本引擎的 JS 全局 `infoMap`（URL 模板 `{{infoMap['键']}}`、分类 / 动作 JS 都能读写）
    func setExploreInfoMap(_ map: [String: String]) {
        #if canImport(JavaScriptCore)
        guard let context = jsContext else { return }
        context.evaluateScript(Self.infoMapFactory)
        let data = (try? JSONSerialization.data(withJSONObject: map)) ?? Data("{}".utf8)
        let json = String(data: data, encoding: .utf8) ?? "{}"
        context.evaluateScript("var infoMap = __lgMakeInfoMap(\(json));")
        context.exception = nil
        #endif
    }

    /// 读回 infoMap（未装过返回 nil）
    func exploreInfoMapState() -> ExploreInfoMapState? {
        #if canImport(JavaScriptCore)
        guard let context = jsContext,
              let fn = context.objectForKeyedSubscript("__lgInfoMapDump"), !fn.isUndefined,
              let json = fn.call(withArguments: [])?.toString() else { return nil }
        context.exception = nil
        return ExploreInfoMapState.decode(json)
        #else
        return nil
        #endif
    }
    func setChapter(title: String?, nextUrl: String?) {
        jsBridge.chapterTitle = title ?? ""
        jsBridge.nextChapterUrl = nextUrl ?? ""
    }

    // MARK: - 公开 API

    /// 对应 AnalyzeRule.getString
    func getString(_ rule: String, content: String, input: Any? = nil) throws -> String {
        let value = try run(rule, content: content, input: input)
        return try makeUp(stringValue(value), content: content)
    }

    /// 求值规则并返回原始值（String / [String] / 字典 / 数组），供 per-element 分析使用
    func evaluate(_ rule: String, content: String, input: Any? = nil) throws -> Any? {
        try run(rule, content: content, input: input)
    }

    /// 正则规则求值，返回每次匹配的完整分组列表（per-element 用）
    func evaluateRegexMatches(_ pattern: String, content: String) -> [[String]] {
        guard let regex = RegexCache.shared.regex(pattern) else { return [] }
        let ns = content as NSString
        var result: [[String]] = []
        let matches = regex.matches(in: content, range: NSRange(location: 0, length: ns.length))
        for match in matches {
            var groups: [String] = []
            for index in 0..<match.numberOfRanges {
                let range = match.range(at: index)
                groups.append(range.location == NSNotFound ? "" : ns.substring(with: range))
            }
            result.append(groups)
        }
        return result
    }

    /// 设置正则分组上下文（per-element 求值时 $N 回填用）
    func setRegexGroups(_ groups: [String]) {
        lastRegexGroups = groups
    }

    /// searchUrl 的 JS 求值（对应 legado AnalyzeUrl.analyzeJs）：
    /// 已改由 `AnalyzeUrl.evaluateJS` 实现（`@result` 串联、完成值语义），此处保留旧入口。
    func evaluateSearchUrl(_ rule: String, keyword: String, page: Int = 1) throws -> String {
        try AnalyzeUrl.evaluateJS(rule, key: keyword, page: page, engine: self)
    }

    /// URL 场景的 JS 求值（AnalyzeUrl 的 `<js>` / `@js:` / `{{js}}` / 选项 `js`）：
    /// 绑定 key / page / searchKey / searchPage / baseUrl / java / source / cookie / result。
    ///
    /// 返回值语义对齐 legado evalJS：取脚本**完成值**；完成值为 undefined / null 时
    /// （如脚本以 `var x = …;` 结尾）回退读取 `result` 绑定。
    /// 旧实现「优先读 result 绑定」——而 result 初值就是规则串本身，导致
    /// `@js:'https://x.com/s?q='+key` 这类纯表达式脚本永远返回规则原文 →「链接格式不正确」。
    func evalUrlJS(_ js: String, result: String, key: String?, page: Int?) throws -> String {
        #if canImport(JavaScriptCore)
        guard let context = jsContext else {
            throw RuleError.unsupportedMode("js")
        }
        if let key {
            context.setObject(key, forKeyedSubscript: "key" as NSString)
            context.setObject(key, forKeyedSubscript: "searchKey" as NSString)
        }
        if let page {
            context.setObject(NSNumber(value: page), forKeyedSubscript: "page" as NSString)
            context.setObject(NSNumber(value: page), forKeyedSubscript: "searchPage" as NSString)
        }
        setupJSContext(context, content: jsContent ?? "", result: result)
        // URL 场景沿用全局求值（完成值即地址）；脚本无法作为程序解析（顶层 return）时退回函数包装
        let code = Self.rewriteJavaIdioms(js)
        lastExceptionBox.message = nil
        let value = isValidProgram(context, code)
            ? context.evaluateScript(code)
            : context.evaluateScript("(function(){ \(code)\n})()")
        if let exception = context.exception {
            context.exception = nil
            throw RuleError.jsError(exception.toString())
        }
        if let value, !value.isUndefined, !value.isNull {
            return Self.jsValueText(value)
        }
        if let binding = context.objectForKeyedSubscript("result"),
           !binding.isUndefined, !binding.isNull {
            return Self.jsValueText(binding)
        }
        return ""
        #else
        throw RuleError.unsupportedMode("js")
        #endif
    }

    #if canImport(JavaScriptCore)
    /// JS 值 → 文本：整数型浮点去掉小数（legado `String.format("%.0f")`），对象 / 数组转 JSON
    private static func jsValueText(_ value: JSValue) -> String {
        if value.isNumber {
            let number = value.toDouble()
            if number.isFinite, number == number.rounded(), abs(number) < 1e15 {
                return String(Int64(number))
            }
            return value.toString() ?? ""
        }
        if value.isObject, !value.isArray,
           let dict = value.toObject() as? [String: Any],
           JSONSerialization.isValidJSONObject(dict),
           let data = try? JSONSerialization.data(withJSONObject: dict),
           let text = String(data: data, encoding: .utf8) {
            // `<js>` 直接返回 `{url:…, …}` 对象时按 JSON 处理
            return text
        }
        return value.toString() ?? ""
    }
    #endif

    /// 对应 AnalyzeRule.getStringList
    func getStringList(_ rule: String, content: String, input: Any? = nil) throws -> [String] {
        let text = try getString(rule, content: content, input: input)
        return text.isEmpty ? [] : text.components(separatedBy: "\n")
    }

    /// 对应 AnalyzeRule.put
    func put(_ key: String, _ value: String) {
        variables[key] = value
        if let bookKey = bookVariableKey {
            BookVariableStore.shared.put(key, value, book: bookKey)
        }
    }

    /// 对应 AnalyzeRule.get
    func get(_ key: String) -> String {
        if let value = variables[key] { return value }
        if let bookKey = bookVariableKey, let value = BookVariableStore.shared.get(key, book: bookKey) {
            return value
        }
        return ""
    }

    /// 最近一次求值的内容（java.getElement / 调试用）
    func currentContent() -> String { jsContent ?? lastContent }

    /// java.getElement 最近一次命中的元素（bookList 的 <js> 依赖其副作用时兜底）
    func lastGetElements() -> [Element] {
        jsBridge.lastGetElementResultForJS
    }

    // MARK: - 主流程

    private func run(_ rule: String, content: String, input: Any?) throws -> Any {
        if rule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return input ?? content
        }
        lastContent = content
        var result: Any? = input
        for segment in splitSourceRule(rule) {
            switch segment.mode {
            case .js:
                // JS 段先做模板回填（legado makeUpRule 对每个 SourceRule 统一执行，
                // $N / @get / {{}} 在 JS 代码中同样生效——起点 chapterUrl 的 `$3` 依赖此行为），
                // 再执行 JS
                let filled = try substituteTemplate(
                    segment.text, input: result, content: content, substituteGroups: true
                )
                result = try evalJS(filled, result: result, content: content)
            default:
                result = try executeChain(segment.text, input: result, content: content)
            }
        }
        guard let result = result else {
            throw RuleError.emptyResult
        }
        return result
    }

    /// 整串切分：`<js>...</js>` 与 `@js:...`（对应 splitSourceRule，任意位置切分）
    private func splitSourceRule(_ rule: String) -> [RuleSegment] {
        // legado JS_PATTERN：`@js:` 吞到规则末尾（贪婪）。
        // 旧实现止于 `,{`，会把 `java.ajax(url + ',{"webView":true}')` 这类字符串里的选项截断成语法错误；
        // 地址规则的 `,{选项}` 已由 AnalyzeUrl 单独处理，这里与 legado 保持一致。
        let pattern = "<js>([\\w\\W]*?)</js>|@js:([\\w\\W]*)"
        guard let regex = RegexCache.shared.regex(pattern) else {
            return [RuleSegment(mode: .plain, text: rule)]
        }
        let nsRule = rule as NSString
        let matches = regex.matches(in: rule, range: NSRange(location: 0, length: nsRule.length))
        if matches.isEmpty {
            return [RuleSegment(mode: .plain, text: rule)]
        }
        var segments: [RuleSegment] = []
        var cursor = 0
        for match in matches {
            if match.range.location > cursor {
                let text = nsRule.substring(
                    with: NSRange(location: cursor, length: match.range.location - cursor)
                )
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    segments.append(RuleSegment(mode: .plain, text: text))
                }
            }
            let jsText: String
            if match.range(at: 1).length > 0 {
                jsText = nsRule.substring(with: match.range(at: 1))
            } else {
                jsText = nsRule.substring(with: match.range(at: 2))
            }
            segments.append(RuleSegment(mode: .js, text: jsText))
            cursor = match.range.location + match.range.length
        }
        if cursor < nsRule.length {
            let text = nsRule.substring(
                with: NSRange(location: cursor, length: nsRule.length - cursor)
            )
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                segments.append(RuleSegment(mode: .plain, text: text))
            }
        }
        return segments
    }

    /// 组合子求值（对应 legado AnalyzeByJSoup / AnalyzeByJSonPath 的 splitRule("&&", "||", "%%") 主循环）。
    ///
    /// legado 语义（小浣熊 0.1.27「规则回退」同类修复）：
    /// - 整条规则只按**顶层首个出现**的组合子类型切分；各段都以**同一个输入**求值（不是管道）；
    /// - `&&`：所有非空结果按顺序合并；`||`：取首个非空结果（空串 / null / 全空列表都算空，继续回退）；
    ///   `%%`：按第一个结果的条目数交错合并（a1, b1, a2, b2…）；
    /// - `##替换` 属于整条规则：先在顶层切出，再拼回每一段（旧实现 `a||b##x` 只有 b 会被替换）；
    /// - 含 `{{}}` / `@get:{}` / `$N` 的规则在 legado 是 Regex 字面量模式，不做组合子切分。
    /// 段内若还有别的组合子（混写），递归按其首个类型继续切分。单段一个异常不影响其它段；
    /// 全部为空且有异常时抛出第一个异常。
    private func executeChain(_ text: String, input: Any?, content: String) throws -> Any? {
        var base = text
        var suffix = ""
        if let replaceStart = RuleSplitter.topLevelReplaceStart(text) {
            base = String(text[..<replaceStart])
            suffix = String(text[replaceStart...])
        }
        guard let op = RuleSplitter.firstTopLevelOperator(base), !isTemplateLiteralRule(base) else {
            return try applyRule(text, input: input, content: content)
        }
        var results: [Any] = []
        var firstError: Error?
        for part in RuleSplitter.splitBalanced(base, by: op) {
            if part.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            let value: Any?
            do {
                value = try executeChain(part + suffix, input: input, content: content)
            } catch {
                if firstError == nil { firstError = error }
                continue
            }
            guard let value, !isEmptyValue(value) else { continue }
            results.append(value)
            if op == "||" { break }
        }
        if results.isEmpty {
            if let firstError { throw firstError }
            return nil
        }
        if results.count == 1 { return results[0] }
        if op == "%%" {
            return interleave(results.map { stringList($0) })
        }
        // && ：合并（列表展开，单值追加）
        var merged: [Any] = []
        for value in results {
            if let list = value as? [Any] {
                merged.append(contentsOf: list)
            } else {
                merged.append(value)
            }
        }
        return merged
    }

    /// legado evalMatcher：含 `@get:{` / `{{` / `$N` 的规则整体是 Regex 字面量模板，`&&` / `||` 只是文本
    private func isTemplateLiteralRule(_ rule: String) -> Bool {
        let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        // 显式模式前缀的规则交给对应解析器切分组合子
        if lower.hasPrefix("@css:") || lower.hasPrefix("@xpath:") || lower.hasPrefix("@json:")
            || trimmed.hasPrefix("@@") || trimmed.hasPrefix("$.") || trimmed.hasPrefix("$[") {
            return false
        }
        if firstTemplateStart(trimmed) != nil { return true }
        return containsGroupReference(trimmed)
    }

    /// 单条规则求值（对应 SourceRule + getString 主循环）
    /// 流程：@put 剥离 → 模式识别（原始串）→ ## 切分 + makeUpRule 回填 → 模式求值 → ## 替换
    ///
    /// 与 legado 的关键对应：
    /// - `$N` 回填只作用于 ## 之前的规则段（legado splitRegex 只处理 ruleStrArray[0]）；
    /// - Regex 模式返回回填后的字面量（legado getString 的 `else -> sourceRule.rule`），
    ///   真正的正则提取只发生在容器规则（bookList / chapterList，见 BookListAnalyzer）；
    /// - `##` 替换的 `$1` 走 NSRegularExpression 模板语义（引用 ## 模式自身分组）。
    private func applyRule(_ rule: String, input: Any?, content: String) throws -> Any? {
        var rule = rule
        if rule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return input ?? content
        }

        // ① @put:{"k":"v"} —— 先剥离并求值存入变量
        let putRules = RuleSplitter.extractPutRules(&rule)
        for putRule in putRules {
            let value = try applyRule(putRule.value, input: input, content: content)
            put(putRule.key, stringValue(value))
        }

        // ② 模式识别（对应 SourceRule.init：先前缀，后 evalMatcher / $N 覆盖）
        let mode = detectMode(rule, jsonContext: isJSONContext(input: input, content: content))

        // ③ ## 切分 + makeUpRule 回填（rule##replaceRegex##replacement[##first]）
        let parts = rule.components(separatedBy: "##")
        let baseRule = try substituteTemplate(
            parts[0], input: input, content: content, substituteGroups: true
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        let replaceRegex: String? = parts.count > 1
            ? try substituteTemplate(parts[1], input: input, content: content, substituteGroups: false)
            : nil
        let replacement: String = parts.count > 2
            ? try substituteTemplate(parts[2], input: input, content: content, substituteGroups: false)
            : ""
        let replaceFirst = parts.count > 3

        if baseRule.isEmpty {
            // 规则本身非空、只是模板回填为空（如 `@get:{name}` 变量未设置）：结果为空串。
            // 旧实现同样落到下方「返回 input」，把整条 JSON 记录 / 整页 HTML 当字段值（作者栏显示一坨 JSON）
            if !parts[0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return ""
            }
            // 纯替换规则（## 开头）：对 input / content 应用替换
            if let replaceRegex, !replaceRegex.isEmpty {
                return try applyReplacement(
                    input as? String ?? content,
                    pattern: replaceRegex, replacement: replacement,
                    firstOnly: replaceFirst, input: input, content: content
                )
            }
            return input ?? content
        }

        // ④ 按模式求值
        var result: Any?
        switch mode {
        case .js:
            result = try evalJS(baseRule, result: input, content: content)
        case .json:
            result = try applyJson(baseRule, input: input, content: content)
        case .css:
            result = try applyCssOrXPath(baseRule, input: input, content: content)
        case .xpath:
            result = try applyCssOrXPath(baseRule, input: input, content: content)
        case .regex:
            // 对应 legado getString 的 else -> sourceRule.rule：回填后字面量
            result = baseRule
        case .webJs:
            throw RuleError.unsupportedMode("WebJs（后台 WebView）")
        case .plain:
            result = baseRule
        }

        // ⑤ ## 替换（legado replaceRegex）
        if let replaceRegex, !replaceRegex.isEmpty {
            result = try applyReplacement(
                result, pattern: replaceRegex, replacement: replacement,
                firstOnly: replaceFirst, input: input, content: content
            )
        }
        return result
    }

    /// 模式识别（对应 SourceRule.init 的规则串特征判断）
    ///
    /// legado 语义（AnalyzeRule.kt SourceRule.init）：
    /// 1. 前缀初判：@CSS:/@@ → CSS；@XPath: → XPath；@Json: → JSON；$. / $[ → JSON；/ → XPath；
    /// 2. evalMatcher 覆盖：含 @get:{ 或 {{}} 且模式非 Js/Regex、且 {{ 前段不含 ## → **强制 Regex**；
    /// 3. $N 分组引用 → Regex；
    /// 4. 其余：纯字面量 → 字面量；否则 → **CSS（默认模式）**。
    private func detectMode(_ rule: String, jsonContext: Bool = false) -> RuleMode {
        let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()

        // ① 前缀初判
        var mode: RuleMode
        if lower.hasPrefix("@css:") || trimmed.hasPrefix("@@") {
            mode = .css
        } else if lower.hasPrefix("@xpath:") {
            mode = .xpath
        } else if lower.hasPrefix("@json:") {
            mode = .json
        } else if lower.hasPrefix("@js:") || trimmed.hasPrefix("<js>") {
            mode = .js
        } else if trimmed.hasPrefix("$.") || trimmed.hasPrefix("$[") {
            mode = .json
        } else if jsonContext {
            // legado SourceRule.init：`isJSON || $. || $[` → Json。
            // 内容是 JSON 时，无前缀规则（`data.name`、`{$.id}`、裸字段名）一律按 JSONPath 求值
            mode = .json
        } else if trimmed.hasPrefix("/") {
            mode = .xpath
        } else if trimmed.hasPrefix(":") {
            // legado allInOne 正则（TocRule 等容器场景；容器规则由 BookListAnalyzer 剥离前缀匹配）
            mode = .regex
        } else {
            mode = .plain
        }

        // ② evalMatcher 覆盖：@get: / {{}} 强制 Regex（优先级高于 $./ / 前缀判定）
        if mode != .js && mode != .regex {
            if let templateStart = firstTemplateStart(trimmed) {
                let prefix = String(trimmed[..<templateStart])
                if templateStart == trimmed.startIndex || !prefix.contains("##") {
                    mode = .regex
                }
            }
        }

        // ③ $N 分组引用 → Regex（legado splitRegex 只检查 `##` 之前的规则段；
        //    `class.x@text##(\d+)##第$1章` 里 replacement 的 $1 不能把整条规则改判为 Regex 字面量）
        let rulePart = trimmed.components(separatedBy: "##").first ?? trimmed
        if mode != .js && mode != .regex && containsGroupReference(rulePart) {
            mode = .regex
        }

        // ④ 纯字面量 vs 默认 CSS
        if mode == .plain {
            mode = isPlainLiteral(trimmed) ? .plain : .css
        }
        return mode
    }

    /// 当前求值上下文是否为 JSON（对应 legado AnalyzeRule.isJSON）：
    /// per-element 的 JSON 成员（字典 / 数组）或文本内容形如 `{…}` / `[…]`；HTML 元素上下文恒为 false。
    private func isJSONContext(input: Any?, content: String) -> Bool {
        if input is Element { return false }
        if input is [String: Any] { return true }
        return Self.looksLikeJSON(content)
    }

    /// legado String.isJson：去空白后 `{…}` 或 `[…]`
    static func looksLikeJSON(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = t.first, let last = t.last else { return false }
        return (first == "{" && last == "}") || (first == "[" && last == "]")
    }

    /// 首个 `@get:{` 或 `{{` 的位置
    private func firstTemplateStart(_ rule: String) -> String.Index? {
        var start: String.Index?
        // 注意是字面量查找：旧写法 "@get:\\{" 未带 .regularExpression，永远匹配不到，
        // 导致独立的 `@get:{key}` 规则被当 CSS 选择器求值 → 空结果
        if let range = rule.range(of: "@get:{") {
            start = range.lowerBound
        }
        if let range = rule.range(of: "{{"), start == nil || range.lowerBound < start! {
            start = range.lowerBound
        }
        return start
    }

    /// 是否含 `$1`..`$99` 分组引用
    private func containsGroupReference(_ rule: String) -> Bool {
        rule.range(of: "\\$\\d{1,2}", options: .regularExpression) != nil
    }

    /// 纯字面量判断：不含 CSS 语法字符、且不是已知抽取器关键字 / 纯属性名时，可作为模板字符串直出。
    /// 修复：裸抽取器（如章节链接规则 "href"）此前被判为字面量原样返回，导致章节 URL 拼成
    /// ".../href" 而 404；此处将已知抽取器关键字（text/html/href/src/title/alt/id/tag/class 等）
    /// 与纯属性名形态路由回 CSS 路径，由 LegadoCssTranslator 识别为属性抽取器。
    private func isPlainLiteral(_ rule: String) -> Bool {
        let syntaxCharacters = CharacterSet(charactersIn: ".#@[]>:")
        if rule.rangeOfCharacter(from: syntaxCharacters) != nil { return false }
        let lower = rule.lowercased()
        // 已知抽取器关键字 → 属性/文本抽取，非字面量
        if HtmlExtractor.table[lower] != nil { return false }
        // 纯属性名形态（仅 ASCII 字母数字连字符，不含中文）→ 视为 attr(name)，非字面量
        let attrAllowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        if !rule.isEmpty, rule.rangeOfCharacter(from: attrAllowed.inverted) == nil { return false }
        return true
    }

    // MARK: - CSS / XPath 模式（默认 CSS，legado 扩展语法经 LegadoCssTranslator 翻译）

    private func applyCssOrXPath(_ rule: String, input: Any?, content: String) throws -> Any? {
        let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasPrefix("@xpath:") {
            let body = String(trimmed.dropFirst(7))
            return try applyXPath(body, input: input, content: content)
        }
        // 裸 XPath（/ 或 // 开头）——legado 无需前缀标识
        if trimmed.hasPrefix("/") {
            return try applyXPath(trimmed, input: input, content: content)
        }
        // @css: / @@ / 默认 CSS 统一走翻译层（前缀保留，由 evaluateFieldRule 区分 legado 纯 CSS 模式）
        return try applyCss(trimmed, input: input, content: content)
    }

    private func applyCss(_ body: String, input: Any?, content: String) throws -> Any? {
        // per-element：input 为 Element 时在元素内选择（不含自身，对应 legado Jsoup 语义）
        if let element = input as? Element {
            let results = try HtmlRuleEngine.evaluateFieldRule(body, root: element)
            return results.isEmpty ? nil : results
        }
        let html = cssRoot(input, content: content)
        let results = try HtmlRuleEngine.shared.evaluateCss(body, rootHTML: html)
        return results.isEmpty ? nil : results
    }

    private func applyXPath(_ path: String, input: Any?, content: String) throws -> Any? {
        let html = cssRoot(input, content: content)
        let results = try HtmlRuleEngine.shared.evaluateXPath(path, rootHTML: html)
        return results.isEmpty ? nil : results
    }

    /// CSS / XPath 的求值根：优先使用上一步产出的 HTML 片段 / Element（支持 @html 链式），
    /// 否则使用页面原文 content。
    private func cssRoot(_ input: Any?, content: String) -> String {
        if let element = input as? Element {
            return (try? element.outerHtml()) ?? content
        }
        if let text = input as? String, !text.isEmpty, text.contains("<") {
            return text
        }
        return content
    }

    // MARK: - JSON 模式

    private func applyJson(_ rule: String, input: Any?, content: String) throws -> Any? {
        var path = rule
        if path.lowercased().hasPrefix("@json:") {
            path = String(path.dropFirst(6))
        }
        let root = jsonRoot(input, content: content)
        // legado AnalyzeByJSonPath.getString：规则含 `{$.xxx}` 时按模板逐个回填
        // （JSON 书源常写 `bookUrl: /book/{$.id}/` 这类拼接）
        if path.contains("{$.") {
            return Self.fillJsonTemplate(path) { inner in
                self.stringValue(JsonPath.evaluate(inner, root: root))
            }
        }
        return JsonPath.evaluate(path, root: root)
    }

    /// `{$.a}` 模板回填（花括号内为 JSONPath，可嵌套中括号）
    static func fillJsonTemplate(_ template: String, resolve: (String) -> String) -> String {
        guard let regex = RegexCache.shared.regex(#"\{(\$\.[^{}]+?)\}"#) else { return template }
        let ns = template as NSString
        var output = ""
        var cursor = 0
        for match in regex.matches(in: template, range: NSRange(location: 0, length: ns.length)) {
            output += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            output += resolve(ns.substring(with: match.range(at: 1)))
            cursor = match.range.location + match.range.length
        }
        output += ns.substring(from: cursor)
        return output
    }

    private func jsonRoot(_ input: Any?, content: String) -> Any {
        if let dictionary = input as? [String: Any] { return dictionary }
        if let array = input as? [Any] { return array }
        if let text = input as? String {
            if let parsed = parseJSON(text) { return parsed }
            return text
        }
        if let parsed = parseJSON(content) { return parsed }
        return content
    }

    private func parseJSON(_ text: String) -> Any? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    // MARK: - ## 替换（legado replaceRegex）

    /// `##` 替换：对求值结果应用 replaceRegex（replacement 的 `$1` 引用 ## 模式自身分组）
    private func applyReplacement(_ result: Any?,
                                  pattern: String,
                                  replacement: String,
                                  firstOnly: Bool,
                                  input: Any?,
                                  content: String) throws -> Any? {
        // replacement 只做 @get / {{}} 回填；$N 留给 NSRegularExpression 模板
        // （legado splitRegex 只处理 ## 前的规则段，replacement 的 $1 是正则分组引用）
        let filledReplacement = try substituteTemplate(
            replacement, input: input, content: content, substituteGroups: false
        )
        // 用 NSRegularExpression 自身统计捕获组（旧的手写计数多减了 1，`##(\d+)##$1` 的 $1 被转义成字面量）
        let groupCount = (RegexCache.shared.regex(pattern))?.numberOfCaptureGroups ?? capturingGroupCount(pattern)
        let template = safeReplacementTemplate(filledReplacement, groupCount: groupCount)

        func replace(_ text: String) -> String {
            // legado replaceRegex：正则非法时按字面量替换（runCatching.onFailure 分支）
            guard let regex = RegexCache.shared.regex(pattern) else {
                if firstOnly, let range = text.range(of: pattern) {
                    return text.replacingCharacters(in: range, with: filledReplacement)
                }
                return text.replacingOccurrences(of: pattern, with: filledReplacement)
            }
            let ns = text as NSString
            let range = NSRange(location: 0, length: ns.length)
            if firstOnly {
                // legado `###`：只返回「第一个匹配」替换后的文本；无匹配返回空串
                // （常用于 `text##.*?(\d+)章.*##$1###` 这类「提取」写法，旧实现在全文中替换首个匹配，
                // 会把匹配外的文字一并带出）
                guard let match = regex.firstMatch(in: text, range: range) else { return "" }
                return regex.replacementString(for: match, in: text, offset: 0, template: template)
            }
            return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
        }

        switch result {
        case let text as String:
            return replace(text)
        case let list as [Any]:
            return list.map { replace(stringValue($0)) }
        default:
            return result
        }
    }

    /// 统计正则 pattern 的捕获组数量（用于 $N 引用安全转义）
    private func capturingGroupCount(_ pattern: String) -> Int {
        var count = 0
        var inClass = false
        var escaped = false
        for character in pattern {
            if escaped { escaped = false; continue }
            if character == "\\" { escaped = true; continue }
            if inClass {
                if character == "]" { inClass = false }
                continue
            }
            if character == "[" { inClass = true; continue }
            if character == "(" {
                // 跳过 (?: (?= (?! 等非捕获组
                count += 1
            }
        }
        return count
    }

    /// 转义替换模板中非法的 $ 引用，避免 NSRegularExpression 抛 ObjC 异常
    private func safeReplacementTemplate(_ template: String, groupCount: Int) -> String {
        var output = ""
        let characters = Array(template)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if character == "$" {
                var cursor = index + 1
                var digits = ""
                while cursor < characters.count, characters[cursor].isNumber {
                    digits.append(characters[cursor])
                    cursor += 1
                }
                if let group = Int(digits), group >= 0, group <= groupCount {
                    output += "$\(digits)"
                    index = cursor
                    continue
                }
                output += "$$"
                index += 1
                continue
            }
            output.append(character)
            index += 1
        }
        return output
    }

    // MARK: - JS 模式

    /// 对应 AnalyzeRule.evalJS：绑定 java / source / book / cookie / result / baseUrl / src 等
    private func evalJS(_ js: String, result: Any?, content: String) throws -> Any? {
        #if canImport(JavaScriptCore)
        guard let context = jsContext else {
            throw RuleError.unsupportedMode("js")
        }
        // legado 语义：result 缺省时回退为当前内容（bookList 的 <js> 依赖此行为）
        var resultValue: Any? = result
        if let element = resultValue as? Element {
            resultValue = (try? element.outerHtml()) ?? ""
        }
        if resultValue == nil {
            resultValue = jsContent ?? content
        }
        setupJSContext(context, content: jsContent ?? content, result: resultValue)
        return try evaluateJSInContext(context, js: js)
        #else
        throw RuleError.unsupportedMode("js")
        #endif
    }

    /// 公共 JS 上下文绑定（对应 legado evalJS 的 bindings）
    #if canImport(JavaScriptCore)
    /// legado 书源 searchUrl / bookList 里大量调用的全局函数与对象，需在求值前注入：
    /// - getsurl()  → 书源基准 URL（八叉书库等 searchUrl 用）
    /// - gethd()    → 书源 header 对象（同上）
    /// - webView()  → 已桥接到 java.webView（素书卷过冷却）
    /// - Packages  → Java 包 shim（58小说网用 Packages.java.net.URLDecoder）
    private static let contextHelpers = """
    function getsurl(){ try{ return source.bookSourceUrl; }catch(e){ return ''; } }
    function gethd(){ try{ var h=source.header; if(!h) return {}; return JSON.parse(h); }catch(e){ return {}; } }
    function webView(a,b,c){ try{ return java.webView(b, c); }catch(e){ return ''; } }
    function startBrowser(a,b){ try{ return java.startBrowser(a, b); }catch(e){ return ''; } }
    var Packages = { java: { net: { URLDecoder: { decode: function(s){ try{ return decodeURIComponent(s); }catch(e){ return s; } } } } } };
    if (typeof __legadoJsoup !== 'undefined') {
      Packages.org = { jsoup: { Jsoup: __legadoJsoup } };
      if (typeof org === 'undefined') { var org = Packages.org; }
    }
    """

    /// Java 语义兼容垫片（参考六阅 1.0.7 的书源兼容修复）：
    /// - 列表结果补 `toArray()` / `toArrayList()` / `size()` / `get()` 等 Java 集合方法；
    /// - 字符串补 `contains` / `equals` / `isEmpty` / `matches` / `getBytes()`；
    /// - 列表元素在本引擎里是 HTML 字符串，补 `attr(name)` 从首个标签解析属性；
    /// - `getBytes()` 返回有符号字节数组，`String(bytes)` 按 UTF-8 解码（Java `new String(byte[])` 语义）。
    /// `xxx.length()` 无法靠原型修补（JS 字符串 length 是只读属性），由 `rewriteJavaIdioms` 在求值前改写。
    private static let javaCompatShims = #"""
(function(){
  function def(proto, name, fn){ if (!Object.prototype.hasOwnProperty.call(proto, name)) { try { Object.defineProperty(proto, name, { value: fn, writable: true, configurable: true, enumerable: false }); } catch(e){} } }
  function utf8Decode(bytes){
    var out = '', i = 0;
    while (i < bytes.length) {
      var c = bytes[i++] & 0xff;
      if (c < 0x80) { out += String.fromCharCode(c); }
      else if (c < 0xe0) { out += String.fromCharCode(((c & 0x1f) << 6) | (bytes[i++] & 0x3f)); }
      else if (c < 0xf0) { out += String.fromCharCode(((c & 0x0f) << 12) | ((bytes[i++] & 0x3f) << 6) | (bytes[i++] & 0x3f)); }
      else { var cp = ((c & 0x07) << 18) | ((bytes[i++] & 0x3f) << 12) | ((bytes[i++] & 0x3f) << 6) | (bytes[i++] & 0x3f); cp -= 0x10000; out += String.fromCharCode(0xd800 + (cp >> 10), 0xdc00 + (cp & 0x3ff)); }
    }
    return out;
  }
  function javaBytes(arr){ Object.defineProperty(arr, 'toString', { value: function(){ return utf8Decode(this); }, enumerable: false, configurable: true, writable: true }); return arr; }
  var AP = Array.prototype, SP = String.prototype;
  def(AP, 'toArray', function(){ return this.slice(); });
  def(AP, 'toArrayList', function(){ return this.slice(); });
  def(AP, 'size', function(){ return this.length; });
  def(AP, 'get', function(i){ return this[i]; });
  def(AP, 'isEmpty', function(){ return this.length === 0; });
  def(AP, 'add', function(v){ this.push(v); return true; });
  def(AP, 'contains', function(v){ return this.indexOf(v) >= 0; });
  def(SP, 'contains', function(s){ return this.indexOf(String(s)) >= 0; });
  def(SP, 'equals', function(s){ return String(this) === String(s); });
  def(SP, 'equalsIgnoreCase', function(s){ return String(this).toLowerCase() === String(s).toLowerCase(); });
  def(SP, 'isEmpty', function(){ return this.length === 0; });
  def(SP, 'matches', function(re){ try { return new RegExp('^(?:' + re + ')$').test(String(this)); } catch(e){ return false; } });
  def(SP, 'getBytes', function(){
    var s = unescape(encodeURIComponent(String(this))), out = [];
    for (var i = 0; i < s.length; i++) { var b = s.charCodeAt(i); out.push(b > 127 ? b - 256 : b); }
    return javaBytes(out);
  });
  def(SP, 'attr', function(name){
    var m = String(this).match(/^\s*<[^>]*>/); if (!m) return '';
    var re = new RegExp('\\s' + String(name).replace(/[.*+?^${}()|[\]\\]/g, '\\$&') + '\\s*=\\s*(?:"([^"]*)"|\'([^\']*)\'|([^\\s>]+))', 'i');
    var r = m[0].match(re); return r ? (r[1] != null ? r[1] : (r[2] != null ? r[2] : r[3])) : '';
  });
  if (typeof Packages !== 'undefined' && Packages.java) {
    Packages.java.lang = Packages.java.lang || {};
    // 普通调用返回原始字符串；`new` 调用必须返回对象（构造函数返回原始值会被 new 丢弃），
    // 此时返回 String 包装对象，由 JsBytes.from 识别并按字符串取字节（审计 #16）
    Packages.java.lang.String = function(v){ var s = String((v && typeof v === "object" && v.length !== undefined && typeof v[0] === "number") ? utf8Decode(v) : (v == null ? '' : v)); return new.target ? new String(s) : s; };
  }
})();
"""#

    /// 求值前改写 JS 中无法靠垫片兼容的 Java 写法：`s.length()` → `s.length`
    static func rewriteJavaIdioms(_ js: String) -> String {
        js.replacingOccurrences(of: #"\.length\(\s*\)"#, with: ".length", options: .regularExpression)
    }

    /// 是否已注入全局辅助函数与 jsLib（每个 JSContext 只注入一次）
    private var didInjectHelpers = false

    private func setupJSContext(_ context: JSContext, content: String, result: Any?) {
        context.setObject(content, forKeyedSubscript: "src" as NSString)
        context.setObject(jsBridge.baseUrl, forKeyedSubscript: "baseUrl" as NSString)
        context.setObject(jsBridge.chapterTitle, forKeyedSubscript: "chapter" as NSString)
        context.setObject(jsBridge.chapterTitle, forKeyedSubscript: "title" as NSString)
        context.setObject(jsBridge.nextChapterUrl, forKeyedSubscript: "nextChapterUrl" as NSString)
        if let sourceProxy = jsBridge.sourceProxyForJS {
            context.setObject(sourceProxy, forKeyedSubscript: "source" as NSString)
        }
        if let bookProxy = jsBridge.bookProxyForJS {
            context.setObject(bookProxy, forKeyedSubscript: "book" as NSString)
        }
        context.setObject(jsBridge.cookieProxyForJS, forKeyedSubscript: "cookie" as NSString)

        // 注入全局辅助函数 + 书源 jsLib（首次求值才注入，避免重复）
        if !didInjectHelpers {
            context.evaluateScript(Self.contextHelpers)
            context.evaluateScript(Self.javaCompatShims)
            if let jsLib = jsBridge.jsLib, !jsLib.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                context.evaluateScript(Self.rewriteJavaIdioms(jsLib))
            }
            didInjectHelpers = true
        }

        if let text = result as? String {
            context.setObject(text, forKeyedSubscript: "result" as NSString)
        } else if let list = result as? [String] {
            context.setObject(list as NSArray, forKeyedSubscript: "result" as NSString)
        } else if let list = result as? [Any] {
            // JsonPath `$..vod_play_url` 等返回 [Any]；旧实现走 String(describing:)
            // 会把数组变成 "[...]" 文本，JS 里的 result[0] 取到的是 "[" 而非首元素。
            context.setObject(list as NSArray, forKeyedSubscript: "result" as NSString)
        } else if result == nil {
            context.setObject(NSNull(), forKeyedSubscript: "result" as NSString)
        } else {
            context.setObject(String(describing: result!), forKeyedSubscript: "result" as NSString)
        }
    }

    /// 求回 JS「脚本完成值」（审计 #5）。
    ///
    /// legado 的 evalJS 等价于全局 `eval`，脚本最后一条表达式的值就是规则结果。
    /// 流通书源大量依赖此语义：
    /// - 目录规则 `$..vod_play_url\n@js: … json.push(…); json`（末尾裸变量返回数组）；
    /// - 正文规则 `@js: java.startBrowser(url,title); '<p>播放</p>'`（末尾字符串字面量）；
    /// - `function f(s){ return … }; f(result)`（**内部函数**里有 return，完成值仍是 f(result)）。
    ///
    /// 旧实现只要源码里出现 `\breturn\b`（包括内部函数的 return）就改用 `(function(){…})()`
    /// 包装，第三种写法的完成值丢失 → 字段 / 正文为空。
    /// 现在：先用 JSCheckScriptSyntax 判断脚本能否作为程序解析（只解析不执行）：
    /// 能 → 走 `eval` 取完成值；不能（典型是顶层 `return`）→ 才退回函数包装。
    /// 两条路径都不会执行两次脚本（避免 java.ajax 等副作用重复）。
    private func runScriptForCompletion(_ context: JSContext, _ js: String) -> JSValue? {
        if isValidProgram(context, js),
           let data = try? JSONSerialization.data(withJSONObject: [js], options: []),
           let literal = String(data: data, encoding: .utf8), literal.count >= 2 {
            let encoded = String(literal.dropFirst().dropLast())
            return context.evaluateScript("(function(){ return eval(\(encoded)); })()")
        }
        return context.evaluateScript("(function(){ \(js)\n})()")
    }

    /// 语法检查缓存：目录 3000 项 × 字段 JS 时同一脚本反复求值，避免重复解析
    private var syntaxCache: [String: Bool] = [:]

    private func isValidProgram(_ context: JSContext, _ code: String) -> Bool {
        if let cached = syntaxCache[code] { return cached }
        let script = JSStringCreateWithUTF8CString(code)
        defer { JSStringRelease(script) }
        let ok = JSCheckScriptSyntax(context.jsGlobalContextRef, script, nil, 1, nil)
        if syntaxCache.count > 512 { syntaxCache.removeAll() }
        syntaxCache[code] = ok
        return ok
    }

    private func evaluateJSInContext(_ context: JSContext, js: String) throws -> Any? {
        lastExceptionBox.message = nil
        let value = runScriptForCompletion(context, Self.rewriteJavaIdioms(js))
        if let exception = context.exception {
            context.exception = nil
            throw RuleError.jsError(exception.toString())
        }
        guard let value = value, !value.isUndefined, !value.isNull else {
            // 未捕获异常导致无返回值：报出真实原因，而不是笼统的「规则求值为空」
            if let message = lastExceptionBox.message {
                lastExceptionBox.message = nil
                throw RuleError.jsError(message)
            }
            return nil
        }
        // 保留数组 / 字典类型：BookListAnalyzer.items 需要按元素拆分，
        // 旧实现一律 toString 会把 JSON 字符串数组压成逗号连接的单个字符串。
        if value.isArray { return value.toArray() }
        if let dict = value.toObject() as? [String: Any] { return dict }
        return value.toString() ?? ""
    }
    #endif

    // MARK: - 模板回填（对应 makeUpRule）

    /// substituteGroups = true 时替换 $1..$99（makeUpRule 语义，先于求值）
    private func substituteTemplate(_ template: String,
                                    input: Any?,
                                    content: String,
                                    substituteGroups: Bool) throws -> String {
        var output = template

        // @get:{key}：单趟回填，回填出来的值不再参与扫描
        //（旧实现每次从头 range(of:)，值里若含 `@get:{` / `{{` 会被二次求值，且最多 50 次）
        if output.contains("@get:{") {
            var rendered = ""
            var rest = Substring(output)
            while let open = rest.range(of: "@get:{") {
                rendered += rest[..<open.lowerBound]
                let after = rest[open.upperBound...]
                guard let close = after.firstIndex(of: "}") else {
                    rendered += rest[open.lowerBound...]
                    rest = Substring("")
                    break
                }
                rendered += get(String(after[..<close]))
                rest = after[after.index(after: close)...]
            }
            rendered += rest
            output = rendered
        }

        // {{js}} 或 {{嵌套规则}}：单趟扫描 + 花括号配对找 `}}`
        //（旧正则 `\{\{[\w\W]*?\}\}` 遇到 `{{ JSON.stringify({a:1})}}` 会在内部 `}}` 处截断；
        //  回填值里出现的 `{{` 也会被当模板再求值）
        if output.contains("{{") {
            var rendered = ""
            var rest = Substring(output)
            while let open = rest.range(of: "{{") {
                rendered += rest[..<open.lowerBound]
                let after = rest[open.upperBound...]
                guard let close = AnalyzeUrl.matchingTemplateEnd(after) else {
                    rendered += rest[open.lowerBound...]
                    rest = Substring("")
                    break
                }
                let inner = String(after[..<close.lowerBound])
                let trimmed = inner.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix("@") || trimmed.hasPrefix("$.") || trimmed.hasPrefix("$[") || trimmed.hasPrefix("//") {
                    // 嵌套规则：带 input 求值（per-element 时按元素回填）
                    rendered += try getString(trimmed, content: content, input: input)
                } else {
                    rendered += stringValue(try evalJS(inner, result: input, content: content))
                }
                rest = after[close.upperBound...]
            }
            rendered += rest
            output = rendered
        }

        // $1..$99 正则分组回填（makeUpRule：result 为 List 时按分组回填；
        // per-element 场景由调用方维护 lastRegexGroups）
        if substituteGroups, let regex = RegexCache.shared.regex("\\$\\d{1,2}") {
            let matches = regex.matches(in: output, range: NSRange(location: 0, length: (output as NSString).length))
            for match in matches.reversed() {
                let current = output as NSString
                let range = match.range
                let token = current.substring(with: range)
                if let index = Int(String(token.dropFirst())), index < lastRegexGroups.count {
                    output = current.replacingCharacters(in: range, with: lastRegexGroups[index])
                }
            }
        }
        return output
    }

    private func makeUp(_ result: String, content: String) throws -> String {
        try substituteTemplate(result, input: nil, content: content, substituteGroups: true)
    }

    // MARK: - 值转换工具

    private func stringValue(_ value: Any?) -> String {
        switch value {
        case nil:
            return ""
        case is NSNull:
            return ""
        case let text as String:
            return text
        case let element as Element:
            return (try? element.outerHtml()) ?? ""
        case let list as [Any]:
            return list.map { stringValue($0) }.joined(separator: "\n")
        case let dictionary as [String: Any]:
            if let data = try? JSONSerialization.data(withJSONObject: dictionary, options: [.sortedKeys]),
               let text = String(data: data, encoding: .utf8) {
                return text
            }
            return String(describing: dictionary)
        case let number as NSNumber:
            // JSON 布尔值按 legado（Jayway → Boolean.toString）输出 true / false
            #if canImport(Darwin)
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue ? "true" : "false"
            }
            #endif
            return number.stringValue
        default:
            return String(describing: value)
        }
    }

    private func stringList(_ value: Any?) -> [String] {
        if let list = value as? [String] { return list }
        if let list = value as? [Any] { return list.map { stringValue($0) } }
        let text = stringValue(value)
        return text.isEmpty ? [] : text.components(separatedBy: "\n")
    }

    /// 回退判空（`||`）：nil、JSON null、空串、元素全为空的列表都算空（旧实现 `[""]` / `[null]` 算非空，
    /// 导致首选规则命中空字段时不再尝试后面的备选）
    private func isEmptyValue(_ value: Any?) -> Bool {
        switch value {
        case nil:
            return true
        case is NSNull:
            return true
        case let text as String:
            return text.isEmpty
        case let list as [Any]:
            return list.allSatisfy { isEmptyValue($0) }
        default:
            return false
        }
    }

    /// %% 交错合并（legado：以第一个列表的条目数为准，依次取各列表同下标条目 a1, b1, a2, b2…）
    private func interleave(_ lists: [[String]]) -> [String] {
        guard let first = lists.first else { return [] }
        var output: [String] = []
        for index in first.indices {
            for list in lists where index < list.count {
                output.append(list[index])
            }
        }
        return output
    }
}
