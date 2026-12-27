import Foundation

/// 章节磁盘缓存的容量 / 清理策略（纯逻辑，无 IO、无 UIKit）。
///
/// ChapterCache 负责扫描目录、删除文件；这里只回答「删哪些」：
/// - `evictionPlan`：总大小超过上限时，按最近访问时间（读命中会刷新文件修改时间）从旧到新删，
///   删到上限的 `targetRatio`（默认 90%）以下，避免每写一章就触发一次清理；
/// - `orphanDirectories`：书架上已不存在的书留下的目录（宽限期内的不删——
///   从搜索直接打开、未加入书架的书也会写缓存，刚写的不能当孤儿立即删掉）。
///
/// `tools/regex_cache_harness` 直接编译本文件做逻辑测试。
enum ChapterCachePolicy {
    /// 设置项：章节缓存上限（MB）。0 = 不限制
    static let capKey = "chapterCache.capMB"
    static let defaultCapMB = 300
    static let capOptionsMB = [100, 300, 500, 1000, 0]

    /// 孤儿目录宽限期：最近 3 天内写过 / 读过的不删
    static let orphanGrace: TimeInterval = 3 * 24 * 3600

    struct FileInfo: Equatable {
        let path: String
        let bytes: Int64
        let lastAccess: Date
    }

    /// 读取用户设置的上限（字节）；nil = 不限制
    static func capBytes(defaults: UserDefaults = .standard) -> Int64? {
        let mb: Int
        if defaults.object(forKey: capKey) == nil {
            mb = defaultCapMB
        } else {
            mb = defaults.integer(forKey: capKey)
        }
        return capBytes(megabytes: mb)
    }

    static func capBytes(megabytes mb: Int) -> Int64? {
        mb > 0 ? Int64(mb) * 1024 * 1024 : nil
    }

    static func label(megabytes mb: Int) -> String {
        if mb <= 0 { return "不限制" }
        return mb >= 1000 ? "\(mb / 1000) GB" : "\(mb) MB"
    }

    /// 超过上限时应删除的文件（最久未访问的先删）。未超上限返回空数组。
    /// - Parameters:
    ///   - capBytes: 上限；nil 或 <= 0 表示不限制
    ///   - targetRatio: 删到上限的多少比例以下（0.5...1.0）
    ///   - protected: 不允许删除的路径（如正在写入的章节）
    static func evictionPlan(_ files: [FileInfo], capBytes: Int64?,
                             targetRatio: Double = 0.9,
                             protected: Set<String> = []) -> [String] {
        guard let cap = capBytes, cap > 0 else { return [] }
        var total = files.reduce(Int64(0)) { $0 + max(0, $1.bytes) }
        guard total > cap else { return [] }
        let ratio = min(1.0, max(0.5, targetRatio))
        let target = Int64(Double(cap) * ratio)
        let ordered = files.sorted {
            if $0.lastAccess != $1.lastAccess { return $0.lastAccess < $1.lastAccess }
            return $0.path < $1.path
        }
        var victims: [String] = []
        for file in ordered {
            if total <= target { break }
            if protected.contains(file.path) { continue }
            victims.append(file.path)
            total -= max(0, file.bytes)
        }
        return victims
    }

    /// 书架上已不存在的书的缓存目录名（超过宽限期未动过的才算孤儿）
    static func orphanDirectories(_ dirs: [(name: String, modified: Date)],
                                  referenced: Set<String>,
                                  now: Date = Date(),
                                  grace: TimeInterval = orphanGrace) -> [String] {
        dirs.filter { dir in
            !referenced.contains(dir.name) && now.timeIntervalSince(dir.modified) > grace
        }
        .map(\.name)
        .sorted()
    }
}
