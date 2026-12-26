import Foundation

// MARK: - 外部导入：URL scheme 与「用其他应用打开」的路由（纯 Foundation，可在 harness 里单测）
//
// 兼容 legado / legado-E 的导入链接（OnLineImportActivity / 小浣熊 RuleImportInput 同一套）：
//   legado://import/bookSource?src=<url|json>
//   legado://import/rssSource?src=...
//   legado://import/replaceRule?src=...
//   legado://import/auto?src=...            （按下载到的 JSON 内容判断类型）
//   yuedu://booksource/importonline?src=...  （旧版「阅读」3.x 链接）
//   yuedu://rsssource/importonline?src=...
//   yuedu://replace/importonline?src=...
// 两个 scheme 等价（legado://booksource/importonline 也认）。
// 其他类型（httpTTS / textTocRule / theme / readConfig / dictRule / addToBookshelf）本端尚不支持，
// 解析为 .unsupportedKind，界面给出明确提示而不是静默忽略。

enum ExternalImportKind: String, Equatable, CaseIterable {
    case bookSource
    case rssSource
    case replaceRule
    /// 由内容判断（legado://import/auto）
    case auto

    var title: String {
        switch self {
        case .bookSource: return "书源"
        case .rssSource: return "订阅源"
        case .replaceRule: return "替换净化规则"
        case .auto: return "规则"
        }
    }
}

enum ExternalImportPayload: Equatable {
    /// 远程 http(s) 地址：下载后按 JSON 导入
    case remote(URL)
    /// src 直接就是 JSON 文本
    case json(String)

    /// 提示用的简短来源描述（只显示主机名，不回显完整地址里的 token 类参数）
    var displaySource: String {
        switch self {
        case .remote(let url): return url.host ?? url.absoluteString
        case .json: return "链接内嵌 JSON"
        }
    }
}

struct ExternalImportLink: Equatable {
    var kind: ExternalImportKind
    var payload: ExternalImportPayload
}

enum ExternalImportLinkError: Error, Equatable, LocalizedError {
    /// 不是 legado:// / yuedu:// 链接
    case notImportLink
    /// 是导入链接，但类型本端不支持（携带原始类型名）
    case unsupportedKind(String)
    /// 缺少 src 参数
    case missingSource
    /// src 不是 http(s) 地址也不是 JSON（或又是一个 legado:// 链接，防止递归）
    case invalidSource

    var errorDescription: String? {
        switch self {
        case .notImportLink: return "不是阅读导入链接"
        case .unsupportedKind(let k): return "暂不支持导入此类型：\(k)"
        case .missingSource: return "导入链接缺少 src 参数"
        case .invalidSource: return "导入链接的 src 不是有效的 http(s) 地址或 JSON"
        }
    }
}

enum ExternalImportLinkParser {
    static let schemes: Set<String> = ["legado", "yuedu"]

    static func isImportScheme(_ url: URL) -> Bool {
        schemes.contains(url.scheme?.lowercased() ?? "")
    }

    /// 解析导入链接
    static func parse(_ url: URL) throws -> ExternalImportLink {
        guard isImportScheme(url) else { throw ExternalImportLinkError.notImportLink }
        let host = (url.host ?? "").lowercased()
        let pathParts = url.path.split(separator: "/").map { String($0) }
        let firstPath = pathParts.first ?? ""

        let kind: ExternalImportKind
        if host == "import" {
            switch firstPath.lowercased() {
            case "booksource", "importonline": kind = .bookSource
            case "rsssource": kind = .rssSource
            case "replacerule", "replace": kind = .replaceRule
            case "auto": kind = .auto
            case "": throw ExternalImportLinkError.unsupportedKind("(空)")
            default: throw ExternalImportLinkError.unsupportedKind(firstPath)
            }
        } else {
            // 旧格式：<类型>/importonline
            switch host {
            case "booksource": kind = .bookSource
            case "rsssource": kind = .rssSource
            case "replace", "replacerule": kind = .replaceRule
            default: throw ExternalImportLinkError.unsupportedKind(host.isEmpty ? "(空)" : host)
            }
            guard firstPath.lowercased() == "importonline" else {
                throw ExternalImportLinkError.unsupportedKind("\(host)/\(firstPath)")
            }
        }

        guard let raw = srcValue(of: url), !raw.isEmpty else { throw ExternalImportLinkError.missingSource }
        return ExternalImportLink(kind: kind, payload: try payload(from: raw))
    }

    /// 取 src 参数。
    /// legado 生成的链接 src 常常**没有百分号编码**（src=https://x.com/a.json?v=1&t=2），
    /// URLComponents 会在第一个 & 处截断；因此 src 之后的整段都算 src（src 总是最后一个参数）。
    /// 若整段是编码过的（http%3A%2F%2F… / %7B…），再解码一次。
    static func srcValue(of url: URL) -> String? {
        let absolute = url.absoluteString
        guard let q = absolute.firstIndex(of: "?") else { return nil }
        let query = absolute[absolute.index(after: q)...]
        var value: Substring?
        if query.hasPrefix("src=") {
            value = query.dropFirst(4)
        } else if let r = query.range(of: "&src=") {
            value = query[r.upperBound...]
        }
        guard var s = value.map(String.init) else { return nil }
        // #requestWithoutUA 这类标记原样保留，payload(from:) 里去掉
        let lower = s.lowercased()
        let encodedPrefixes = ["http%3a", "https%3a", "%7b", "%5b", "%20%7b", "%0a"]
        if encodedPrefixes.contains(where: { lower.hasPrefix($0) }) || (lower.hasPrefix("http") && lower.contains("%3a%2f%2f")) {
            s = s.removingPercentEncoding ?? s
        } else if s.hasPrefix("{") == false, s.hasPrefix("[") == false,
                  let decoded = s.removingPercentEncoding,
                  decoded.hasPrefix("{") || decoded.hasPrefix("[") {
            s = decoded
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func payload(from raw: String) throws -> ExternalImportPayload {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            return .json(trimmed)
        }
        var link = trimmed
        for marker in ["#requestWithoutUA", "%23requestWithoutUA"] where link.hasSuffix(marker) {
            link = String(link.dropLast(marker.count))
        }
        guard let url = URL(string: link) ?? URL(string: link.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.union(.urlPathAllowed)) ?? ""),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else {
            throw ExternalImportLinkError.invalidSource
        }
        return .remote(url)
    }
}

// MARK: - JSON 内容嗅探

enum ImportContentSniffer {
    /// 判断一段 JSON 是哪种规则（只看第一个对象的字段）。
    /// - bookSourceUrl → 书源；{"sourceUrls":[...]} 包装默认按书源
    /// - pattern（+ replacement）→ 替换规则
    /// - sourceUrl + sourceName（且没有 bookSourceUrl）→ 订阅源
    /// - format == legado-ios-backup → 由调用方另行处理（backup）
    static func detect(json text: String) -> ExternalImportKind? {
        guard let data = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}"))).data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return nil }
        let first: [String: Any]?
        if let dict = obj as? [String: Any] {
            first = dict
        } else if let arr = obj as? [Any] {
            first = arr.lazy.compactMap { $0 as? [String: Any] }.first
        } else {
            first = nil
        }
        guard let d = first else { return nil }
        if d["bookSourceUrl"] != nil { return .bookSource }
        if d["sourceUrls"] is [Any] { return .bookSource }
        if d["pattern"] != nil && (d["replacement"] != nil || d["isRegex"] != nil || d["scope"] != nil) { return .replaceRule }
        if d["sourceUrl"] != nil && (d["sourceName"] != nil || d["ruleArticles"] != nil) { return .rssSource }
        return nil
    }

    /// 是否是本应用的备份文件
    static func isAppBackup(json text: String) -> Bool {
        // 只看开头，避免整份解析大备份
        let head = String(text.prefix(512))
        return head.contains("\"legado-ios-backup\"")
    }
}

// MARK: - 打开的文件怎么处理

enum ExternalFileRoute: Equatable {
    /// 漫画包（.cbz / 带图片的 .zip，后者由调用方再检查内容）
    case comicArchive
    /// 书籍（txt / epub / pdf / docx …）
    case book
    /// 规则 JSON（书源 / 订阅源 / 替换规则）
    case rules(ExternalImportKind)
    /// 本应用备份
    case backup
    /// 无法识别的 JSON
    case unknownJSON

    /// - ext: 小写扩展名
    /// - head: 文件开头若干字节解出的文本（txt/json 才需要；读不到传 nil）
    static func classify(ext: String, head: String?) -> ExternalFileRoute {
        let ext = ext.lowercased()
        switch ext {
        case "cbz", "zip":
            return .comicArchive
        case "json":
            guard let head else { return .unknownJSON }
            if ImportContentSniffer.isAppBackup(json: head) { return .backup }
            if let kind = ImportContentSniffer.detect(json: head) { return .rules(kind) }
            return .unknownJSON
        case "txt", "":
            // txt 可能是书，也可能是存成 txt 的书源（legado 分享书源常见）
            guard let head else { return .book }
            let t = head.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}")))
            if t.hasPrefix("{") || t.hasPrefix("[") {
                if ImportContentSniffer.isAppBackup(json: t) { return .backup }
                if let kind = ImportContentSniffer.detect(json: t) { return .rules(kind) }
            }
            return .book
        default:
            return .book
        }
    }
}
