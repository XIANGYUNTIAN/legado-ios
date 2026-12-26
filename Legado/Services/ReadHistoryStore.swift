import Foundation

/// 阅读记录（legado「阅读记录」）：每本书一条，记最近阅读时间、读到哪一章、累计打开次数。
/// 书被移出书架后记录仍保留（可在「我的 › 阅读记录」里单条删除或清空）。
/// 存 Documents/read_history.json。
struct ReadHistoryEntry: Identifiable, Codable, Equatable {
    var bookId: String
    var title: String
    var author: String
    var originName: String?
    var chapterTitle: String?
    var chapterIndex: Int
    var totalChapters: Int?
    var lastReadAt: Date
    var firstReadAt: Date
    /// 打开 / 翻章次数（粗略的阅读活跃度）
    var readCount: Int

    var id: String { bookId }

    enum CodingKeys: String, CodingKey {
        case bookId, title, author, originName, chapterTitle, chapterIndex
        case totalChapters, lastReadAt, firstReadAt, readCount
    }

    init(bookId: String, title: String, author: String, originName: String?, chapterTitle: String?,
         chapterIndex: Int, totalChapters: Int?, lastReadAt: Date, firstReadAt: Date, readCount: Int) {
        self.bookId = bookId
        self.title = title
        self.author = author
        self.originName = originName
        self.chapterTitle = chapterTitle
        self.chapterIndex = chapterIndex
        self.totalChapters = totalChapters
        self.lastReadAt = lastReadAt
        self.firstReadAt = firstReadAt
        self.readCount = readCount
    }

    /// 宽松解码：以后加字段不丢记录
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bookId = (try? c.decodeIfPresent(String.self, forKey: .bookId)) ?? UUID().uuidString
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
        author = (try? c.decodeIfPresent(String.self, forKey: .author)) ?? ""
        originName = try? c.decodeIfPresent(String.self, forKey: .originName)
        chapterTitle = try? c.decodeIfPresent(String.self, forKey: .chapterTitle)
        chapterIndex = (try? c.decodeIfPresent(Int.self, forKey: .chapterIndex)) ?? 0
        totalChapters = try? c.decodeIfPresent(Int.self, forKey: .totalChapters)
        let last = (try? c.decodeIfPresent(Date.self, forKey: .lastReadAt)) ?? Date()
        lastReadAt = last
        firstReadAt = (try? c.decodeIfPresent(Date.self, forKey: .firstReadAt)) ?? last
        readCount = (try? c.decodeIfPresent(Int.self, forKey: .readCount)) ?? 1
    }
}

@MainActor
final class ReadHistoryStore: ObservableObject {
    static let shared = ReadHistoryStore()

    /// 最近阅读在前
    @Published private(set) var entries: [ReadHistoryEntry] = []

    /// 上限：超过时丢掉最久未读的
    static let maxEntries = 500

    private let fileURL: URL
    private let writer: JSONFileWriter<[ReadHistoryEntry]>

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        fileURL = docs.appendingPathComponent("read_history.json")
        writer = JSONFileWriter(url: fileURL, delay: 1.0)
        if let decoded = JSONFileGuard.load([ReadHistoryEntry].self, from: fileURL) {
            entries = decoded.sorted { $0.lastReadAt > $1.lastReadAt }
        }
    }

    /// 打开书 / 翻到新章时调用
    func record(_ book: Book) {
        let now = Date()
        var entry: ReadHistoryEntry
        if let i = entries.firstIndex(where: { $0.bookId == book.id }) {
            entry = entries.remove(at: i)
            entry.readCount += 1
        } else {
            entry = ReadHistoryEntry(bookId: book.id, title: book.displayTitle, author: book.author,
                                     originName: book.originName, chapterTitle: nil, chapterIndex: 0,
                                     totalChapters: nil, lastReadAt: now, firstReadAt: now, readCount: 1)
        }
        entry.title = book.displayTitle
        entry.author = book.author
        entry.originName = book.originName
        entry.chapterIndex = book.lastChapterIndex
        entry.chapterTitle = book.lastChapterTitle ?? entry.chapterTitle
        entry.totalChapters = book.totalChapterCount ?? entry.totalChapters
        entry.lastReadAt = now
        entries.insert(entry, at: 0)
        if entries.count > Self.maxEntries { entries.removeLast(entries.count - Self.maxEntries) }
        writer.schedule(entries)
    }

    func delete(ids: [String]) {
        let set = Set(ids)
        entries.removeAll { set.contains($0.bookId) }
        writer.scheduleImmediate(entries)
    }

    func clear() {
        entries = []
        writer.scheduleImmediate(entries)
    }

    /// 备份恢复：同一本书取较新的那条
    func restore(_ incoming: [ReadHistoryEntry]) -> Int {
        var byId: [String: ReadHistoryEntry] = [:]
        for e in entries { byId[e.bookId] = e }
        var changed = 0
        for e in incoming {
            if let cur = byId[e.bookId], cur.lastReadAt >= e.lastReadAt { continue }
            byId[e.bookId] = e
            changed += 1
        }
        entries = Array(byId.values.sorted { $0.lastReadAt > $1.lastReadAt }.prefix(Self.maxEntries))
        writer.scheduleImmediate(entries)
        return changed
    }

    /// 最近 n 天读过的书数
    func booksRead(inLastDays days: Int) -> Int {
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        return entries.filter { $0.lastReadAt >= cutoff }.count
    }
}
