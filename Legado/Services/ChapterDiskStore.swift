import Foundation

/// 章节正文磁盘存储（ChapterCache 的 IO 层，纯 Foundation）。
///
/// 布局：`<root>/<dirKey>/<index>.txt`，文件首行是章节地址，其余是原文。
/// - 读命中刷新文件与所在目录的修改时间（LRU 依据；目录时间供孤儿判定的宽限期使用）；
/// - 写入后累计近似总大小，超过上限时在后台维护队列上按 LRU 清理（见 ChapterCachePolicy）；
/// - 孤儿目录清理由调用方给出「仍被引用的目录名」，宽限期内的目录不删。
///
/// 所有方法线程安全，可在任意线程调用；清理在私有串行队列执行，不阻塞读写方。
/// `tools/regex_cache_harness` 直接编译本文件，在临时目录里做真实文件的容量 / 孤儿测试。
final class ChapterDiskStore: @unchecked Sendable {
    let root: URL
    private let fm = FileManager.default
    private let lock = NSLock()
    /// 近似总字节数；nil = 未知（首次清理时全量扫描）
    private var approxBytes: Int64?
    private var trimScheduled = false
    private let maintenance = DispatchQueue(label: "legado.chapterCache.maintenance", qos: .utility)
    /// 上限（字节）；nil = 不限制。每次判断时读取，设置页修改立即生效
    private let capProvider: () -> Int64?

    init(root: URL, capProvider: @escaping () -> Int64?) {
        self.root = root
        self.capProvider = capProvider
    }

    // MARK: - 路径

    func directory(_ dirKey: String) -> URL {
        root.appendingPathComponent(dirKey, isDirectory: true)
    }

    func fileURL(_ dirKey: String, index: Int) -> URL {
        directory(dirKey).appendingPathComponent("\(index).txt")
    }

    /// 首行存地址：去掉换行，避免与正文分隔冲突
    static func header(for url: String) -> String {
        url.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
    }

    // MARK: - 读写

    /// 读取原文；无缓存 / 地址不符 / 内容为空时返回 nil。命中时刷新访问时间（LRU）。
    func read(_ dirKey: String, index: Int, url: String) -> String? {
        guard index >= 0 else { return nil }
        let file = fileURL(dirKey, index: index)
        guard let data = try? Data(contentsOf: file),
              let content = String(data: data, encoding: .utf8),
              let newline = content.firstIndex(of: "\n") else { return nil }
        let storedURL = String(content[..<newline])
        guard storedURL == Self.header(for: url) else { return nil }
        let text = String(content[content.index(after: newline)...])
        guard !text.isEmpty else { return nil }
        touch(file)
        touch(directory(dirKey))
        return text
    }

    /// 写入原文（空串不写）。写失败静默忽略：缓存只是加速。
    func write(_ dirKey: String, index: Int, url: String, text: String) {
        guard index >= 0, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let dir = directory(dirKey)
        let file = fileURL(dirKey, index: index)
        do {
            if !fm.fileExists(atPath: dir.path) {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            let old = Self.fileSize(file)
            let payload = Data((Self.header(for: url) + "\n" + text).utf8)
            try payload.write(to: file, options: .atomic)
            // 显式写入访问时间：与读命中的 touch 用同一时钟（内核写入时间戳粒度可能更粗）
            touch(file)
            touch(dir)
            adjust(by: Int64(payload.count) - old)
        } catch {
            print("[ChapterCache] 写缓存失败：\(error.localizedDescription)")
        }
    }

    func remove(_ dirKey: String, index: Int) {
        let file = fileURL(dirKey, index: index)
        let size = Self.fileSize(file)
        if (try? fm.removeItem(at: file)) != nil { adjust(by: -size) }
    }

    func clear(_ dirKey: String) {
        let dir = directory(dirKey)
        guard fm.fileExists(atPath: dir.path) else { return }
        let size = usage(dirKey).bytes
        if (try? fm.removeItem(at: dir)) != nil { adjust(by: -size) }
    }

    func clearAll() {
        try? fm.removeItem(at: root)
        lock.lock(); approxBytes = 0; lock.unlock()
    }

    /// 一个目录的（章数, 字节数）
    func usage(_ dirKey: String) -> (chapters: Int, bytes: Int64) {
        let files = (try? fm.contentsOfDirectory(at: directory(dirKey),
                                                 includingPropertiesForKeys: [.fileSizeKey])) ?? []
        var bytes: Int64 = 0
        var count = 0
        for file in files where file.pathExtension == "txt" {
            count += 1
            bytes += Self.fileSize(file)
        }
        return (count, bytes)
    }

    /// 全部缓存的总字节数（全量扫描，顺带校准近似值）
    func totalBytes() -> Int64 {
        let total = scanFiles().reduce(Int64(0)) { $0 + $1.bytes }
        lock.lock(); approxBytes = total; lock.unlock()
        return total
    }

    // MARK: - 容量

    /// 立即按上限清理（同步；返回删除的文件路径）。设置页改小上限、启动维护时调用。
    @discardableResult
    func trimNow(capBytes: Int64? = nil) -> [String] {
        let cap = capBytes ?? capProvider()
        let files = scanFiles()
        let victims = ChapterCachePolicy.evictionPlan(files, capBytes: cap)
        var total = files.reduce(Int64(0)) { $0 + $1.bytes }
        let sizes = Dictionary(files.map { ($0.path, $0.bytes) }, uniquingKeysWith: { a, _ in a })
        for path in victims {
            if (try? fm.removeItem(atPath: path)) != nil { total -= sizes[path] ?? 0 }
        }
        // 删空的目录一并去掉（孤儿判定按目录名，空目录没有意义）
        if !victims.isEmpty {
            let dirs = Set(victims.map { ($0 as NSString).deletingLastPathComponent })
            for dir in dirs where ((try? fm.contentsOfDirectory(atPath: dir)) ?? ["x"]).isEmpty {
                try? fm.removeItem(atPath: dir)
            }
        }
        lock.lock(); approxBytes = total; lock.unlock()
        return victims
    }

    /// 后台排一次清理（合并多次请求）
    func scheduleTrim() {
        lock.lock()
        if trimScheduled { lock.unlock(); return }
        trimScheduled = true
        lock.unlock()
        maintenance.async { [weak self] in
            guard let self else { return }
            self.trimNow()
            self.lock.lock(); self.trimScheduled = false; self.lock.unlock()
        }
    }

    /// 等后台维护队列上已排的任务做完（测试 / 设置页用）
    func waitForMaintenance() {
        maintenance.sync { }
    }

    // MARK: - 孤儿

    /// 删除不再被引用、且超过宽限期未动过的目录；返回删除的目录名
    @discardableResult
    func removeOrphans(referenced: Set<String>, now: Date = Date(),
                       grace: TimeInterval = ChapterCachePolicy.orphanGrace) -> [String] {
        let dirs = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey])) ?? []
        let entries: [(name: String, modified: Date)] = dirs.compactMap { url in
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey])
            guard values?.isDirectory == true else { return nil }
            return (url.lastPathComponent, values?.contentModificationDate ?? .distantPast)
        }
        let orphans = ChapterCachePolicy.orphanDirectories(entries, referenced: referenced, now: now, grace: grace)
        for name in orphans { try? fm.removeItem(at: directory(name)) }
        if !orphans.isEmpty { lock.lock(); approxBytes = nil; lock.unlock() }
        return orphans
    }

    /// 后台：清孤儿 + 按上限清理（App 启动时调用）
    func scheduleLaunchMaintenance(referenced: Set<String>) {
        maintenance.async { [weak self] in
            guard let self else { return }
            let removed = self.removeOrphans(referenced: referenced)
            let trimmed = self.trimNow()
            if !removed.isEmpty || !trimmed.isEmpty {
                print("[ChapterCache] 启动维护：清理孤儿目录 \(removed.count) 个，按上限清理 \(trimmed.count) 章")
            }
        }
    }

    // MARK: - 内部

    private func adjust(by delta: Int64) {
        lock.lock()
        let known = approxBytes
        if let known { approxBytes = max(0, known + delta) }
        let current = approxBytes
        lock.unlock()
        guard let cap = capProvider() else { return }
        // 未知总量（首次写入）时也排一次清理：清理会全量扫描并校准
        if current == nil || (current ?? 0) > cap { scheduleTrim() }
    }

    private func touch(_ url: URL) {
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    private static func fileSize(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    private func scanFiles() -> [ChapterCachePolicy.FileInfo] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
        var result: [ChapterCachePolicy.FileInfo] = []
        for dir in dirs {
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys) else { continue }
            for file in files where file.pathExtension == "txt" {
                let v = try? file.resourceValues(forKeys: Set(keys))
                result.append(.init(path: file.path,
                                    bytes: Int64(v?.fileSize ?? 0),
                                    lastAccess: v?.contentModificationDate ?? .distantPast))
            }
        }
        return result
    }
}
