import Foundation
import SwiftUI

/// 书架分组（参考 legado 书架分组 / 六阅「多选批量分组」）。
/// 一本书属于至多一个分组（Book.groupId）；分组本身存在 Documents/shelf_groups.json。
struct ShelfGroup: Identifiable, Codable, Equatable, Hashable {
    var id: String
    var name: String
    var order: Int

    init(id: String = UUID().uuidString, name: String, order: Int) {
        self.id = id
        self.name = name
        self.order = order
    }
}

@MainActor
final class ShelfGroupStore: ObservableObject {
    static let shared = ShelfGroupStore()

    @Published private(set) var groups: [ShelfGroup] = []

    private let fileURL: URL
    private let writer: JSONFileWriter<[ShelfGroup]>

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        fileURL = docs.appendingPathComponent("shelf_groups.json")
        writer = JSONFileWriter(url: fileURL)
        if let decoded = JSONFileGuard.load([ShelfGroup].self, from: fileURL) {
            groups = decoded.sorted { $0.order < $1.order }
        }
    }

    private func persist() {
        writer.scheduleImmediate(groups)
    }

    func group(id: String?) -> ShelfGroup? {
        guard let id else { return nil }
        return groups.first { $0.id == id }
    }

    /// 新建分组；同名分组已存在时返回已有的
    @discardableResult
    func add(name: String) -> ShelfGroup? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let existing = groups.first(where: { $0.name == trimmed }) { return existing }
        let g = ShelfGroup(name: trimmed, order: (groups.map(\.order).max() ?? 0) + 1)
        groups.append(g)
        persist()
        return g
    }

    func rename(_ id: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[i].name = trimmed
        persist()
    }

    /// 删除分组；组内书籍由调用方 BookStore.clearGroup 移回未分组
    func delete(_ id: String) {
        groups.removeAll { $0.id == id }
        persist()
    }

    func move(from source: IndexSet, to destination: Int) {
        groups.move(fromOffsets: source, toOffset: destination)
        for i in groups.indices { groups[i].order = i + 1 }
        persist()
    }

    /// 备份恢复：按 id 合并（同名不同 id 的也视为同一组，避免重复）
    func restore(_ incoming: [ShelfGroup]) -> [String: String] {
        var idMap: [String: String] = [:]
        var merged = groups
        for g in incoming {
            if let i = merged.firstIndex(where: { $0.id == g.id }) {
                merged[i].name = g.name
                idMap[g.id] = g.id
            } else if let same = merged.first(where: { $0.name == g.name }) {
                idMap[g.id] = same.id
            } else {
                var copy = g
                copy.order = (merged.map(\.order).max() ?? 0) + 1
                merged.append(copy)
                idMap[g.id] = g.id
            }
        }
        groups = merged
        persist()
        return idMap
    }
}

/// 书架筛选 chip：全部 / 智能筛选（在读·未读·有更新·本地）/ 各分组 / 未分组
enum ShelfFilter: Hashable {
    case all
    case reading
    case unread
    case updated
    case local
    case ungrouped
    case group(String)

    var storageKey: String {
        switch self {
        case .all: return "all"
        case .reading: return "reading"
        case .unread: return "unread"
        case .updated: return "updated"
        case .local: return "local"
        case .ungrouped: return "ungrouped"
        case .group(let id): return "group:\(id)"
        }
    }

    init(storageKey: String) {
        switch storageKey {
        case "reading": self = .reading
        case "unread": self = .unread
        case "updated": self = .updated
        case "local": self = .local
        case "ungrouped": self = .ungrouped
        default:
            if storageKey.hasPrefix("group:") {
                self = .group(String(storageKey.dropFirst(6)))
            } else {
                self = .all
            }
        }
    }

    static let smart: [ShelfFilter] = [.reading, .unread, .updated, .local]

    var title: String {
        switch self {
        case .all: return "全部"
        case .reading: return "在读"
        case .unread: return "未读"
        case .updated: return "有更新"
        case .local: return "本地"
        case .ungrouped: return "未分组"
        case .group: return ""
        }
    }

    /// 是否已开始读：有阅读时间或进度不在第 0 章
    static func isStarted(_ book: Book) -> Bool {
        book.lastReadAt != nil || book.lastChapterIndex > 0
    }

    func matches(_ book: Book) -> Bool {
        switch self {
        case .all: return true
        case .reading: return Self.isStarted(book)
        case .unread: return !Self.isStarted(book)
        case .updated: return book.hasUpdate
        case .local: return !book.supportsRuleReading
        case .ungrouped: return book.groupId == nil
        case .group(let id): return book.groupId == id
        }
    }
}
