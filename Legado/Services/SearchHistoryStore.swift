import Foundation
import Combine

/// 搜索历史（UserDefaults 持久化，最新在前、去重、上限 30；逻辑见 SearchHistoryLogic）
@MainActor
final class SearchHistoryStore: ObservableObject {
    static let shared = SearchHistoryStore()
    private static let key = "legado.searchHistory.v1"

    @Published private(set) var items: [String]

    init() {
        items = UserDefaults.standard.stringArray(forKey: Self.key) ?? []
    }

    func add(_ keyword: String) {
        items = SearchHistoryLogic.adding(keyword, to: items)
        persist()
    }

    func remove(_ keyword: String) {
        items.removeAll { $0 == keyword }
        persist()
    }

    func clear() {
        items = []
        persist()
    }

    private func persist() {
        UserDefaults.standard.set(items, forKey: Self.key)
    }
}

/// 搜索范围：全部书源 / 某分组 / 单个书源。以字符串持久化（@AppStorage）：
/// "all" / "group:<分组名>" / "source:<bookSourceUrl>"
enum SearchScope: Equatable {
    case all
    case group(String)
    case source(String)

    init(raw: String) {
        if raw.hasPrefix("group:") { self = .group(String(raw.dropFirst(6))) }
        else if raw.hasPrefix("source:") { self = .source(String(raw.dropFirst(7))) }
        else { self = .all }
    }

    var raw: String {
        switch self {
        case .all: return "all"
        case .group(let g): return "group:" + g
        case .source(let s): return "source:" + s
        }
    }
}

/// 书源响应耗时（毫秒）记录：搜索时顺带测得，供书源管理「按响应时间」排序。
/// 存 UserDefaults（url → ms，取最近一次）。线程安全：只在调用方汇总后一次写入。
enum SourceResponseTimes {
    private static let key = "legado.sourceRespondMs.v1"
    private static let lock = NSLock()

    static func all() -> [String: Int] {
        lock.lock(); defer { lock.unlock() }
        return (UserDefaults.standard.dictionary(forKey: key) as? [String: Int]) ?? [:]
    }

    static func record(_ map: [String: Int]) {
        guard !map.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        var d = (UserDefaults.standard.dictionary(forKey: key) as? [String: Int]) ?? [:]
        for (k, v) in map { d[k] = v }
        UserDefaults.standard.set(d, forKey: key)
    }
}
