import Foundation

/// 书籍级规则变量持久化（对应 legado `Book.variable` / `SearchBook.variable`）。
///
/// legado 的 `@put` / `java.put` 在搜索、详情、目录、正文各阶段都写进同一本书的
/// variable 映射，后续阶段的 `@get` / `java.get` 可以读到。iOS 版此前每个阶段各 new 一个
/// RuleEngine，变量字典互不相通，「目录 put、正文 get」类书源全部失效。
///
/// 这里按 bookUrl 保存一份变量表：
/// - RuleEngine.setBook(book) 绑定 key 后，put 写穿到这里，get 本地缺失时回落读这里；
/// - 搜索阶段（尚无 Book）由 SearchCoordinator 在每条结果解析后按 bookUrl merge 一次快照。
///
/// 存储：Application Support/legado/book_variables.json，内存为主、延迟 1s 落盘；
/// 最多保留 maxEntries 本（按最近访问淘汰），避免搜索结果无限累积。线程安全。
final class BookVariableStore {
    static let shared = BookVariableStore()

    private struct Entry: Codable {
        var vars: [String: String]
        var touched: Double
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var loaded = false
    private var saveScheduled = false
    private let maxEntries = 800
    private let ioQueue = DispatchQueue(label: "legado.bookVariable.io", qos: .utility)

    private var fileURL: URL? {
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return dir.appendingPathComponent("legado", isDirectory: true)
            .appendingPathComponent("book_variables.json")
    }

    /// 变量表的 key：bookUrl 原文（去首尾空白）。搜索结果写入与书架 Book.bookUrl 是同一字符串。
    static func key(for bookUrl: String?) -> String? {
        guard let raw = bookUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return raw
    }

    // MARK: - 读写

    func get(_ name: String, book key: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        loadIfNeededLocked()
        return entries[key]?.vars[name]
    }

    func variables(book key: String) -> [String: String] {
        lock.lock(); defer { lock.unlock() }
        loadIfNeededLocked()
        return entries[key]?.vars ?? [:]
    }

    func put(_ name: String, _ value: String, book key: String) {
        lock.lock()
        loadIfNeededLocked()
        var entry = entries[key] ?? Entry(vars: [:], touched: 0)
        if entry.vars[name] == value, entry.touched > 0 {
            lock.unlock()
            return
        }
        entry.vars[name] = value
        entry.touched = Date().timeIntervalSince1970
        entries[key] = entry
        trimLocked()
        lock.unlock()
        scheduleSave()
    }

    /// 合并一份变量快照（搜索阶段：每条结果解析完后调用）
    func merge(_ vars: [String: String], book key: String) {
        guard !vars.isEmpty else { return }
        lock.lock()
        loadIfNeededLocked()
        var entry = entries[key] ?? Entry(vars: [:], touched: 0)
        var changed = false
        for (k, v) in vars where entry.vars[k] != v {
            entry.vars[k] = v
            changed = true
        }
        guard changed else { lock.unlock(); return }
        entry.touched = Date().timeIntervalSince1970
        entries[key] = entry
        trimLocked()
        lock.unlock()
        scheduleSave()
    }

    // MARK: - 持久化

    private func loadIfNeededLocked() {
        guard !loaded else { return }
        loaded = true
        guard let url = fileURL, let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) else { return }
        entries = decoded
    }

    private func trimLocked() {
        guard entries.count > maxEntries else { return }
        let overflow = entries.count - maxEntries
        let oldest = entries.sorted { $0.value.touched < $1.value.touched }.prefix(overflow)
        for (key, _) in oldest { entries.removeValue(forKey: key) }
    }

    private func scheduleSave() {
        lock.lock()
        if saveScheduled { lock.unlock(); return }
        saveScheduled = true
        lock.unlock()
        ioQueue.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.saveNow()
        }
    }

    private func saveNow() {
        lock.lock()
        saveScheduled = false
        let snapshot = entries
        lock.unlock()
        guard let url = fileURL, let data = try? JSONEncoder().encode(snapshot) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
