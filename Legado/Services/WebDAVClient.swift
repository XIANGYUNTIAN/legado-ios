import Foundation
import Security

// MARK: - Keychain

/// 极简 Keychain 封装（kSecClassGenericPassword）。
/// WebDAV 账号与密码只存这里，不进 UserDefaults / 备份文件 / 日志。
enum KeychainStore {
    static func set(_ value: String?, service: String, account: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(base as CFDictionary)
        guard let value, !value.isEmpty, let data = value.data(using: .utf8) else { return }
        var add = base
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    static func get(service: String, account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - WebDAV 配置

/// 服务器地址 / 备份目录存 UserDefaults；账号、密码存 Keychain。
struct WebDAVConfig: Equatable {
    var serverURL: String
    var username: String
    var password: String
    /// 服务器上的备份目录（相对服务器地址）
    var directory: String

    static let defaultServer = "https://dav.jianguoyun.com/dav/"
    static let defaultDirectory = "legado-ios"

    private static let keychainService = "com.legado.ios.webdav"
    private static let urlKey = "webdav.serverURL"
    private static let dirKey = "webdav.directory"

    var isComplete: Bool {
        !serverURL.trimmingCharacters(in: .whitespaces).isEmpty && !username.isEmpty && !password.isEmpty
    }

    static func load() -> WebDAVConfig {
        let d = UserDefaults.standard
        return WebDAVConfig(
            serverURL: d.string(forKey: urlKey) ?? defaultServer,
            username: KeychainStore.get(service: keychainService, account: "username") ?? "",
            password: KeychainStore.get(service: keychainService, account: "password") ?? "",
            directory: d.string(forKey: dirKey) ?? defaultDirectory
        )
    }

    func save() {
        let d = UserDefaults.standard
        d.set(serverURL.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.urlKey)
        d.set(directory.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.dirKey)
        KeychainStore.set(username, service: Self.keychainService, account: "username")
        KeychainStore.set(password, service: Self.keychainService, account: "password")
    }

    static func clearCredentials() {
        KeychainStore.set(nil, service: keychainService, account: "username")
        KeychainStore.set(nil, service: keychainService, account: "password")
    }
}

// MARK: - WebDAV 客户端

struct WebDAVItem: Identifiable, Equatable {
    var name: String
    var href: String
    var size: Int64?
    var modified: Date?
    var isDirectory: Bool
    var id: String { href }
}

enum WebDAVError: LocalizedError {
    case invalidServerURL
    case notConfigured
    case unauthorized
    case http(Int)
    case network(String)
    case badResponse

    var errorDescription: String? {
        switch self {
        case .invalidServerURL: return "WebDAV 服务器地址无效（需 http(s)://…）"
        case .notConfigured: return "请先填写 WebDAV 地址、账号和密码"
        case .unauthorized: return "账号或密码错误（坚果云需填「第三方应用密码」，不是登录密码）"
        case .http(let code):
            switch code {
            case 403: return "服务器拒绝访问（HTTP 403），检查目录权限"
            case 404: return "路径不存在（HTTP 404）"
            case 405: return "服务器不支持该操作（HTTP 405）"
            case 507: return "服务器空间不足（HTTP 507）"
            default: return "服务器返回 HTTP \(code)"
            }
        case .network(let m): return "网络错误：\(m)"
        case .badResponse: return "服务器返回内容无法解析"
        }
    }
}

/// 只实现备份需要的几个动词：PROPFIND / MKCOL / PUT / GET / DELETE。
/// 用独立的 ephemeral URLSession：不写 Cookie / 缓存，Authorization 头不经统一网络层（那里有请求日志）。
/// 任何错误信息都不包含账号、密码或 Authorization。
final class WebDAVClient {
    private let base: URL
    private let authHeader: String
    private let session: URLSession

    init(config: WebDAVConfig) throws {
        guard config.isComplete else { throw WebDAVError.notConfigured }
        var raw = config.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !raw.hasSuffix("/") { raw += "/" }
        let dir = config.directory.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        if !dir.isEmpty {
            raw += (dir.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? dir) + "/"
        }
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host != nil else {
            throw WebDAVError.invalidServerURL
        }
        base = url
        let token = Data("\(config.username):\(config.password)".utf8).base64EncodedString()
        authHeader = "Basic \(token)"
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 300
        cfg.httpCookieStorage = nil
        cfg.urlCache = nil
        session = URLSession(configuration: cfg)
    }

    /// 备份目录地址（不含账号信息，可显示）
    var directoryURL: URL { base }

    private func request(_ url: URL, method: String, body: Data? = nil,
                         headers: [String: String] = [:]) async throws -> (Data, Int) {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(authHeader, forHTTPHeaderField: "Authorization")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = body
        do {
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 { throw WebDAVError.unauthorized }
            return (data, code)
        } catch let e as WebDAVError {
            throw e
        } catch let e as URLError {
            throw WebDAVError.network(e.localizedDescription)
        } catch {
            throw WebDAVError.network(error.localizedDescription)
        }
    }

    private func fileURL(_ name: String) -> URL {
        base.appendingPathComponent(name, isDirectory: false)
    }

    /// 确保备份目录存在（逐级 MKCOL；已存在返回 405 / 301 视为成功）
    func ensureDirectory() async throws {
        // 先 PROPFIND 看是否存在
        let (_, code) = try await request(base, method: "PROPFIND", headers: ["Depth": "0"])
        if (200..<300).contains(code) || code == 207 { return }
        let (_, mk) = try await request(base, method: "MKCOL")
        if (200..<300).contains(mk) || mk == 405 || mk == 301 { return }
        throw WebDAVError.http(mk)
    }

    /// 连接测试：能 PROPFIND 服务器根即可（并顺便建目录）
    func testConnection() async throws {
        try await ensureDirectory()
    }

    func upload(name: String, data: Data) async throws {
        let (_, code) = try await request(fileURL(name), method: "PUT", body: data,
                                          headers: ["Content-Type": "application/json; charset=utf-8"])
        guard (200..<300).contains(code) else { throw WebDAVError.http(code) }
    }

    func download(name: String) async throws -> Data {
        let (data, code) = try await request(fileURL(name), method: "GET")
        guard (200..<300).contains(code) else { throw WebDAVError.http(code) }
        return data
    }

    func delete(name: String) async throws {
        let (_, code) = try await request(fileURL(name), method: "DELETE")
        guard (200..<300).contains(code) || code == 404 else { throw WebDAVError.http(code) }
    }

    /// 列出备份目录下的文件（Depth: 1），不含目录本身
    func list() async throws -> [WebDAVItem] {
        let body = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <d:propfind xmlns:d="DAV:"><d:prop><d:displayname/><d:getcontentlength/><d:getlastmodified/><d:resourcetype/></d:prop></d:propfind>
        """.utf8)
        let (data, code) = try await request(base, method: "PROPFIND", body: body,
                                             headers: ["Depth": "1", "Content-Type": "application/xml; charset=utf-8"])
        if code == 404 { return [] }
        guard code == 207 || (200..<300).contains(code) else { throw WebDAVError.http(code) }
        let parser = PropfindParser(data: data)
        guard let responses = parser.parse() else { throw WebDAVError.badResponse }
        let basePath = base.path.hasSuffix("/") ? base.path : base.path + "/"
        return responses.compactMap { r -> WebDAVItem? in
            let decodedHref = r.href.removingPercentEncoding ?? r.href
            let path = URL(string: r.href)?.path ?? decodedHref
            if path == basePath || path + "/" == basePath || path == String(basePath.dropLast()) { return nil }
            let name = (decodedHref.hasSuffix("/") ? String(decodedHref.dropLast()) : decodedHref)
                .components(separatedBy: "/").last ?? decodedHref
            guard !name.isEmpty else { return nil }
            return WebDAVItem(name: name, href: r.href, size: r.size, modified: r.modified, isDirectory: r.isCollection)
        }
    }
}

/// PROPFIND 207 响应解析：忽略命名空间前缀，只认 href / getcontentlength / getlastmodified / collection
private final class PropfindParser: NSObject, XMLParserDelegate {
    struct Response {
        var href = ""
        var size: Int64?
        var modified: Date?
        var isCollection = false
    }

    private let data: Data
    private var responses: [Response] = []
    private var current: Response?
    private var text = ""
    private var failed = false

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f
    }()

    init(data: Data) { self.data = data }

    func parse() -> [Response]? {
        let p = XMLParser(data: data)
        p.delegate = self
        p.shouldProcessNamespaces = true
        guard p.parse(), !failed else { return nil }
        return responses
    }

    private func local(_ name: String) -> String {
        (name.split(separator: ":").last.map(String.init) ?? name).lowercased()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let n = local(elementName)
        text = ""
        if n == "response" { current = Response() }
        if n == "collection" { current?.isCollection = true }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        let n = local(elementName)
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch n {
        case "href": if current?.href.isEmpty == true { current?.href = value }
        case "getcontentlength": current?.size = Int64(value)
        case "getlastmodified": current?.modified = Self.dateFormatter.date(from: value)
        case "response":
            if let c = current { responses.append(c) }
            current = nil
        default: break
        }
        text = ""
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        failed = true
    }
}
