import Foundation
import CommonCrypto
import SwiftSoup
#if canImport(JavaScriptCore)
import JavaScriptCore
#endif

// MARK: - 桥错误

enum JsBridgeError: LocalizedError {
    case invalidURL
    case timeout
    case noEngine

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "链接格式不正确"
        case .timeout: return "网络请求超时"
        case .noEngine: return "规则引擎上下文缺失"
        }
    }
}

// MARK: - 响应对象（java.connect / java.get(url, opts) 返回）

/// JS 侧 `.body() / .headers() / .code()` 链式调用（对应 legado StrResponse）
@objc protocol JsResponseExports: JSExport {
    func body() -> String
    func headers() -> [String: String]
    func code() -> Int
    func raw() -> String
    func message() -> String
    // jsoup Connection.Response 风格（java.get / java.post 返回值在 legado 中是 jsoup Response）
    func statusCode() -> Int
    func header(_ name: String) -> String
    func cookies() -> [String: String]
    func url() -> String
}

@objc final class JsResponse: NSObject, JsResponseExports {
    private let bodyText: String
    private let headerMap: [String: String]
    private let statusCodeValue: Int
    private let statusMessage: String

    private let requestURL: String

    init(body: String, headers: [String: String], code: Int, message: String = "", url: String = "") {
        bodyText = body
        headerMap = headers
        statusCodeValue = code
        statusMessage = message
        requestURL = url
        super.init()
    }

    func body() -> String { bodyText }
    func headers() -> [String: String] { headerMap }
    func code() -> Int { statusCodeValue }
    func raw() -> String { bodyText }
    func message() -> String { statusMessage }
    func statusCode() -> Int { statusCodeValue }
    func header(_ name: String) -> String {
        headerMap.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value ?? ""
    }
    /// Set-Cookie → 名值字典
    func cookies() -> [String: String] {
        var result: [String: String] = [:]
        let raw = header("Set-Cookie")
        for part in raw.components(separatedBy: CharacterSet(charactersIn: ",;")) {
            let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2 else { continue }
            let lower = pair[0].lowercased()
            if ["path", "domain", "expires", "max-age", "samesite"].contains(lower) { continue }
            result[pair[0]] = pair[1]
        }
        return result
    }
    func url() -> String { requestURL }
}

// MARK: - 书源代理（source.*）

@objc protocol JsSourceExports: JSExport {
    func getKey() -> String
    func getVariable() -> String
    func setVariable(_ value: String)
    func getLoginInfoMap() -> [String: String]
    /// legado BaseSource.put / get：书源级持久变量（`source.put('token', t)`）
    func put(_ key: String, _ value: String) -> String
    func get(_ key: String) -> String
    func getLoginInfo() -> String
    func getLoginHeader() -> String
    var bookSourceUrl: String { get }
    var bookSourceName: String { get }
    var bookSourceGroup: String { get }
    var bookSourceComment: String { get }
    var loginUrl: String { get }
    var header: String { get }
    var exploreUrl: String { get }
    var searchUrl: String { get }
}

@objc final class JsSource: NSObject, JsSourceExports {
    private let source: BookSource

    init(source: BookSource) {
        self.source = source
        super.init()
    }

    func getKey() -> String { source.bookSourceUrl }

    func getVariable() -> String {
        SourceVariableStore.get(source.bookSourceUrl) ?? source.variable ?? ""
    }

    func setVariable(_ value: String) {
        SourceVariableStore.set(value, for: source.bookSourceUrl)
    }

    func getLoginInfoMap() -> [String: String] { source.loginInfo ?? [:] }

    func put(_ key: String, _ value: String) -> String {
        SourceVariableStore.set(value, for: "v_\(source.bookSourceUrl)_\(key)")
        return value
    }

    func get(_ key: String) -> String {
        SourceVariableStore.get("v_\(source.bookSourceUrl)_\(key)") ?? ""
    }

    /// 登录信息（JSON 文本）
    func getLoginInfo() -> String {
        guard let info = source.loginInfo, !info.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: info),
              let text = String(data: data, encoding: .utf8) else { return "" }
        return text
    }

    /// 登录头（由 source.put('loginHeader', …) 或登录 JS 写入）
    func getLoginHeader() -> String {
        SourceVariableStore.get("loginHeader_\(source.bookSourceUrl)") ?? get("loginHeader")
    }

    var bookSourceUrl: String { source.bookSourceUrl }
    var bookSourceName: String { source.bookSourceName }
    var bookSourceGroup: String { source.bookSourceGroup ?? "" }
    var bookSourceComment: String { source.bookSourceComment }
    var loginUrl: String { source.loginUrl ?? "" }
    var header: String { source.header ?? "" }
    var exploreUrl: String { source.exploreUrl ?? "" }
    var searchUrl: String { source.searchUrl ?? "" }
}

// MARK: - 书籍代理（book.*）

@objc protocol JsBookExports: JSExport {
    var bookUrl: String { get }
    var origin: String { get }
    var name: String { get }
    var author: String { get }
    var originName: String { get }
    /// legado Book.getVariable(key) / putVariable(key, value)：书籍级变量（与 @put / java.put 同一张表）
    func getVariable(_ key: JSValue?) -> String
    func putVariable(_ key: String, _ value: JSValue?) -> String
}

@objc final class JsBook: NSObject, JsBookExports {
    private let book: Book

    init(book: Book) {
        self.book = book
        super.init()
    }

    var bookUrl: String { book.bookUrl ?? "" }
    /// legado Book.origin = 书籍在书源上的地址（与 bookUrl 同源）
    var origin: String { book.bookUrl ?? "" }
    var name: String { book.title }
    var author: String { book.author }
    var originName: String { book.originName ?? "" }

    func getVariable(_ key: JSValue?) -> String {
        guard let bookKey = BookVariableStore.key(for: book.bookUrl) else { return "" }
        guard let key, !key.isUndefined, !key.isNull, let name = key.toString() else {
            // 无参：返回整张变量表的 JSON（legado Book.variable 文本）
            let all = BookVariableStore.shared.variables(book: bookKey)
            guard let data = try? JSONSerialization.data(withJSONObject: all),
                  let text = String(data: data, encoding: .utf8) else { return "" }
            return text
        }
        return BookVariableStore.shared.get(name, book: bookKey) ?? ""
    }

    func putVariable(_ key: String, _ value: JSValue?) -> String {
        let text = value.map { ($0.isUndefined || $0.isNull) ? "" : ($0.toString() ?? "") } ?? ""
        if let bookKey = BookVariableStore.key(for: book.bookUrl) {
            BookVariableStore.shared.put(key, text, book: bookKey)
        }
        return text
    }
}

// MARK: - 同步结果盒（泛型，文件作用域）

/// 跨 semaphore 传递 async 求值结果的泛型盒（信号量建立 happens-before，无需加锁）
private final class ResultBox<T> {
    var result: Result<T, Error>?
}

// MARK: - java.* 桥（对应 legado JsExtensions 常用子集）

/// 注入 JavaScriptCore 的 `java` 对象。
///
/// 与 legado JsExtensions 对齐的常用方法：
/// - 变量：put / get（get 单参为变量读取，带 options 为网络 GET——legado 同名重载的兼容实现）
/// - 网络：ajax / connect / get(url, opts) / post（同步 URLSession + 信号量，JS 无 async）
/// - 规则：getString / getStringList / getElement / setContent
/// - UI：toast / longToast / startBrowserAwait（WebView + cookie 回写）
/// - 编码：base64 / hex / md5 / encodeURI / timeFormat
/// - 其他：androidId / getCookie / setCookie / removeCookie / getVerificationCode / log
@objc protocol JsJavaBridgeExports: JSExport {
    // 变量（单参 get 为变量读取）
    func put(_ key: String, _ value: JSValue?) -> String
    func get(_ keyOrUrl: String, _ options: JSValue?) -> NSObject?
    // 网络
    func ajax(_ url: JSValue?, _ headers: JSValue?) -> String
    func ajaxAll(_ urls: JSValue?) -> [JsResponse]
    func connect(_ url: String, _ headers: JSValue?) -> JsResponse
    func post(_ url: String, _ body: JSValue?, _ headers: JSValue?) -> JsResponse
    // 规则
    func getString(_ rule: String, _ isUrl: JSValue?) -> String
    func getStringList(_ rule: String, _ isUrl: JSValue?) -> [String]
    func getElement(_ rule: String) -> [String]
    func getElements(_ rule: String) -> [String]
    func setContent(_ content: JSValue?, _ baseUrl: JSValue?)
    // UI
    func toast(_ message: String)
    func longToast(_ message: String)
    /// legado-E 发现控件：动作执行完后重新解析发现分类
    func refreshExplore()
    func startBrowserAwait(_ url: String, _ title: String) -> String
    /// legado `java.startBrowser(url,title)`：立即把地址交给外部浏览器播放，不阻塞。
    /// 影视类书源不把播放地址写进 ruleContent 返回值，而是靠这个副作用传出。
    func startBrowser(_ url: String, _ title: String)
    // webView（legado java.webView(url, tag, js)：加载页面并设置 Cookie，常用于过冷却/验证）
    func webView(_ url: String, _ tag: String, _ javaScript: String) -> String
    // 编码
    func base64Encode(_ text: String) -> String
    func base64Decode(_ text: String, _ charset: JSValue?) -> String
    func hexEncode(_ text: String) -> String
    func hexDecode(_ text: String) -> String
    func hexDecodeToString(_ text: String) -> String
    func md5Encode(_ text: String) -> String
    func md5Encode16(_ text: String) -> String
    func encodeURI(_ text: String, _ enc: JSValue?) -> String
    func decodeURI(_ text: String, _ enc: JSValue?) -> String
    func timeFormat(_ timestamp: JSValue?) -> String
    // 其他
    func androidId() -> String
    func getCookie(_ url: String, _ key: JSValue?) -> String
    func setCookie(_ url: String, _ cookie: String)
    func removeCookie(_ url: String)
    func getVerificationCode(_ hint: String) -> String
    func log(_ message: String)
    func getSource() -> JsSource?
}

@objc final class JsJavaBridge: NSObject, JsJavaBridgeExports, JsJavaBridgeExtraExports {

    // MARK: - 上下文

    weak var engine: RuleEngine?
    weak var jsContext: JSContext?

    var source: BookSource? {
        didSet {
            sourceProxy = source.map { JsSource(source: $0) }
            jsLib = source?.jsLib
        }
    }
    /// 书源级 jsLib（智能书库等书源在 searchUrl / bookList 里调用 jsLib 定义的函数，如 zzPost）
    var jsLib: String?
    var book: Book? {
        didSet { bookProxy = book.map { JsBook(book: $0) } }
    }
    var baseUrl: String = ""
    var chapterTitle: String = ""
    var nextChapterUrl: String = ""

    /// toast 回调（UI 层注入）
    var toastHandler: ((String) -> Void)?
    /// java.refreshExplore() 被调用过（发现控件动作读取后清零）
    var exploreRefreshRequested = false

    private var sourceProxy: JsSource?
    private var bookProxy: JsBook?
    /// 每个引擎实例独立的 JsCookie——JSCore 对同一 ObjC 对象在多个 JSContext
    /// 的并发导出非线程安全（20 路并发搜索时共享单例会触发数据竞争崩溃），
    /// 必须每实例新建。
    private var cookieProxy = JsCookie()

    /// java.getElement 最近一次命中缓存的元素（legado 起点等书源的 bookList <js>
    /// 不返回元素、依赖 getElement 的副作用，此处供 BookListAnalyzer 兜底读取）
    private(set) var lastGetElementResult: [Element] = []

    /// evalJS 绑定用（RuleEngine 读取）
    var sourceProxyForJS: JsSource? { sourceProxy }
    var bookProxyForJS: JsBook? { bookProxy }
    var cookieProxyForJS: JsCookie { cookieProxy }
    var lastGetElementResultForJS: [Element] { lastGetElementResult }

    // MARK: - WebView（startBrowserAwait）

    /// 全局 WebView 呈现回调（App 启动时注入；nil 时降级为直接抓取）
    static var webViewPresenter: ((String, String) -> Void)?
    /// 批量自动化场景（多源搜索等）置 true：startBrowserAwait 不再弹 UI，
    /// 降级为直接抓取。书源 JS 多以 `try{java.webView(...)}catch(e){}` 取副作用
    /// （素书卷过冷却等），丢弃返回值——降级不影响 JS 继续；个别真依赖
    /// 浏览器执行结果的源会失败并进入逐源报错，属可接受降级。
    static var suppressWebViewUI: Bool = false
    /// 正在等待 WebView 完成的桥实例（finishWebView 路由用）
    static weak var pendingWebViewBridge: JsJavaBridge?

    private let webViewLock = NSLock()
    private var webViewSemaphore: DispatchSemaphore?
    private var webViewHTML: String = ""

    // MARK: - 同步网络（JavaScriptCore 无 Continuation，用信号量等待 async 请求）

    /// 同步执行 async 网络请求。Task.detached 避免继承调用方 actor 上下文导致死锁；
    /// 桥内统一入口、统一超时，禁止在桥内再嵌套 async 回调。
    private func runSyncNetwork<T>(timeout: TimeInterval = 20,
                                   _ body: @escaping () async throws -> T) throws -> T {
        let semaphore = DispatchSemaphore(value: 0)
        let box = ResultBox<T>()
        let task = Task.detached {
            do {
                box.result = .success(try await body())
            } catch {
                box.result = .failure(error)
            }
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + timeout) == .success else {
            task.cancel()
            throw JsBridgeError.timeout
        }
        return try box.result!.get()
    }

    private func performSyncRequest(urlString: String,
                                    method: String,
                                    body: Data?,
                                    headers: [String: String],
                                    charset: String? = nil) throws -> (String, [String: String], Int) {
        guard let url = URLSanitizer.sanitize(urlString) ?? URL(string: urlString) else {
            throw JsBridgeError.invalidURL
        }
        var requestHeaders = headers
        if source?.enabledCookieJar == false {
            requestHeaders[CookieStore.jarOffHeader] = "1"
        }
        let headers = requestHeaders
        let (data, response) = try runSyncNetwork {
            if method == "POST" || body != nil {
                return try await NetworkService.shared.fetchDataWithBody(
                    from: url, method: method, body: body, headers: headers
                )
            }
            return try await NetworkService.shared.fetchDataWithResponse(
                from: url, headers: headers
            )
        }
        // 选项 charset 优先（legado AnalyzeUrl charset 同时作用于响应解码）
        let text = (try? NetworkService.decodeText(data, charset: charset ?? response.textEncodingName)) ?? ""
        var headerMap: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            if let key = key as? String {
                headerMap[key] = String(describing: value)
            }
        }
        return (text, headerMap, response.statusCode)
    }

    /// 在 JS 上下文抛出异常（桥内禁止 throws，统一转 JS 异常）
    private func raise(_ message: String) {
        #if canImport(JavaScriptCore)
        guard let context = jsContext else { return }
        context.exception = JSValue(newErrorFromMessage: message, in: context)
        #endif
    }

    // MARK: - 选项解析

    private struct RequestOptions {
        var method: String?
        var body: String?
        var headers: [String: String] = [:]
    }

    /// JS 选项对象 → 请求参数。
    /// 兼容两种形态：`{headers:{...}, method:...}` 与直接把键当请求头（legado java.get(url, headerMap)）。
    private func parseOptions(_ options: JSValue?) -> RequestOptions {
        guard let options, !options.isUndefined, !options.isNull,
              let dict = options.toObject() as? [String: Any] else {
            return RequestOptions()
        }
        var result = RequestOptions()
        if let method = dict["method"] as? String { result.method = method.uppercased() }
        if let body = dict["body"] { result.body = String(describing: body) }
        if let headers = dict["headers"] as? [String: Any] {
            for (key, value) in headers { result.headers[key] = String(describing: value) }
        } else {
            for (key, value) in dict where key != "method" && key != "body" {
                result.headers[key] = String(describing: value)
            }
        }
        return result
    }

    /// body 参数编码（审计 #15）：字符串（含 String 包装对象）原样；普通对象按表单编码
    /// （`k=v&k2=v2`，值做 URL 编码；请求头声明 JSON 时发 JSON）；其余退回 toString。
    /// 旧实现先 `toString()`——对象的 toString 永远非 nil（"[object Object]"），字典分支走不到。
    private func encodeBody(_ body: JSValue?, fallback: String?, headers: inout [String: String]) -> Data? {
        guard let body, !body.isUndefined, !body.isNull else {
            return fallback?.data(using: .utf8)
        }
        if let text = JsBytes.primitiveString(body) {
            return text.data(using: .utf8)
        }
        if body.isObject, !body.isArray, let dict = body.toObject() as? [String: Any] {
            let contentType = headers.first { $0.key.caseInsensitiveCompare("Content-Type") == .orderedSame }?.value ?? ""
            if contentType.lowercased().contains("json"),
               JSONSerialization.isValidJSONObject(dict),
               let data = try? JSONSerialization.data(withJSONObject: dict) {
                return data
            }
            let form = dict.keys.sorted().map { key -> String in
                let value = dict[key]
                let text: String
                switch value {
                case let s as String: text = s
                case let n as NSNumber: text = n.stringValue
                case nil, is NSNull: text = ""
                default:
                    if let v = value, JSONSerialization.isValidJSONObject(v),
                       let data = try? JSONSerialization.data(withJSONObject: v),
                       let json = String(data: data, encoding: .utf8) {
                        text = json
                    } else {
                        text = String(describing: value!)
                    }
                }
                return "\(key)=\(AnalyzeUrl.urlEncode(text, encoding: .utf8))"
            }.joined(separator: "&")
            if contentType.isEmpty {
                headers["Content-Type"] = "application/x-www-form-urlencoded"
            }
            return form.data(using: .utf8)
        }
        if let text = body.toString() { return text.data(using: .utf8) }
        return fallback?.data(using: .utf8)
    }

    private func isURLLike(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://") || text.contains("://")
    }

    // MARK: - 变量

    /// legado java.put 返回写入的值（书源常写 `var a = java.put('k', v)`）
    func put(_ key: String, _ value: JSValue?) -> String {
        let text = value.map { ($0.isUndefined || $0.isNull) ? "" : ($0.toString() ?? "") } ?? ""
        engine?.put(key, text)
        return text
    }

    /// 单参 = 变量读取（legado java.get(key)）；带 options 或 URL 形态 = 网络 GET
    func get(_ keyOrUrl: String, _ options: JSValue?) -> NSObject? {
        let hasOptions = options.map { !$0.isUndefined && !$0.isNull } ?? false
        if !hasOptions && !isURLLike(keyOrUrl) {
            // 显式桥接为 NSString，满足 NSObject? 返回类型
            return (engine?.get(keyOrUrl) ?? "") as NSString
        }
        let parsed = parseOptions(options)
        do {
            let (text, headers, code) = try performSyncRequest(
                urlString: keyOrUrl, method: parsed.method ?? "GET", body: nil, headers: parsed.headers
            )
            return JsResponse(body: text, headers: headers, code: code)
        } catch {
            raise(error.localizedDescription)
            return nil
        }
    }

    // MARK: - 网络

    /// legado java.ajax(url)：url 可带 `,{"method":…,"body":…,"headers":…,"charset":…}` 选项（走 AnalyzeUrl），
    /// 也可是数组（取首项）。失败时与 legado 一致**不抛异常**，返回错误信息文本。
    func ajax(_ url: JSValue?, _ headers: JSValue?) -> String {
        let rule: String
        if let url, url.isArray, let first = url.atIndex(0), !first.isUndefined {
            rule = first.toString() ?? ""
        } else {
            rule = url?.toString() ?? ""
        }
        let extra = parseOptions(headers).headers
        do {
            return try analyzedRequest(rule, extraHeaders: extra).body()
        } catch {
            print("[rule-js] ajax 失败 \(rule): \(error.localizedDescription)")
            return error.localizedDescription
        }
    }

    /// legado java.ajaxAll(urls)：顺序请求（JS 同步语义），返回响应对象数组
    func ajaxAll(_ urls: JSValue?) -> [JsResponse] {
        guard let urls, !urls.isUndefined, !urls.isNull else { return [] }
        let list = (urls.toArray() ?? []).map { "\($0)" }
        return list.map { rule in
            (try? analyzedRequest(rule, extraHeaders: [:])) ?? JsResponse(body: "", headers: [:], code: 0, url: rule)
        }
    }

    /// 按 legado AnalyzeUrl 解析地址规则（相对地址 / 选项 / charset）并同步请求。
    /// 不在此处求值 JS（避免在同一 JSContext 内重入改写 result 等全局绑定）。
    private func analyzedRequest(_ rule: String, extraHeaders: [String: String]) throws -> JsResponse {
        let base = baseUrl.isEmpty ? (source?.bookSourceUrl ?? "") : baseUrl
        var headers = AnalyzeUrl.sourceHeaders(for: source, engine: nil)
        for (key, value) in extraHeaders { headers[key] = value }
        let analyzed = try AnalyzeUrl.analyze(rule, key: nil, page: nil, baseUrl: base, headers: headers, engine: nil)
        let (text, headerMap, code) = try performSyncRequest(
            urlString: analyzed.url.absoluteString, method: analyzed.method,
            body: analyzed.method == "POST" ? (analyzed.body ?? Data()) : nil,
            headers: analyzed.headers, charset: analyzed.charset
        )
        return JsResponse(body: text, headers: headerMap, code: code, url: analyzed.url.absoluteString)
    }

    func connect(_ url: String, _ headers: JSValue?) -> JsResponse {
        let parsed = parseOptions(headers)
        // legado java.connect 同样走 AnalyzeUrl：带 `,{选项}` 时按选项发请求
        if url.range(of: #",\s*\{"#, options: .regularExpression) != nil {
            do {
                return try analyzedRequest(url, extraHeaders: parsed.headers)
            } catch {
                raise(error.localizedDescription)
                return JsResponse(body: "", headers: [:], code: 0, url: url)
            }
        }
        do {
            let (text, headerMap, code) = try performSyncRequest(
                urlString: url, method: parsed.method ?? "GET", body: nil, headers: parsed.headers
            )
            return JsResponse(body: text, headers: headerMap, code: code)
        } catch {
            raise(error.localizedDescription)
            return JsResponse(body: "", headers: [:], code: 0)
        }
    }

    func post(_ url: String, _ body: JSValue?, _ headers: JSValue?) -> JsResponse {
        let parsed = parseOptions(headers)
        var requestHeaders = parsed.headers
        let bodyData = encodeBody(body, fallback: parsed.body, headers: &requestHeaders)
        do {
            let (text, headerMap, code) = try performSyncRequest(
                urlString: url, method: "POST", body: bodyData, headers: requestHeaders
            )
            return JsResponse(body: text, headers: headerMap, code: code)
        } catch {
            raise(error.localizedDescription)
            return JsResponse(body: "", headers: [:], code: 0)
        }
    }

    // MARK: - 规则

    func getString(_ rule: String, _ isUrl: JSValue?) -> String {
        guard let engine else {
            raise(JsBridgeError.noEngine.localizedDescription)
            return ""
        }
        return (try? engine.getString(rule, content: engine.currentContent())) ?? ""
    }

    func getStringList(_ rule: String, _ isUrl: JSValue?) -> [String] {
        guard let engine else {
            raise(JsBridgeError.noEngine.localizedDescription)
            return []
        }
        return (try? engine.getStringList(rule, content: engine.currentContent())) ?? []
    }

    func getElement(_ rule: String) -> [String] {
        guard let engine else { return [] }
        guard let elements = try? HtmlRuleEngine.shared.elements(rule, rootHTML: engine.currentContent()) else {
            lastGetElementResult = []
            return []
        }
        lastGetElementResult = elements
        return elements.map { (try? $0.outerHtml()) ?? "" }
    }

    func getElements(_ rule: String) -> [String] {
        getElement(rule)
    }

    /// 替换当前解析内容与 baseUrl（对应 legado java.setContent）
    func setContent(_ content: JSValue?, _ baseUrl: JSValue?) {
        if let text = content?.toString() {
            engine?.jsContent = text
        }
        if let base = baseUrl?.toString(), !base.isEmpty {
            self.baseUrl = base
        }
    }

    // MARK: - UI

    func toast(_ message: String) {
        print("[js-toast] \(message)")
        toastHandler?(message)
    }

    func refreshExplore() {
        exploreRefreshRequested = true
    }

    func longToast(_ message: String) {
        toast(message)
    }

    /// 对应 legado `java.startBrowser(url, title)`。
    ///
    /// 影视类书源的正文规则普遍是这个形态：
    /// `@js: java.startBrowser(baseUrl,title); '<p>【刷新正文】播放</p>'`
    /// —— 播放地址通过副作用传出，返回值只是一段提示 HTML。iOS 侧不弹外部浏览器，
    /// 而是记录「播放意图」交给内置播放器；key 用当前 baseUrl（章节页地址），
    /// 与 VideoReaderView 中 engine.setBaseUrl(u.absoluteString) 对齐。
    /// 旧版缺此方法 → JS 抛 `java.startBrowser is not a function`，整条正文链路中断。
    /// 地址是否为媒体直链（m3u8 / mp4 / flv …）：用于把 startBrowserAwait 的播放意图交给播放器
    static func looksLikeMediaURL(_ raw: String) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: "##$##").first ?? raw
        guard let u = URLSanitizer.sanitize(s) else { return false }
        let path = u.path.lowercased()
        return [".m3u8", ".mp4", ".flv", ".mpd", ".m4v", ".webm", ".mov", ".mkv"].contains { path.hasSuffix($0) }
            || path.contains(".m3u8")
    }

    func startBrowser(_ url: String, _ title: String) {
        let target = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        VideoIntentStore.shared.record(page: baseUrl, url: target)
        print("[js-startBrowser] \(target) (\(title))")
    }

    /// 对应 legado `java.webView(url, tag, js)`：加载页面并设置 Cookie，
    /// 常用于过冷却 / 验证。书源常见写法 `java.webView('', 真实页面, '"1"')`——
    /// 第一个参数为空、第二个才是要加载的页面，故优先用 tag 作为目标地址。
    func webView(_ url: String, _ tag: String, _ javaScript: String) -> String {
        let target = url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? tag : url
        return startBrowserAwait(target, tag)
    }

    /// 打开 WebView 等待用户完成操作（起点 Cookie 验证流），
    /// 完成后带回 Cookie 重新抓取目标页并返回 HTML。
    /// 同步等待上限 30s（超时即失败，避免阻塞搜索任务的协作线程过久）；
    /// 无 UI 附着时降级为直接抓取；批量搜索场景（suppressWebViewUI）同样降级，
    /// 避免 858 源并发时反复弹登录页打断用户（素书卷等源仅需副作用，无需登录）。
    func startBrowserAwait(_ url: String, _ title: String) -> String {
        // 影视源常把媒体直链交给 startBrowserAwait 播放（如茶杯狐类源刷新后
        // `java.startBrowserAwait(m3u8, title)`）：记成播放意图交给内置播放器，不弹网页
        if Self.looksLikeMediaURL(url) {
            startBrowser(url, title)
            return ""
        }
        guard let presenter = Self.webViewPresenter, !Self.suppressWebViewUI else {
            return (try? performSyncRequest(urlString: url, method: "GET", body: nil, headers: [:]).0) ?? ""
        }
        // 审计 #1：绝不能在主线程上等信号量——sheet 需要主线程才能弹出，
        // 在主线程 wait 必然冻结 30 秒再返回空串。主线程调用（理论上阅读链路已全部挪到后台，
        // 这里是兜底）只异步弹出验证页、不等待，直接返回空串，由书源 JS 自行降级 / 用户重试。
        if Thread.isMainThread {
            print("[rule-js] startBrowserAwait 在主线程被调用，不等待：\(url)")
            DispatchQueue.main.async { presenter(url, title) }
            return ""
        }
        let semaphore = DispatchSemaphore(value: 0)
        webViewLock.lock()
        webViewSemaphore = semaphore
        webViewHTML = ""
        webViewLock.unlock()

        Self.pendingWebViewBridge = self
        DispatchQueue.main.async {
            presenter(url, title)
        }

        guard semaphore.wait(timeout: .now() + 30) == .success else {
            webViewLock.lock()
            webViewSemaphore = nil
            webViewLock.unlock()
            if Self.pendingWebViewBridge === self { Self.pendingWebViewBridge = nil }
            return ""
        }
        let html = webViewHTML
        if !html.isEmpty { return html }
        // WebView 未返回 HTML 时，用新 Cookie 重抓目标页
        return (try? performSyncRequest(urlString: url, method: "GET", body: nil, headers: [:]).0) ?? ""
    }

    /// WebView 完成时调用（UI 层），唤醒等待中的 JS
    func finishWebView(html: String) {
        webViewLock.lock()
        webViewHTML = html
        let semaphore = webViewSemaphore
        webViewSemaphore = nil
        webViewLock.unlock()
        semaphore?.signal()
    }

    // MARK: - 编码

    func base64Encode(_ text: String) -> String {
        Data(text.utf8).base64EncodedString()
    }

    /// legado base64Decode(str, charset) / base64Decode(str, flags)：第二参为字符串时按该字符集解码；
    /// 宽松解码（补 `=`、URL-safe 字母表、忽略换行）——旧实现遇到无填充的 Base64 直接返回空
    func base64Decode(_ text: String, _ charset: JSValue?) -> String {
        guard let bytes = LegadoCrypto.base64Decode(text) else { return "" }
        let data = Data(bytes)
        if let charset, charset.isString, let name = charset.toString(), !name.isEmpty {
            return LegadoCrypto.string(bytes, charset: name)
        }
        if let value = String(data: data, encoding: .utf8) { return value }
        let gb = CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        )
        return String(data: data, encoding: String.Encoding(rawValue: gb)) ?? ""
    }

    func hexEncode(_ text: String) -> String {
        Data(text.utf8).map { String(format: "%02x", $0) }.joined()
    }

    func hexDecode(_ text: String) -> String {
        let characters = Array(text)
        var bytes: [UInt8] = []
        var index = 0
        while index + 1 < characters.count {
            guard let byte = UInt8(String(characters[index...index + 1]), radix: 16) else {
                return ""
            }
            bytes.append(byte)
            index += 2
        }
        return String(data: Data(bytes), encoding: .utf8) ?? ""
    }

    func hexDecodeToString(_ text: String) -> String {
        hexDecode(text)
    }

    func md5Encode(_ text: String) -> String {
        let data = Data(text.utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        data.withUnsafeBytes { raw in
            CC_MD5(raw.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// legado md5Encode16 = md5 十六进制串的 [8, 24) 段
    func md5Encode16(_ text: String) -> String {
        let full = md5Encode(text)
        guard full.count >= 24 else { return full }
        return String(full[full.index(full.startIndex, offsetBy: 8)..<full.index(full.startIndex, offsetBy: 24)])
    }

    /// legado encodeURI(str, enc = "UTF-8") 实为 Java `URLEncoder.encode`：
    /// 除 `A-Za-z0-9.-*_` 外全部编码、空格 → `+`；enc 为 gbk 时按 GBK 字节编码（GBK 站点搜索必需）。
    /// 旧实现用 urlQueryAllowed，保留 `& = / ? +` 等字符，拼进查询串后参数被截断。
    func encodeURI(_ text: String, _ enc: JSValue?) -> String {
        let charset = JsBytes.optionalString(enc)
        return AnalyzeUrl.urlEncode(text, encoding: LegadoCrypto.encoding(charset))
    }

    /// Java URLDecoder.decode：`+` → 空格，%XX 按字符集解码
    func decodeURI(_ text: String, _ enc: JSValue?) -> String {
        let charset = JsBytes.optionalString(enc)
        let replaced = text.replacingOccurrences(of: "+", with: " ")
        var bytes: [UInt8] = []
        let chars = Array(replaced.utf8)
        var index = 0
        while index < chars.count {
            if chars[index] == UInt8(ascii: "%"), index + 2 < chars.count,
               let byte = UInt8(String(decoding: chars[(index + 1)...(index + 2)], as: UTF8.self), radix: 16) {
                bytes.append(byte)
                index += 3
            } else {
                bytes.append(chars[index])
                index += 1
            }
        }
        return LegadoCrypto.string(bytes, charset: charset)
    }

    /// 时间戳格式化（秒 / 毫秒自动识别）
    func timeFormat(_ timestamp: JSValue?) -> String {
        guard let value = timestamp?.toDouble(), value > 0 else { return "" }
        let interval = value > 1e11 ? value / 1000 : value
        let date = Date(timeIntervalSince1970: interval)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.string(from: date)
    }

    // MARK: - 其他

    func androidId() -> String {
        let key = "legado.androidId"
        if let existing = UserDefaults.standard.string(forKey: key) { return existing }
        let generated = UUID().uuidString
        UserDefaults.standard.set(generated, forKey: key)
        return generated
    }

    /// legado getCookie(tag, key?)：带 key 时只取该 Cookie 的值
    func getCookie(_ url: String, _ key: JSValue?) -> String {
        let all = CookieStore.shared.getCookie(url)
        guard let name = JsBytes.optionalString(key), !name.isEmpty else { return all }
        return JsJavaBridge.cookieValue(all, name: name)
    }

    static func cookieValue(_ cookie: String, name: String) -> String {
        for part in cookie.components(separatedBy: ";") {
            let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if pair.count == 2, pair[0] == name { return pair[1] }
        }
        return ""
    }

    func setCookie(_ url: String, _ cookie: String) {
        CookieStore.shared.setCookie(url, cookie)
    }

    func removeCookie(_ url: String) {
        CookieStore.shared.removeCookie(url)
    }

    /// 短信验证码（需用户输入，iOS 版暂不支持，返回空并提示）
    func getVerificationCode(_ hint: String) -> String {
        toast(hint.isEmpty ? "当前书源需要验证码，iOS 版暂不支持自动获取" : hint)
        return ""
    }

    func log(_ message: String) {
        print("[rule-js] \(message)")
    }

    func getSource() -> JsSource? {
        sourceProxy
    }
}

// MARK: - java.* 扩展（2026-12，对齐 legado JsExtensions / JsEncodeUtils 常用子集）

/// 书源 JS 高频使用、此前缺失的 java.* 方法（参考小浣熊阅读 JavaScriptRuleEvaluator 的兼容层）：
/// - 加解密：createSymmetricCrypto / aes* / des* / tripleDES*（hutool SymmetricCrypto 语义）
/// - 摘要：digestHex / digestBase64Str / HMacHex / HMacBase64
/// - 字节：strToBytes / bytesToStr / base64DecodeToByteArray / hexDecodeToByteArray / hexEncodeToString
/// - 其他：t2s / s2t / randomUUID / timeFormatUTC / toURL / htmlFormat / getWebViewUA / deviceID / utf8ToGbk
@objc protocol JsJavaBridgeExtraExports: JSExport {
    func createSymmetricCrypto(_ transformation: String, _ key: JSValue?, _ iv: JSValue?) -> JsSymmetricCrypto
    func aesDecodeToString(_ data: String, _ key: String, _ transformation: String, _ iv: JSValue?) -> String
    func aesBase64DecodeToString(_ data: String, _ key: String, _ transformation: String, _ iv: JSValue?) -> String
    func aesDecodeToByteArray(_ data: String, _ key: String, _ transformation: String, _ iv: JSValue?) -> [NSNumber]
    func aesBase64DecodeToByteArray(_ data: String, _ key: String, _ transformation: String, _ iv: JSValue?) -> [NSNumber]
    func aesEncodeToString(_ data: String, _ key: String, _ transformation: String, _ iv: JSValue?) -> String
    func aesEncodeToBase64String(_ data: String, _ key: String, _ transformation: String, _ iv: JSValue?) -> String
    func desDecodeToString(_ data: String, _ key: String, _ transformation: String, _ iv: JSValue?) -> String
    func desBase64DecodeToString(_ data: String, _ key: String, _ transformation: String, _ iv: JSValue?) -> String
    func desEncodeToString(_ data: String, _ key: String, _ transformation: String, _ iv: JSValue?) -> String
    func desEncodeToBase64String(_ data: String, _ key: String, _ transformation: String, _ iv: JSValue?) -> String
    func tripleDESDecodeStr(_ data: String, _ key: String, _ mode: String, _ padding: String, _ iv: JSValue?) -> String
    func tripleDESDecodeArgsBase64Str(_ data: String, _ key: String, _ mode: String, _ padding: String, _ iv: JSValue?) -> String
    func tripleDESEncodeBase64Str(_ data: String, _ key: String, _ mode: String, _ padding: String, _ iv: JSValue?) -> String
    func tripleDESEncodeArgsBase64Str(_ data: String, _ key: String, _ mode: String, _ padding: String, _ iv: JSValue?) -> String
    func digestHex(_ data: String, _ algorithm: String) -> String
    func digestBase64Str(_ data: String, _ algorithm: String) -> String
    func HMacHex(_ data: String, _ algorithm: String, _ key: String) -> String
    func HMacBase64(_ data: String, _ algorithm: String, _ key: String) -> String
    func strToBytes(_ text: String, _ charset: JSValue?) -> [NSNumber]
    func bytesToStr(_ bytes: JSValue?, _ charset: JSValue?) -> String
    func base64DecodeToByteArray(_ text: String) -> [NSNumber]
    func hexDecodeToByteArray(_ text: String) -> [NSNumber]
    func hexEncodeToString(_ text: String) -> String
    func t2s(_ text: String) -> String
    func s2t(_ text: String) -> String
    func randomUUID() -> String
    func timeFormatUTC(_ time: JSValue?, _ format: String, _ sh: JSValue?) -> String
    func toURL(_ url: String, _ base: JSValue?) -> JsURL
    func htmlFormat(_ text: String) -> String
    func getWebViewUA() -> String
    func deviceID() -> String
    func utf8ToGbk(_ text: String) -> String
}

extension JsJavaBridge {

    // MARK: 对称加解密

    /// 解密文本密文（Hex / Base64 自动识别，hutool decryptStr 语义）
    private func decryptBytes(_ data: String, key: [UInt8], transformation: String, iv: JSValue?) -> [UInt8]? {
        guard let input = LegadoCrypto.decodeHexOrBase64(data) else { return nil }
        return LegadoCrypto.crypt(encrypt: false, data: input, key: key, iv: JsBytes.from(iv), transformation: transformation)
    }

    private func encryptBytes(_ data: String, key: [UInt8], transformation: String, iv: JSValue?) -> [UInt8]? {
        LegadoCrypto.crypt(encrypt: true, data: Array(data.utf8), key: key, iv: JsBytes.from(iv), transformation: transformation)
    }

    /// key / iv 可为字符串（UTF-8 字节）或字节数组（legado 两种重载）
    func createSymmetricCrypto(_ transformation: String, _ key: JSValue?, _ iv: JSValue?) -> JsSymmetricCrypto {
        JsSymmetricCrypto(transformation: transformation, key: JsBytes.from(key) ?? [], iv: JsBytes.from(iv))
    }

    func aesDecodeToString(_ data: String, _ key: String, _ transformation: String, _ iv: JSValue?) -> String {
        decryptBytes(data, key: Array(key.utf8), transformation: transformation, iv: iv).map { LegadoCrypto.string($0) } ?? ""
    }

    func aesBase64DecodeToString(_ data: String, _ key: String, _ transformation: String, _ iv: JSValue?) -> String {
        aesDecodeToString(data, key, transformation, iv)
    }

    func aesDecodeToByteArray(_ data: String, _ key: String, _ transformation: String, _ iv: JSValue?) -> [NSNumber] {
        JsBytes.toJS(decryptBytes(data, key: Array(key.utf8), transformation: transformation, iv: iv) ?? [])
    }

    func aesBase64DecodeToByteArray(_ data: String, _ key: String, _ transformation: String, _ iv: JSValue?) -> [NSNumber] {
        aesDecodeToByteArray(data, key, transformation, iv)
    }

    /// legado：`encrypt(data).let { String(it) }`
    func aesEncodeToString(_ data: String, _ key: String, _ transformation: String, _ iv: JSValue?) -> String {
        encryptBytes(data, key: Array(key.utf8), transformation: transformation, iv: iv).map { LegadoCrypto.string($0) } ?? ""
    }

    func aesEncodeToBase64String(_ data: String, _ key: String, _ transformation: String, _ iv: JSValue?) -> String {
        encryptBytes(data, key: Array(key.utf8), transformation: transformation, iv: iv).map { Data($0).base64EncodedString() } ?? ""
    }

    func desDecodeToString(_ data: String, _ key: String, _ transformation: String, _ iv: JSValue?) -> String {
        aesDecodeToString(data, key, transformation, iv)
    }

    func desBase64DecodeToString(_ data: String, _ key: String, _ transformation: String, _ iv: JSValue?) -> String {
        aesDecodeToString(data, key, transformation, iv)
    }

    func desEncodeToString(_ data: String, _ key: String, _ transformation: String, _ iv: JSValue?) -> String {
        aesEncodeToString(data, key, transformation, iv)
    }

    func desEncodeToBase64String(_ data: String, _ key: String, _ transformation: String, _ iv: JSValue?) -> String {
        aesEncodeToBase64String(data, key, transformation, iv)
    }

    func tripleDESDecodeStr(_ data: String, _ key: String, _ mode: String, _ padding: String, _ iv: JSValue?) -> String {
        decryptBytes(data, key: Array(key.utf8), transformation: "DESede/\(mode)/\(padding)", iv: iv)
            .map { LegadoCrypto.string($0) } ?? ""
    }

    /// key 为 Base64 编码（legado `Base64.decode(key)`）
    func tripleDESDecodeArgsBase64Str(_ data: String, _ key: String, _ mode: String, _ padding: String, _ iv: JSValue?) -> String {
        decryptBytes(data, key: LegadoCrypto.base64Decode(key) ?? [], transformation: "DESede/\(mode)/\(padding)", iv: iv)
            .map { LegadoCrypto.string($0) } ?? ""
    }

    func tripleDESEncodeBase64Str(_ data: String, _ key: String, _ mode: String, _ padding: String, _ iv: JSValue?) -> String {
        encryptBytes(data, key: Array(key.utf8), transformation: "DESede/\(mode)/\(padding)", iv: iv)
            .map { Data($0).base64EncodedString() } ?? ""
    }

    func tripleDESEncodeArgsBase64Str(_ data: String, _ key: String, _ mode: String, _ padding: String, _ iv: JSValue?) -> String {
        encryptBytes(data, key: LegadoCrypto.base64Decode(key) ?? [], transformation: "DESede/\(mode)/\(padding)", iv: iv)
            .map { Data($0).base64EncodedString() } ?? ""
    }

    // MARK: 摘要

    func digestHex(_ data: String, _ algorithm: String) -> String {
        LegadoCrypto.hex(LegadoCrypto.digest(Array(data.utf8), algorithm: algorithm))
    }

    func digestBase64Str(_ data: String, _ algorithm: String) -> String {
        Data(LegadoCrypto.digest(Array(data.utf8), algorithm: algorithm)).base64EncodedString()
    }

    func HMacHex(_ data: String, _ algorithm: String, _ key: String) -> String {
        LegadoCrypto.hex(LegadoCrypto.hmac(Array(data.utf8), algorithm: algorithm, key: Array(key.utf8)))
    }

    func HMacBase64(_ data: String, _ algorithm: String, _ key: String) -> String {
        Data(LegadoCrypto.hmac(Array(data.utf8), algorithm: algorithm, key: Array(key.utf8))).base64EncodedString()
    }

    // MARK: 字节

    func strToBytes(_ text: String, _ charset: JSValue?) -> [NSNumber] {
        JsBytes.toJS(LegadoCrypto.bytes(text, charset: JsBytes.optionalString(charset)))
    }

    func bytesToStr(_ bytes: JSValue?, _ charset: JSValue?) -> String {
        LegadoCrypto.string(JsBytes.from(bytes) ?? [], charset: JsBytes.optionalString(charset))
    }

    func base64DecodeToByteArray(_ text: String) -> [NSNumber] {
        JsBytes.toJS(LegadoCrypto.base64Decode(text) ?? [])
    }

    func hexDecodeToByteArray(_ text: String) -> [NSNumber] {
        JsBytes.toJS(LegadoCrypto.hexDecode(text) ?? [])
    }

    func hexEncodeToString(_ text: String) -> String {
        LegadoCrypto.hex(Array(text.utf8))
    }

    // MARK: 繁简 / 杂项

    /// 繁体 → 简体（ICU Hant-Hans 转写）
    func t2s(_ text: String) -> String {
        text.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? text
    }

    /// 简体 → 繁体
    func s2t(_ text: String) -> String {
        text.applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? text
    }

    func randomUUID() -> String {
        UUID().uuidString.lowercased()
    }

    /// legado timeFormatUTC(time, format, sh)：按 UTC+sh 时区、Java SimpleDateFormat 格式输出
    func timeFormatUTC(_ time: JSValue?, _ format: String, _ sh: JSValue?) -> String {
        guard let value = time?.toDouble(), value.isFinite else { return "" }
        let interval = value > 1e11 ? value / 1000 : value
        let hours = sh.flatMap { ($0.isUndefined || $0.isNull) ? nil : $0.toDouble() } ?? 0
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: Int(hours * 3600)) ?? TimeZone(identifier: "UTC")
        formatter.dateFormat = format.isEmpty ? "yyyy-MM-dd HH:mm:ss" : format
        return formatter.string(from: Date(timeIntervalSince1970: interval))
    }

    /// legado java.toURL(url, baseUrl?)：返回 host / origin / pathname / searchParams 等字段
    func toURL(_ url: String, _ base: JSValue?) -> JsURL {
        JsURL(url, base: JsBytes.optionalString(base) ?? (baseUrl.isEmpty ? source?.bookSourceUrl : baseUrl))
    }

    /// legado htmlFormat：块标签换行、去标签、解码常见实体、逐行去空白
    func htmlFormat(_ text: String) -> String {
        var s = HtmlRuleEngine.stripScriptAndStyle(text)
        s = s.replacingOccurrences(of: #"(?i)<br\s*/?>|</(p|div|h[1-6]|li|tr|dd|dt)>"#, with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        let entities = ["&nbsp;": " ", "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&apos;": "'"]
        for (key, value) in entities { s = s.replacingOccurrences(of: key, with: value) }
        return s.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\u{3000}"))) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    func getWebViewUA() -> String { NetworkService.iPhoneUA }

    func deviceID() -> String { androidId() }

    /// Swift 字符串无字节层「编码」概念，原样返回（legado 用于修正 GBK 站点乱码的场景已由解码层处理）
    func utf8ToGbk(_ text: String) -> String { text }
}
