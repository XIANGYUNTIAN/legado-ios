import Foundation

/// 备份内容的分区（恢复时可逐项勾选）
enum BackupSection: String, CaseIterable, Identifiable {
    case bookshelf, progress, bookSources, rssSources, replaceRules, settings, history

    var id: String { rawValue }

    var title: String {
        switch self {
        case .bookshelf: return "书架与分组"
        case .progress: return "阅读进度（页内位置）"
        case .bookSources: return "书源"
        case .rssSources: return "订阅源"
        case .replaceRules: return "替换净化规则"
        case .settings: return "阅读与书架设置"
        case .history: return "阅读记录"
        }
    }
}

enum BackupError: LocalizedError {
    case notBackup
    case unsupportedVersion(Int)

    var errorDescription: String? {
        switch self {
        case .notBackup: return "不是阅读（果）的备份文件"
        case .unsupportedVersion(let v): return "备份版本 \(v) 比当前 App 新，请先升级 App"
        }
    }
}

/// 备份 / 恢复：所有数据打成**一个 JSON 文件**（legado-ios-backup-时间.json）。
///
/// 内容：书架（含分组、进度、换源记录）、页内阅读位置、书源、订阅源、替换规则（含总开关）、
/// 阅读设置、书架布局、阅读记录。**不含**本地书籍文件（体积大；本地书恢复时只在本机仍有文件时才还原）、
/// 不含 WebDAV 账号密码（只在 Keychain）、不含书源 Cookie / 登录态。
///
/// 恢复是**合并**而非覆盖：书源 / 订阅源按地址、替换规则按 id 去重更新；书架按书 id 合并，进度取较新的。
@MainActor
enum BackupService {
    static let format = "legado-ios-backup"
    static let version = 1
    static let filePrefix = "legado-ios-backup-"

    static func makeFileName(date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return "\(filePrefix)\(f.string(from: date)).json"
    }

    static func isBackupFileName(_ name: String) -> Bool {
        name.hasPrefix(filePrefix) && name.lowercased().hasSuffix(".json")
    }

    private static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
    }

    private static func jsonObject<T: Encodable>(_ value: T) -> Any? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    private static func jsonObject(rawText: String) -> Any? {
        guard let data = rawText.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    private static func jsonObject(file name: String) -> Any? {
        guard let data = try? Data(contentsOf: documents.appendingPathComponent(name)) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    // MARK: - 备份

    static func makeBackup(bookStore: BookStore, sourceStore: BookSourceStore,
                           subscriptionStore: SubscriptionSourceStore) throws -> Data {
        var root: [String: Any] = [
            "format": format,
            "version": version,
            "createdAt": ISO8601DateFormatter().string(from: Date()),
            "appVersion": AppInfo.versionText
        ]
        root["bookshelf"] = jsonObject(bookStore.books)
        root["shelfGroups"] = jsonObject(ShelfGroupStore.shared.groups)
        if let positions = PagePositionStore.shared.exportJSON(),
           let obj = try? JSONSerialization.jsonObject(with: positions) {
            root["pagePositions"] = obj
        }
        root["bookSources"] = jsonObject(sourceStore.sources)
        if let rss = try? subscriptionStore.exportText() {
            root["rssSources"] = jsonObject(rawText: rss)
        }
        root["replaceRules"] = jsonObject(rawText: ReplaceRuleStore.shared.exportJSON())
        root["replaceEnabled"] = ReplaceRuleStore.shared.isGloballyEnabled
        ReaderSettings.shared.save()
        root["readerSettings"] = jsonObject(file: "reader_settings.json")
        BookshelfSettings.shared.save()
        root["shelfLayout"] = jsonObject(file: "bookshelf_layout.json")
        root["readHistory"] = jsonObject(ReadHistoryStore.shared.entries)
        return try JSONSerialization.data(withJSONObject: root,
                                          options: [.prettyPrinted, .sortedKeys])
    }

    // MARK: - 读备份

    struct Parsed {
        let root: [String: Any]
        let createdAt: String?
        let appVersion: String?

        var availableSections: [BackupSection] {
            BackupSection.allCases.filter { s in
                switch s {
                case .bookshelf: return root["bookshelf"] != nil
                case .progress: return root["pagePositions"] != nil
                case .bookSources: return root["bookSources"] != nil
                case .rssSources: return root["rssSources"] != nil
                case .replaceRules: return root["replaceRules"] != nil
                case .settings: return root["readerSettings"] != nil || root["shelfLayout"] != nil
                case .history: return root["readHistory"] != nil
                }
            }
        }

        func count(_ key: String) -> Int { (root[key] as? [Any])?.count ?? 0 }

        var summary: String {
            var parts: [String] = []
            parts.append("书架 \(count("bookshelf")) 本")
            parts.append("书源 \(count("bookSources")) 个")
            parts.append("订阅源 \(count("rssSources")) 个")
            parts.append("替换规则 \(count("replaceRules")) 条")
            parts.append("阅读记录 \(count("readHistory")) 条")
            return parts.joined(separator: " · ")
        }
    }

    static func parse(_ data: Data) throws -> Parsed {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              root["format"] as? String == format else { throw BackupError.notBackup }
        let v = (root["version"] as? Int) ?? 1
        if v > version { throw BackupError.unsupportedVersion(v) }
        return Parsed(root: root, createdAt: root["createdAt"] as? String, appVersion: root["appVersion"] as? String)
    }

    // MARK: - 恢复

    private static func data(_ obj: Any?) -> Data? {
        guard let obj, JSONSerialization.isValidJSONObject(obj) else { return nil }
        return try? JSONSerialization.data(withJSONObject: obj)
    }

    private static func text(_ obj: Any?) -> String? {
        data(obj).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// 按勾选的分区合并恢复，返回人能看懂的结果
    static func restore(_ parsed: Parsed, sections: Set<BackupSection>, bookStore: BookStore,
                        sourceStore: BookSourceStore,
                        subscriptionStore: SubscriptionSourceStore) async -> String {
        let root = parsed.root
        var lines: [String] = []

        if sections.contains(.bookshelf) {
            var idMap: [String: String] = [:]
            if let d = data(root["shelfGroups"]), let groups = try? JSONDecoder().decode([ShelfGroup].self, from: d) {
                idMap = ShelfGroupStore.shared.restore(groups)
            }
            if let d = data(root["bookshelf"]), var books = try? JSONDecoder().decode([Book].self, from: d) {
                for i in books.indices {
                    if let g = books[i].groupId { books[i].groupId = idMap[g] ?? (ShelfGroupStore.shared.group(id: g) != nil ? g : nil) }
                }
                let r = bookStore.restoreShelf(books)
                var line = "书架：新增 \(r.added) 本，合并 \(r.updated) 本"
                if r.skipped > 0 { line += "，\(r.skipped) 本本地书本机没有文件已跳过" }
                lines.append(line)
            } else if root["bookshelf"] != nil {
                lines.append("书架：解析失败")
            }
        }

        if sections.contains(.progress), let d = data(root["pagePositions"]) {
            let n = PagePositionStore.shared.merge(rawJSON: d) { id in bookStore.book(id: id)?.lastChapterIndex }
            lines.append("页内位置：恢复 \(n) 本")
        }

        if sections.contains(.bookSources), let t = text(root["bookSources"]), (root["bookSources"] as? [Any])?.isEmpty == false {
            do {
                let n = try await sourceStore.importSources(from: t)
                lines.append("书源：导入 \(n) 个")
            } catch {
                lines.append("书源：\(error.localizedDescription)")
            }
        }

        if sections.contains(.rssSources), let t = text(root["rssSources"]), (root["rssSources"] as? [Any])?.isEmpty == false {
            do {
                let n = try await subscriptionStore.importSources(from: t)
                lines.append("订阅源：导入 \(n) 个")
            } catch {
                lines.append("订阅源：\(error.localizedDescription)")
            }
        }

        if sections.contains(.replaceRules) {
            if let t = text(root["replaceRules"]), (root["replaceRules"] as? [Any])?.isEmpty == false {
                do {
                    let n = try ReplaceRuleStore.shared.importRules(from: t)
                    lines.append("替换规则：导入 \(n) 条")
                } catch {
                    lines.append("替换规则：\(error.localizedDescription)")
                }
            }
            if let enabled = root["replaceEnabled"] as? Bool {
                ReplaceRuleStore.shared.isGloballyEnabled = enabled
            }
        }

        if sections.contains(.settings) {
            var done: [String] = []
            if let d = data(root["readerSettings"]) {
                try? d.write(to: documents.appendingPathComponent("reader_settings.json"), options: .atomic)
                ReaderSettings.shared.load()
                done.append("阅读设置")
            }
            if let d = data(root["shelfLayout"]) {
                try? d.write(to: documents.appendingPathComponent("bookshelf_layout.json"), options: .atomic)
                BookshelfSettings.shared.load()
                done.append("书架布局")
            }
            if !done.isEmpty { lines.append("设置：已恢复\(done.joined(separator: "、"))") }
        }

        if sections.contains(.history), let d = data(root["readHistory"]),
           let entries = try? JSONDecoder().decode([ReadHistoryEntry].self, from: d) {
            let n = ReadHistoryStore.shared.restore(entries)
            lines.append("阅读记录：合并 \(n) 条")
        }

        return lines.isEmpty ? "没有可恢复的内容" : lines.joined(separator: "\n")
    }
}
