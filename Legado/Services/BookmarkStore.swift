import Foundation
import Combine

/// 书签：某本书某章正文里的一个位置（正文 UTF-16 偏移，不含阅读器注入的标题头）。
struct Bookmark: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var bookId: String
    var chapterIndex: Int
    /// 加书签时的章节名：换源 / 目录变动后据此找回同一章
    var chapterTitle: String
    /// 正文内偏移（UTF-16）
    var offset: Int
    /// 书签处的一小段正文（列表显示）
    var excerpt: String
    var createdAt: Date = Date()
}

/// 书签持久化（Documents/bookmarks.json，按书 id 分组）。
///
/// 书签只跟书 id 走：换源后书 id 不变，书签保留；跳转时先按章节名确认章，再退回章下标。
@MainActor
final class BookmarkStore: ObservableObject {
    static let shared = BookmarkStore()

    @Published private(set) var byBook: [String: [Bookmark]] = [:]

    private let fileURL: URL
    private let writer: JSONFileWriter<[String: [Bookmark]]>

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        fileURL = docs.appendingPathComponent("bookmarks.json")
        writer = JSONFileWriter(url: fileURL, delay: 0.3)
        if let decoded = JSONFileGuard.load([String: [Bookmark]].self, from: fileURL) {
            byBook = decoded
        }
    }

    /// 某本书的书签：按章、章内位置排序
    func bookmarks(for bookId: String) -> [Bookmark] {
        (byBook[bookId] ?? []).sorted {
            ($0.chapterIndex, $0.offset) < ($1.chapterIndex, $1.offset)
        }
    }

    /// 添加书签；同章同位置（±20 字内）已有书签时不重复添加，返回已有的那条
    @discardableResult
    func add(bookId: String, chapterIndex: Int, chapterTitle: String, offset: Int, excerpt: String) -> Bookmark {
        var list = byBook[bookId] ?? []
        if let existing = list.first(where: { $0.chapterIndex == chapterIndex && abs($0.offset - offset) <= 20 }) {
            return existing
        }
        let mark = Bookmark(bookId: bookId, chapterIndex: chapterIndex, chapterTitle: chapterTitle,
                            offset: max(0, offset), excerpt: excerpt)
        list.append(mark)
        byBook[bookId] = list
        writer.scheduleImmediate(byBook)
        return mark
    }

    func remove(_ mark: Bookmark) {
        guard var list = byBook[mark.bookId] else { return }
        list.removeAll { $0.id == mark.id }
        byBook[mark.bookId] = list.isEmpty ? nil : list
        writer.scheduleImmediate(byBook)
    }

    /// 书签对应的当前章下标：章下标处章名一致直接用；否则按章名找；都找不到时钳到目录范围
    static func resolveChapter(_ mark: Bookmark, titles: [String]) -> Int? {
        guard !titles.isEmpty else { return nil }
        if titles.indices.contains(mark.chapterIndex), titles[mark.chapterIndex] == mark.chapterTitle {
            return mark.chapterIndex
        }
        if !mark.chapterTitle.isEmpty, let i = titles.firstIndex(of: mark.chapterTitle) {
            return i
        }
        return min(max(mark.chapterIndex, 0), titles.count - 1)
    }
}
