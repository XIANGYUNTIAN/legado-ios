import Foundation

// RegexCache / ChapterCachePolicy / ChapterDiskStore 逻辑测试。
// 运行：bash tools/regex_cache_harness/run.sh（需 swiftc；CI 在构建前执行）

var failures = 0
var passed = 0
func check(_ cond: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
    if cond { passed += 1 } else { failures += 1; print("FAIL: \(name) \(detail())") }
}
func eq<T: Equatable>(_ a: T, _ b: T, _ name: String) { check(a == b, name, "got \(a), want \(b)") }

// MARK: - RegexCache

do {
    let c = RegexCache(capacity: 3)
    let r1 = c.regex("a+b")
    let r1b = c.regex("a+b")
    check(r1 != nil, "regex 编译成功")
    check(r1 === r1b, "同 pattern 复用同一实例")
    eq(c.hits, 1, "命中计数")
    eq(c.misses, 1, "未命中计数")

    // options 参与 key
    let ci = c.regex("a+b", options: [.caseInsensitive])
    check(ci != nil && ci !== r1, "options 不同 = 不同条目")
    eq(c.count, 2, "两个条目")

    // 负缓存
    check(c.regex("(unclosed") == nil, "无效正则返回 nil")
    check(c.isCachedFailure("(unclosed"), "无效正则被缓存为失败")
    let missesBefore = c.misses
    check(c.regex("(unclosed") == nil, "再次请求无效正则仍为 nil")
    eq(c.misses, missesBefore, "无效正则第二次命中缓存，不重新编译")
    var threw = false
    do { _ = try c.compiled("[z-a]") } catch { threw = true }
    check(threw, "compiled() 对无效正则抛错")

    // LRU：容量 3，当前 [a+b/ci, (unclosed, [z-a]]，再访问 a+b 后插入新条目应淘汰最久未用者
    let c2 = RegexCache(capacity: 3)
    _ = c2.regex("x1"); _ = c2.regex("x2"); _ = c2.regex("x3")
    _ = c2.regex("x1")            // x1 变成最近使用
    _ = c2.regex("x4")            // 淘汰 x2
    check(c2.contains("x1"), "LRU 保留最近使用的 x1")
    check(!c2.contains("x2"), "LRU 淘汰最久未用的 x2")
    check(c2.contains("x3") && c2.contains("x4"), "LRU 保留 x3 x4")
    eq(c2.count, 3, "容量上限 3")
    for i in 0..<100 { _ = c2.regex("p\(i)") }
    eq(c2.count, 3, "大量插入后仍不超过容量")

    // 匹配结果与直接编译一致
    let text = "第12章 开始 第3章"
    let direct = try! NSRegularExpression(pattern: "第(\\d+)章")
    let cached = RegexCache.shared.regex("第(\\d+)章")!
    let ns = text as NSString
    let r = NSRange(location: 0, length: ns.length)
    eq(cached.matches(in: text, range: r).count, direct.matches(in: text, range: r).count, "缓存正则匹配结果一致")
    eq(cached.stringByReplacingMatches(in: text, range: r, withTemplate: "[$1]"),
       direct.stringByReplacingMatches(in: text, range: r, withTemplate: "[$1]"), "缓存正则替换结果一致")

    // 并发：多线程同时读写不崩溃、容量不越界、同 pattern 结果一致
    let shared = RegexCache(capacity: 64)
    let group = DispatchGroup()
    final class Counter: @unchecked Sendable { let lock = NSLock(); var value = 0
        func bump() { lock.lock(); value += 1; lock.unlock() } }
    let mismatches = Counter()
    for t in 0..<8 {
        group.enter()
        DispatchQueue.global().async {
            for i in 0..<2000 {
                let p = "k\((i * (t + 1)) % 200)\\d*"
                guard let rx = shared.regex(p) else { mismatches.bump(); continue }
                if rx.pattern != p { mismatches.bump() }
                if i % 97 == 0 { _ = shared.regex("(bad\(i % 5)") }
            }
            group.leave()
        }
    }
    group.wait()
    eq(mismatches.value, 0, "并发：取到的正则 pattern 正确")
    check(shared.count <= 64, "并发：容量不越界", "count=\(shared.count)")
}

// MARK: - ChapterCachePolicy

do {
    typealias P = ChapterCachePolicy
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    let files = [
        P.FileInfo(path: "/a/1.txt", bytes: 40, lastAccess: t0.addingTimeInterval(30)),
        P.FileInfo(path: "/a/2.txt", bytes: 40, lastAccess: t0.addingTimeInterval(10)),   // 最旧
        P.FileInfo(path: "/b/1.txt", bytes: 40, lastAccess: t0.addingTimeInterval(20)),
        P.FileInfo(path: "/b/2.txt", bytes: 40, lastAccess: t0.addingTimeInterval(40)),   // 最新
    ]
    eq(P.evictionPlan(files, capBytes: 200), [], "未超上限不删")
    eq(P.evictionPlan(files, capBytes: nil), [], "不限制不删")
    eq(P.evictionPlan(files, capBytes: 0), [], "上限 0 视为不限制")
    // 总 160 > 上限 100，目标 90：删最旧的直到 <= 90 → 删 2 个（/a/2、/b/1）剩 80
    eq(P.evictionPlan(files, capBytes: 100), ["/a/2.txt", "/b/1.txt"], "按访问时间从旧到新删到 90% 以下")
    eq(P.evictionPlan(files, capBytes: 100, protected: ["/a/2.txt"]), ["/b/1.txt", "/a/1.txt"], "受保护文件跳过")
    eq(P.evictionPlan(files, capBytes: 150, targetRatio: 1.0), ["/a/2.txt"], "targetRatio 1.0 刚好降到上限以下")
    eq(P.capBytes(megabytes: 300), Int64(300 * 1024 * 1024), "300MB 字节数")
    check(P.capBytes(megabytes: 0) == nil, "0 = 不限制")
    eq(P.label(megabytes: 1000), "1 GB", "1000MB 显示 1 GB")
    eq(P.label(megabytes: 0), "不限制", "0 显示不限制")

    let now = t0.addingTimeInterval(10 * 86400)
    let dirs: [(name: String, modified: Date)] = [
        ("keep", t0),                                  // 被引用
        ("old", t0),                                   // 孤儿且过期
        ("fresh", now.addingTimeInterval(-3600)),      // 孤儿但在宽限期内（搜索打开未入架）
    ]
    eq(P.orphanDirectories(dirs, referenced: ["keep"], now: now), ["old"], "孤儿：只删未引用且超过宽限期的")
}

// MARK: - ChapterDiskStore（真实文件）

do {
    let root = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("chapter_cache_harness_\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    var cap: Int64? = nil
    let store = ChapterDiskStore(root: root, capProvider: { cap })

    let body = String(repeating: "字", count: 1000)        // 3000 字节 + 地址行
    store.write("bookA", index: 0, url: "http://x/0", text: body)
    eq(store.read("bookA", index: 0, url: "http://x/0"), body, "写入后可读")
    check(store.read("bookA", index: 0, url: "http://x/other") == nil, "地址不符视为未命中")
    check(store.read("bookA", index: 1, url: "http://x/1") == nil, "未写章节未命中")
    store.write("bookA", index: 1, url: "http://x/1", text: "   \n")
    check(store.read("bookA", index: 1, url: "http://x/1") == nil, "空白正文不写")

    // 造 10 章，时间依次递增；读一次第 0 章使其变成最近访问
    let fm = FileManager.default
    for i in 0..<10 {
        let key = i < 5 ? "bookA" : "bookB"
        store.write(key, index: i, url: "http://x/\(i)", text: body)
        let f = store.fileURL(key, index: i)
        try? fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000 + Double(i) * 60)], ofItemAtPath: f.path)
    }
    _ = store.read("bookA", index: 0, url: "http://x/0")       // 刷新访问时间 → 最新
    store.waitForMaintenance()
    let total = store.totalBytes()
    let per = total / 10
    eq(store.usage("bookA").chapters, 5, "bookA 5 章")
    eq(store.usage("bookB").chapters, 5, "bookB 5 章")

    // 上限 = 5 章大小 → 删到 4.5 章以下 → 删 6 章（最旧的 1..6），保留 0（刚读过）、7、8、9
    cap = per * 5
    let removed = store.trimNow()
    eq(removed.count, 6, "按上限删除 6 章")
    check(store.read("bookA", index: 0, url: "http://x/0") != nil, "刚读过的第 0 章保留（LRU）")
    check(store.read("bookA", index: 1, url: "http://x/1") == nil, "最久未读的第 1 章被删")
    check(store.read("bookB", index: 9, url: "http://x/9") != nil, "最新的第 9 章保留")
    check(store.totalBytes() <= cap!, "清理后总量不超过上限")

    // 写入触发后台清理
    cap = per * 2
    store.write("bookC", index: 0, url: "http://x/c0", text: body)
    store.waitForMaintenance()
    check(store.totalBytes() <= cap!, "写入超限后自动清理", "total=\(store.totalBytes()) cap=\(cap!)")
    check(store.read("bookC", index: 0, url: "http://x/c0") != nil, "刚写入的章节不被清理")

    // 清一本书
    cap = nil
    store.write("bookD", index: 0, url: "u", text: body)
    store.clear("bookD")
    eq(store.usage("bookD").chapters, 0, "clear 清除整本")
    check(!fm.fileExists(atPath: store.directory("bookD").path), "clear 删除目录")

    // 孤儿：bookE 未被引用且很久没动 → 删；bookF 未被引用但刚写 → 留；bookC 被引用 → 留
    store.write("bookE", index: 0, url: "u", text: body)
    store.write("bookF", index: 0, url: "u", text: body)
    try? fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -10 * 86400)],
                          ofItemAtPath: store.directory("bookE").path)
    let orphans = store.removeOrphans(referenced: ["bookC"])
    eq(orphans, ["bookE"], "孤儿目录只删过期未引用的")
    check(fm.fileExists(atPath: store.directory("bookF").path), "宽限期内的未引用目录保留")
    check(fm.fileExists(atPath: store.directory("bookC").path), "被引用目录保留")

    store.clearAll()
    eq(store.totalBytes(), 0, "clearAll 清空")
}

print("regex-cache / chapter-cache harness: \(passed) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
