import Foundation
import CryptoKit

/// 网络章节正文的磁盘缓存（审计 #26）。
///
/// - 位置：`Caches/chapters/<bookHash>/<index>.txt`（系统空间不足时可被清理，不进 iCloud 备份）；
/// - 内容：**替换规则之前**的原文（已做 HTML 清洗与书源 ruleContent.replaceRegex），
///   用户替换规则在显示时再应用——改了替换规则，已缓存 / 已加载的章节立即按新规则生效；
/// - 文件首行记录章节地址，读取时地址不符视为未命中（目录变了、换了书源，下标对不上旧内容）；
/// - 只缓存成功且非空的正文，**从不缓存失败**（错误文本、空串、漫画、视频都不写）。
///
/// - 容量：总大小上限（默认 300 MB，我的 › 缓存管理 可改），超出按最近访问时间 LRU 清理；
/// - 书移出书架时清掉该书（含换源记录里的原书源）的缓存；启动时后台清理孤儿目录。
///
/// 所有方法线程安全（IO 见 ChapterDiskStore），可在任意线程调用。
final class ChapterCache: @unchecked Sendable {
    static let shared = ChapterCache()

    let store: ChapterDiskStore

    init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        store = ChapterDiskStore(root: caches.appendingPathComponent("chapters", isDirectory: true),
                                 capProvider: { ChapterCachePolicy.capBytes() })
    }

    // MARK: - 键

    /// 书的缓存键：网络书用「书源 + bookUrl」（同一本书从书架 / 搜索打开都命中同一份缓存），
    /// 否则退回 book.id。取 SHA-256 前 16 字节作为目录名。
    static func bookHash(_ book: Book) -> String {
        bookHash(sourceId: book.sourceId, bookUrl: book.bookUrl, id: book.id)
    }

    static func bookHash(sourceId: String?, bookUrl: String?, id: String) -> String {
        let raw: String
        if let url = bookUrl, !url.isEmpty {
            let source = BookSource.normalizedURL(sourceId ?? "")
            raw = source + "|" + url.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            raw = "id|" + id
        }
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// 一本书关联的全部缓存目录：当前书源 + 换源记录里的上一个书源（「切回原书源」时仍可离线读）
    static func referencedHashes(_ book: Book) -> [String] {
        var keys = [bookHash(book)]
        if let rec = book.sourceSwitch, let url = rec.bookUrl, !url.isEmpty {
            keys.append(bookHash(sourceId: rec.sourceId, bookUrl: url, id: book.id))
        }
        return keys
    }

    // MARK: - 读写

    /// 读取缓存原文；无缓存 / 地址不符 / 内容为空时返回 nil
    func read(book: Book, index: Int, url: String) -> String? {
        store.read(Self.bookHash(book), index: index, url: url)
    }

    /// 写入原文（空串不写）。写失败静默忽略：缓存只是加速，下次重新联网即可。
    func write(book: Book, index: Int, url: String, text: String) {
        store.write(Self.bookHash(book), index: index, url: url, text: text)
    }

    /// 删除某一章的缓存
    func remove(book: Book, index: Int) {
        store.remove(Self.bookHash(book), index: index)
    }

    /// 清除一本书当前书源的全部章节缓存
    func clear(book: Book) {
        store.clear(Self.bookHash(book))
    }

    /// 书移出书架：当前书源与换源记录里的原书源一并清除
    func clearAllSources(of book: Book) {
        for key in Self.referencedHashes(book) { store.clear(key) }
    }

    /// 清除所有书的章节缓存
    func clearAll() {
        store.clearAll()
    }

    /// 一本书的缓存（章数, 字节数）
    func usage(book: Book) -> (chapters: Int, bytes: Int64) {
        store.usage(Self.bookHash(book))
    }

    /// 全部章节缓存的字节数（全量扫描，请在后台调用）
    func totalBytes() -> Int64 {
        store.totalBytes()
    }

    /// 按当前上限立即清理（请在后台调用）
    func trimToCap() {
        store.trimNow()
    }

    /// App 启动后：后台清理孤儿目录（书架上已没有的书）并按上限清理
    func scheduleLaunchMaintenance(books: [Book]) {
        let referenced = Set(books.flatMap { Self.referencedHashes($0) })
        store.scheduleLaunchMaintenance(referenced: referenced)
    }
}
