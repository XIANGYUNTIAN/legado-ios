import Foundation
import CoreFoundation

/// 外部导入的执行端（ContentView.onOpenURL 调用）：读文件头判断类型、下载 src、按类型导入到各 Store。
/// 解析规则本身在 ExternalImportLink.swift（纯函数，有 harness 测试）。
enum ExternalImportIO {
    /// 规则 JSON 文件上限（书源合集一般几 MB）
    static let maxRuleFileBytes = 30 * 1024 * 1024

    /// 读取 txt / json / 无扩展名文件的开头，用于路由：
    /// 开头像 JSON（{ / [）时读全文（不超过上限），否则只返回前 4KB 的文本。其他扩展名返回 nil。
    static func readHead(_ url: URL) -> String? {
        let ext = url.pathExtension.lowercased()
        guard ["txt", "json", ""].contains(ext) else { return nil }
        let secured = url.startAccessingSecurityScopedResource()
        defer { if secured { url.stopAccessingSecurityScopedResource() } }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let prefix = try? handle.read(upToCount: 4096), !prefix.isEmpty else { return nil }
        let headText = decode(prefix) ?? String(decoding: prefix, as: UTF8.self)
        let trimmed = headText.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}")))
        guard trimmed.hasPrefix("{") || trimmed.hasPrefix("[") else { return headText }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= maxRuleFileBytes, let all = try? Data(contentsOf: url) else { return headText }
        return decode(all) ?? headText
    }

    static func decode(_ data: Data) -> String? {
        if let s = String(data: data, encoding: .utf8) { return s }
        let gb = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        return String(data: data, encoding: String.Encoding(rawValue: gb))
    }
}

@MainActor
enum ExternalImportRouter {
    /// 把一段规则 JSON 导入到对应 Store，返回提示文案
    static func importRules(text: String, kind: ExternalImportKind,
                            sourceStore: BookSourceStore,
                            subscriptionStore: SubscriptionSourceStore) async throws -> String {
        var resolved = kind
        if resolved == .auto {
            guard let detected = ImportContentSniffer.detect(json: text) else {
                throw ExternalImportLinkError.invalidSource
            }
            resolved = detected
        }
        switch resolved {
        case .bookSource, .auto:
            let n = try await sourceStore.importSources(from: text)
            return "已导入 \(n) 个书源，在「我的 › 书源管理」查看"
        case .rssSource:
            let n = try await subscriptionStore.importSources(from: text)
            return "已导入 \(n) 个订阅源，在「订阅」查看"
        case .replaceRule:
            let n = try ReplaceRuleStore.shared.importRules(from: text)
            return "已导入 \(n) 条替换净化规则"
        }
    }

    /// 执行导入链接：远程地址先下载
    static func run(_ link: ExternalImportLink, sourceStore: BookSourceStore,
                    subscriptionStore: SubscriptionSourceStore) async throws -> String {
        let text: String
        switch link.payload {
        case .json(let json): text = json
        case .remote(let url): text = try await BookSourceStore.fetchText(from: url)
        }
        return try await importRules(text: text, kind: link.kind,
                                     sourceStore: sourceStore, subscriptionStore: subscriptionStore)
    }
}
