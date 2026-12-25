import Foundation
#if canImport(JavaScriptCore)
import JavaScriptCore
#endif

// MARK: - JS 代理对象（cookie.*）

/// 注入 JS 的 `cookie` 对象（对应 legado CookieStore 的常用方法）
@objc protocol JsCookieExports: JSExport {
    func getCookie(_ url: String) -> String
    func setCookie(_ url: String, _ cookie: String)
    /// legado cookie.replaceCookie(url, cookie)：把 k=v 合并进已有 Cookie
    func replaceCookie(_ url: String, _ cookie: String)
    func removeCookie(_ url: String)
    func cookie(_ url: String) -> String
    /// legado cookie.getKey(url, key)：取某个 Cookie 的值
    func getKey(_ url: String, _ key: String) -> String
    /// legado cookie.cookieToMap("a=1; b=2") → {a:"1", b:"2"}
    func cookieToMap(_ cookie: String) -> [String: String]
    /// legado cookie.mapToCookie({a:"1"}) → "a=1"
    func mapToCookie(_ map: [String: Any]?) -> String
}

@objc final class JsCookie: NSObject, JsCookieExports {
    private let store = CookieStore.shared

    func getCookie(_ url: String) -> String { store.getCookie(url) }
    func setCookie(_ url: String, _ cookie: String) { store.setCookie(url, cookie) }
    func replaceCookie(_ url: String, _ cookie: String) { store.setCookie(url, cookie) }
    func removeCookie(_ url: String) { store.removeCookie(url) }
    func cookie(_ url: String) -> String { store.getCookie(url) }
    func getKey(_ url: String, _ key: String) -> String {
        JsJavaBridge.cookieValue(store.getCookie(url), name: key)
    }
    func cookieToMap(_ cookie: String) -> [String: String] { CookieStore.cookieToMap(cookie) }
    func mapToCookie(_ map: [String: Any]?) -> String {
        guard let map else { return "" }
        return map.keys.sorted().compactMap { key in
            guard let value = map[key] else { return nil }
            return "\(key)=\(value)"
        }.joined(separator: "; ")
    }
}

// MARK: - Cookie 存储

/// 书源 Cookie 存储：系统 HTTPCookieStorage.shared + 自有持久化（参考小浣熊 0.1.27「书源 Cookie 持久化」）。
///
/// - URLSession 默认自动读写 shared storage（请求自动携带、响应自动落盘），但 iOS 只把**带过期时间**的
///   Cookie 写盘；无 Expires 的会话 Cookie（登录态 / JS `cookie.setCookie` 写入的全是这种）在 App
///   退出后全部丢失 → 每次重开都要重新登录 / 过验证。这里把书源相关 Cookie 另存一份 JSON
///  （Application Support/legado-cookies.json），启动时回灌 shared storage，与 legado 的 cookie 表一致；
/// - JS `cookie.* / java.getCookie / java.setCookie`（起点等验证流依赖）；
/// - startBrowserAwait / 内置浏览器的 WKWebView Cookie 回写（WKHTTPCookieStore 与 shared 隔离）；
/// - 书源 `enabledCookieJar == false` 时请求带 `jarOffHeader` 标记：NetworkService 不保存其响应 Cookie。
///
/// legado 按「主域」（getSubDomain）存取 Cookie：`www.a.com` 写入的 Cookie 对 `m.a.com` 同样生效，
/// 这里 setCookie 以 `.主域` 为 domain 写入。
///
/// 注意：JS 代理 `JsCookie` **每引擎实例新建**（不在此类共享）——
/// JSCore 对同一 ObjC 对象在多个 JSContext 的并发导出非线程安全。
final class CookieStore {
    static let shared = CookieStore()

    /// 请求头内部标记：书源关闭了 enabledCookieJar（NetworkService 读取后移除，不发给服务器）
    static let jarOffHeader = "X-Legado-CookieJar-Off"

    private let storage = HTTPCookieStorage.shared

    // MARK: 持久化

    private struct PersistedCookie: Codable, Equatable {
        var name: String
        var value: String
        var domain: String
        var path: String
        var secure: Bool
        var expires: TimeInterval?

        init(_ cookie: HTTPCookie) {
            name = cookie.name
            value = cookie.value
            domain = cookie.domain
            path = cookie.path
            secure = cookie.isSecure
            expires = cookie.expiresDate?.timeIntervalSince1970
        }

        var key: String { "\(domain.lowercased())|\(path)|\(name)" }

        var isExpired: Bool {
            guard let expires else { return false }
            return expires <= Date().timeIntervalSince1970
        }

        func makeCookie() -> HTTPCookie? {
            guard !isExpired else { return nil }
            var properties: [HTTPCookiePropertyKey: Any] = [
                .name: name,
                .value: value,
                .domain: domain,
                .path: path.isEmpty ? "/" : path,
            ]
            if secure { properties[.secure] = "TRUE" }
            if let expires { properties[.expires] = Date(timeIntervalSince1970: expires) }
            return HTTPCookie(properties: properties)
        }
    }

    private let lock = NSLock()
    private var persisted: [String: PersistedCookie] = [:]
    private var saveScheduled = false
    private let ioQueue = DispatchQueue(label: "legado.cookie-store", qos: .utility)
    private let fileURL: URL? = {
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("legado-cookies.json")
    }()

    private init() {
        loadPersisted()
    }

    /// 启动时读取自存 Cookie 并回灌 shared storage（不覆盖系统已有的同名 Cookie）
    private func loadPersisted() {
        guard let fileURL, let data = try? Data(contentsOf: fileURL),
              let list = try? JSONDecoder().decode([PersistedCookie].self, from: data) else { return }
        let existing = Set((storage.cookies ?? []).map { PersistedCookie($0).key })
        lock.lock()
        for item in list where !item.isExpired {
            persisted[item.key] = item
        }
        lock.unlock()
        for item in list where !item.isExpired && !existing.contains(item.key) {
            if let cookie = item.makeCookie() { storage.setCookie(cookie) }
        }
    }

    /// 记录（或删除已过期的）Cookie 到自存表
    private func record(_ cookies: [HTTPCookie]) {
        guard !cookies.isEmpty else { return }
        var changed = false
        lock.lock()
        for cookie in cookies {
            let item = PersistedCookie(cookie)
            if item.isExpired {
                if persisted.removeValue(forKey: item.key) != nil { changed = true }
            } else if persisted[item.key] != item {
                persisted[item.key] = item
                changed = true
            }
        }
        lock.unlock()
        if changed { scheduleSave() }
    }

    private func forget(where predicate: (PersistedCookie) -> Bool) {
        lock.lock()
        let keys = persisted.filter { predicate($0.value) }.map { $0.key }
        for key in keys { persisted.removeValue(forKey: key) }
        lock.unlock()
        if !keys.isEmpty { scheduleSave() }
    }

    /// 合并 1 秒内的多次写入
    private func scheduleSave() {
        lock.lock()
        if saveScheduled {
            lock.unlock()
            return
        }
        saveScheduled = true
        lock.unlock()
        ioQueue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.flush() }
    }

    private func flush() {
        lock.lock()
        saveScheduled = false
        let snapshot = persisted.values.filter { !$0.isExpired }
        lock.unlock()
        guard let fileURL else { return }
        if snapshot.isEmpty {
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        if let data = try? JSONEncoder().encode(Array(snapshot)) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    // MARK: 地址 / 域

    /// JS 传入的地址常不带协议（`www.a.com`）或是书源 tag：补 https:// 后解析
    static func normalizedURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let text = trimmed.contains("://") ? trimmed : "https://" + trimmed
        if let url = URL(string: text), url.host != nil { return url }
        return URLSanitizer.sanitize(text)
    }

    private static let secondLevelSuffixes: Set<String> = [
        "com.cn", "net.cn", "org.cn", "gov.cn", "edu.cn", "ac.cn",
        "com.hk", "com.tw", "org.tw", "net.tw", "com.mo",
        "co.uk", "org.uk", "co.jp", "ne.jp", "or.jp", "co.kr", "com.au", "com.sg", "com.my",
    ]

    /// legado getSubDomain：取主域（`m.book.a.com.cn` → `a.com.cn`）；IP / 单段主机原样返回
    static func registrableDomain(_ host: String) -> String {
        let lower = host.lowercased()
        if lower.contains(":") { return lower }  // IPv6
        let labels = lower.split(separator: ".").map(String.init)
        guard labels.count > 2 else { return lower }
        if labels.allSatisfy({ Int($0) != nil }) { return lower }  // IPv4
        let lastTwo = labels.suffix(2).joined(separator: ".")
        if secondLevelSuffixes.contains(lastTwo) {
            return labels.suffix(3).joined(separator: ".")
        }
        return lastTwo
    }

    /// cookie.domain（可能带前导点）是否属于 host 所在主域
    private static func cookieDomain(_ cookieDomain: String, belongsTo host: String) -> Bool {
        var d = cookieDomain.lowercased()
        if d.hasPrefix(".") { d.removeFirst() }
        let h = host.lowercased()
        let root = registrableDomain(h)
        return d == h || h.hasSuffix("." + d) || d == root || d.hasSuffix("." + root)
    }

    // MARK: 读写

    /// 取某 URL 下的 Cookie，返回 "k=v; k2=v2"
    func getCookie(_ url: String) -> String {
        guard let u = Self.normalizedURL(url) else { return "" }
        let cookies = storage.cookies(for: u) ?? []
        return cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    /// 设置 Cookie（支持 "k=v; k2=v2" 批量；同名覆盖）。写入主域并持久化。
    func setCookie(_ url: String, _ cookie: String) {
        guard let u = Self.normalizedURL(url), let host = u.host?.lowercased() else { return }
        let root = Self.registrableDomain(host)
        let isIP = host.contains(":") || host.split(separator: ".").allSatisfy { Int($0) != nil }
        let domain = (isIP || !host.contains(".")) ? host : "." + root
        var written: [HTTPCookie] = []
        for (name, value) in Self.cookiePairs(cookie) {
            // 清掉同名的旧 Cookie（旧版按精确 host 写入），避免请求里出现两个同名值
            for old in storage.cookies ?? [] where old.name == name && Self.cookieDomain(old.domain, belongsTo: host) {
                storage.deleteCookie(old)
                forget { $0.name == name && $0.domain.lowercased() == old.domain.lowercased() && $0.path == old.path }
            }
            var properties: [HTTPCookiePropertyKey: Any] = [
                .name: name,
                .value: value,
                .domain: domain,
                .path: "/",
            ]
            if u.scheme?.lowercased() == "https" {
                properties[.secure] = "TRUE"
            }
            if let httpCookie = HTTPCookie(properties: properties) {
                storage.setCookie(httpCookie)
                written.append(httpCookie)
            }
        }
        record(written)
    }

    /// 删除某 URL 主域下的所有 Cookie（含持久化副本）
    func removeCookie(_ url: String) {
        guard let u = Self.normalizedURL(url), let host = u.host else { return }
        for cookie in storage.cookies ?? [] where Self.cookieDomain(cookie.domain, belongsTo: host) {
            storage.deleteCookie(cookie)
        }
        forget { Self.cookieDomain($0.domain, belongsTo: host) }
    }

    /// 从 WKWebView 加载产生的 cookie 列表回写到 shared storage 并持久化
    ///（startBrowserAwait / 内置浏览器完成后调用，使后续请求带上 WebView 获得的 Cookie）
    func adopt(_ webViewCookies: [HTTPCookie]) {
        for cookie in webViewCookies {
            storage.setCookie(cookie)
        }
        record(webViewCookies)
    }

    /// 网络响应后调用（书源 enabledCookieJar 开启时）：解析 Set-Cookie 写入 shared storage，
    /// 并把该地址现有的 Cookie（含重定向途中 URLSession 自动保存的）持久化
    func captureResponse(_ response: HTTPURLResponse, requestURL: URL) {
        let finalURL = response.url ?? requestURL
        var headerFields: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            if let key = key as? String { headerFields[key] = String(describing: value) }
        }
        let parsed = HTTPCookie.cookies(withResponseHeaderFields: headerFields, for: finalURL)
        for cookie in parsed { storage.setCookie(cookie) }
        var snapshot = parsed
        snapshot.append(contentsOf: storage.cookies(for: finalURL) ?? [])
        if finalURL != requestURL {
            snapshot.append(contentsOf: storage.cookies(for: requestURL) ?? [])
        }
        record(snapshot)
    }

    // MARK: 工具

    /// "a=1; b=2" → [(a,1), (b,2)]（值里可含 `=`）
    static func cookiePairs(_ cookie: String) -> [(String, String)] {
        var result: [(String, String)] = []
        for pair in cookie.components(separatedBy: ";") {
            let trimmed = pair.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.components(separatedBy: "=")
            guard parts.count >= 2 else { continue }
            let name = parts[0].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            let value = parts[1...].joined(separator: "=").trimmingCharacters(in: .whitespaces)
            result.append((name, value))
        }
        return result
    }

    static func cookieToMap(_ cookie: String) -> [String: String] {
        var map: [String: String] = [:]
        for (name, value) in cookiePairs(cookie) { map[name] = value }
        return map
    }

    /// 合并存储的 Cookie 与请求里显式写的 Cookie 头（同名以显式为准）。
    /// 旧实现直接用存储值覆盖 Cookie 头，书源 header 里手写的 Cookie 会被吞掉。
    static func mergeCookieHeaders(stored: String, explicit: String) -> String {
        let explicitPairs = cookiePairs(explicit)
        if explicitPairs.isEmpty { return stored }
        let explicitNames = Set(explicitPairs.map { $0.0 })
        var output = cookiePairs(stored).filter { !explicitNames.contains($0.0) }
        output.append(contentsOf: explicitPairs)
        return output.map { "\($0.0)=\($0.1)" }.joined(separator: "; ")
    }
}

// MARK: - 书源级变量存储

/// `source.getVariable() / setVariable()` 的持久化（UserDefaults，按书源 URL 隔离）。
/// 对应 legado BaseSource.variable（明文存储于书源表）。
enum SourceVariableStore {
    private static let prefix = "legado.sourceVariable."

    static func get(_ key: String) -> String? {
        UserDefaults.standard.string(forKey: prefix + key)
    }

    static func set(_ value: String, for key: String) {
        UserDefaults.standard.set(value, forKey: prefix + key)
    }
}
