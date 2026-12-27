import Foundation

/// 线程安全的已编译正则缓存（有界 LRU）。
///
/// 背景：替换净化规则、章节名对齐、规则引擎 `##regex##`、`:regex` 列表规则、JsonPath `=~`
/// 都在热路径上（本地整本净化、几千章目录逐条求值）反复 `NSRegularExpression(pattern:)`，
/// 同一 pattern 每次重新编译。这里统一缓存：
/// - key = pattern + options；命中直接复用（NSRegularExpression 本身线程安全，可跨线程共用）；
/// - **无效 pattern 也缓存**（记为失败），调用方不会对同一个坏正则反复编译、反复抛错；
/// - 容量有界（默认 256），按最近使用淘汰（LRU），不会因书源 / 规则很多而无限增长；
/// - 所有方法可在任意线程调用（内部一把 NSLock，编译在锁外进行，不阻塞其他线程的命中）。
///
/// 纯 Foundation，无 UIKit 依赖：`tools/regex_cache_harness` 直接编译本文件做逻辑测试。
final class RegexCache: @unchecked Sendable {
    static let shared = RegexCache(capacity: 256)

    /// 缓存条目：nil = 该 pattern 编译失败（负缓存）
    private final class Node {
        let key: String
        var regex: NSRegularExpression?
        var prev: Node?
        var next: Node?
        init(key: String, regex: NSRegularExpression?) {
            self.key = key
            self.regex = regex
        }
    }

    let capacity: Int
    private let lock = NSLock()
    private var map: [String: Node] = [:]
    /// 双向链表：head = 最近使用，tail = 最久未用
    private var head: Node?
    private var tail: Node?

    /// 统计（测试 / 调试用）
    private(set) var hits = 0
    private(set) var misses = 0

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    // MARK: - 公开接口

    /// 取（或编译并缓存）正则；pattern 无效时返回 nil（失败同样被缓存）
    func regex(_ pattern: String, options: NSRegularExpression.Options = []) -> NSRegularExpression? {
        let key = Self.key(pattern, options)
        lock.lock()
        if let node = map[key] {
            moveToFront(node)
            hits += 1
            let r = node.regex
            lock.unlock()
            return r
        }
        misses += 1
        lock.unlock()

        // 编译放在锁外：慢正则编译不阻塞其他线程的命中；并发同 key 最多重复编译一次，结果等价
        let compiled = try? NSRegularExpression(pattern: pattern, options: options)

        lock.lock()
        if let existing = map[key] {
            moveToFront(existing)
            let r = existing.regex
            lock.unlock()
            return r
        }
        let node = Node(key: key, regex: compiled)
        map[key] = node
        insertFront(node)
        while map.count > capacity, let last = tail {
            unlink(last)
            map.removeValue(forKey: last.key)
        }
        lock.unlock()
        return compiled
    }

    /// 与 `try NSRegularExpression(pattern:)` 等价的抛错版本（失败同样走缓存，不重复编译）
    func compiled(_ pattern: String, options: NSRegularExpression.Options = []) throws -> NSRegularExpression {
        if let r = regex(pattern, options: options) { return r }
        throw NSError(domain: "RegexCache", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "无效的正则：\(pattern)"])
    }

    /// pattern 是否已在缓存中（不改变 LRU 顺序；测试用）
    func contains(_ pattern: String, options: NSRegularExpression.Options = []) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return map[Self.key(pattern, options)] != nil
    }

    /// pattern 是否被缓存为「无效」（测试用）
    func isCachedFailure(_ pattern: String, options: NSRegularExpression.Options = []) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let node = map[Self.key(pattern, options)] else { return false }
        return node.regex == nil
    }

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return map.count
    }

    func removeAll() {
        lock.lock()
        map.removeAll()
        head = nil
        tail = nil
        hits = 0
        misses = 0
        lock.unlock()
    }

    // MARK: - 链表（调用方持锁）

    private static func key(_ pattern: String, _ options: NSRegularExpression.Options) -> String {
        "\(options.rawValue)\u{1}" + pattern
    }

    private func insertFront(_ node: Node) {
        node.prev = nil
        node.next = head
        head?.prev = node
        head = node
        if tail == nil { tail = node }
    }

    private func unlink(_ node: Node) {
        if let p = node.prev { p.next = node.next } else { head = node.next }
        if let n = node.next { n.prev = node.prev } else { tail = node.prev }
        node.prev = nil
        node.next = nil
    }

    private func moveToFront(_ node: Node) {
        guard head !== node else { return }
        unlink(node)
        insertFront(node)
    }
}
