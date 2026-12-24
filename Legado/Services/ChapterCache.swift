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
/// 所有方法线程安全（只用 FileManager 的原子读写），可在任意线程调用。
final class ChapterCache: @unchecked Sendable {
    static let shared = ChapterCache()

    private let root: URL
    private let fm = FileManager.default

    init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        root = caches.appendingPathComponent("chapters", isDirectory: true)
    }

    // MARK: - 键

    /// 书的缓存键：网络书用「书源 + bookUrl」（同一本书从书架 / 搜索打开都命中同一份缓存），
    /// 否则退回 book.id。取 SHA-256 前 16 字节作为目录名。
    static func bookHash(_ book: Book) -> String {
        let raw: String
        if let url = book.bookUrl, !url.isEmpty {
            let source = BookSource.normalizedURL(book.sourceId ?? "")
            raw = source + "|" + url.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            raw = "id|" + book.id
        }
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private func directory(for book: Book) -> URL {
        root.appendingPathComponent(Self.bookHash(book), isDirectory: true)
    }

    private func fileURL(for book: Book, index: Int) -> URL {
        directory(for: book).appendingPathComponent("\(index).txt")
    }

    /// 首行存地址：去掉换行，避免与正文分隔冲突
    private static func header(for url: String) -> String {
        url.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
    }

    // MARK: - 读写

    /// 读取缓存原文；无缓存 / 地址不符 / 内容为空时返回 nil
    func read(book: Book, index: Int, url: String) -> String? {
        guard index >= 0 else { return nil }
        let file = fileURL(for: book, index: index)
        guard let data = try? Data(contentsOf: file),
              let content = String(data: data, encoding: .utf8),
              let newline = content.firstIndex(of: "\n") else { return nil }
        let storedURL = String(content[..<newline])
        guard storedURL == Self.header(for: url) else { return nil }
        let text = String(content[content.index(after: newline)...])
        return text.isEmpty ? nil : text
    }

    /// 写入原文（空串不写）。写失败静默忽略：缓存只是加速，下次重新联网即可。
    func write(book: Book, index: Int, url: String, text: String) {
        guard index >= 0, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let dir = directory(for: book)
        do {
            if !fm.fileExists(atPath: dir.path) {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            let payload = Self.header(for: url) + "\n" + text
            try Data(payload.utf8).write(to: fileURL(for: book, index: index), options: .atomic)
        } catch {
            print("[ChapterCache] 写缓存失败：\(error.localizedDescription)")
        }
    }

    /// 删除某一章的缓存
    func remove(book: Book, index: Int) {
        try? fm.removeItem(at: fileURL(for: book, index: index))
    }

    /// 清除一本书的全部章节缓存
    func clear(book: Book) {
        try? fm.removeItem(at: directory(for: book))
    }

    /// 清除所有书的章节缓存
    func clearAll() {
        try? fm.removeItem(at: root)
    }

    /// 一本书的缓存（章数, 字节数）
    func usage(book: Book) -> (chapters: Int, bytes: Int64) {
        let dir = directory(for: book)
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else {
            return (0, 0)
        }
        var bytes: Int64 = 0
        var count = 0
        for file in files where file.pathExtension == "txt" {
            count += 1
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            bytes += Int64(size)
        }
        return (count, bytes)
    }
}
