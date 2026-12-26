import Foundation

/// 阅读页位置持久化：记录每本书的「退出时所在页」。
///
/// 存 (chapterIndex, offset)——offset 是当前页在章内的字符偏移（页面起始字符位置）。
/// 之所以存字符偏移而非页序号：字号/行距/字距变化后分页会重排，页序号失效，
/// 字符偏移仍能定位到大致相同的内容位置。重新进入时按 offset 找页，满足
/// 「下次进入回到退出前页面」而非「只回到退出前章节」。
@MainActor
final class PagePositionStore {
    static let shared = PagePositionStore()

    private struct Record: Codable {
        var chapter: Int
        var offset: Int
    }

    private var records: [String: Record] = [:]
    private let fileURL: URL
    /// 每次翻页都会 save：防抖约 1s 合并为一次后台原子写，进入后台 / 终止时落盘
    private let writer: JSONFileWriter<[String: Record]>

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        fileURL = docs.appendingPathComponent("page_position.json")
        writer = JSONFileWriter(url: fileURL, delay: 1.0)
        load()
    }

    /// 读取某本书退出时所在章的页 offset（无记录返回 nil）
    func offset(bookId: String?, chapter: Int) -> Int? {
        guard let bookId, let r = records[bookId], r.chapter == chapter else { return nil }
        return r.offset
    }

    /// 保存页位置（bookId 为空时不持久化，避免污染）
    func save(bookId: String?, chapter: Int, offset: Int) {
        guard let bookId, chapter >= 0, offset >= 0 else { return }
        if let old = records[bookId], old.chapter == chapter, old.offset == offset { return }
        records[bookId] = Record(chapter: chapter, offset: offset)
        persist()
    }

    /// 当前全部记录的原始 JSON（备份用；与 page_position.json 同格式）
    func exportJSON() -> Data? {
        try? JSONEncoder().encode(records)
    }

    /// 备份恢复：本机没有的书直接补上；本机已有的，只有当备份记录的章节就是该书（恢复后）
    /// 当前所在章、而本机记录不在这一章时才采用备份。返回采用的条数。
    @discardableResult
    func merge(rawJSON: Data, currentChapter: (String) -> Int?) -> Int {
        guard let incoming = try? JSONDecoder().decode([String: Record].self, from: rawJSON) else { return 0 }
        var taken = 0
        for (bookId, rec) in incoming {
            if let local = records[bookId] {
                guard let cur = currentChapter(bookId), rec.chapter == cur, local.chapter != cur else { continue }
            }
            records[bookId] = rec
            taken += 1
        }
        if taken > 0 { persist() }
        return taken
    }

    private func load() {
        // 整文件解码失败时先备份原文件，避免下次保存覆盖全部阅读位置
        guard let decoded = JSONFileGuard.load([String: Record].self, from: fileURL) else { return }
        records = decoded
    }

    private func persist() {
        writer.schedule(records)
    }
}
