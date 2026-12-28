import Foundation

// MARK: - 本地书书名 / 作者顺序核对
//
// 公子 2026-12-28：「会说话的肘子_第一序列」这类「作者_书名」文件名被读反。
// BookMetadataParser 先按书名 / 笔名特征猜一次（tools/book_meta_harness 覆盖）；只靠「_」「-」切出
// 的文件名（orderAmbiguous）导入后再在已启用的文字书源里按两种顺序各搜一次（最多 6 个源、单源 8 秒、
// 总预算 25 秒），看搜索结果里「书名 + 作者」成立的是哪一种（BookMetadataParser.orderVerdict），
// 需要对调就静默改掉。用户在这期间手动改过书名 / 作者的不动；没有可用书源 / 离线 / 结果不明确也不动。

@MainActor
final class LocalMetaVerifier {
    static let shared = LocalMetaVerifier()

    static let maxSources = 6
    static let concurrency = 3
    static let budget: TimeInterval = 25

    private weak var bookStore: BookStore?
    private weak var sourceStore: BookSourceStore?
    private var queue: [String] = []
    private var running = false

    func attach(bookStore: BookStore, sourceStore: BookSourceStore) {
        self.bookStore = bookStore
        self.sourceStore = sourceStore
    }

    /// 导入后调用：文件名切分顺序有歧义、且书名作者仍是按文件名得出的，才排队核对
    func enqueueIfAmbiguous(_ book: Book) {
        guard book.sourceId?.isEmpty ?? true, book.format != .cbz,
              let original = book.originalFileName else { return }
        let fn = BookMetadataParser.parseFileName(original)
        guard fn.orderAmbiguous, let t = fn.title, let a = fn.author,
              book.title == t, book.author == a else { return }
        queue.append(book.id)
        pump()
    }

    private func pump() {
        guard !running, !queue.isEmpty else { return }
        running = true
        let id = queue.removeFirst()
        Task { @MainActor in
            await self.verify(bookID: id)
            self.running = false
            self.pump()
        }
    }

    private func verify(bookID: String) async {
        guard let bookStore, let sourceStore,
              NetworkPathWatcher.shared.isOnline,
              let book = bookStore.books.first(where: { $0.id == bookID }) else { return }
        let title = book.title, author = book.author
        let sources = Array(CoverSearch.eligibleSources(for: book, sources: sourceStore.sources).prefix(Self.maxSources))
        guard !sources.isEmpty else { return }

        let results = await Self.collect(sources: sources, keywords: [title, author])
        let verdict = BookMetadataParser.orderVerdict(title: title, author: author, results: results)
        guard verdict == .swap,
              let now = bookStore.books.first(where: { $0.id == bookID }),
              now.title == title, now.author == author   // 期间用户改过：以用户为准
        else { return }
        bookStore.updateMetadata(bookID: bookID, title: author, author: title)
    }

    /// 有界并发：每个书源 × 每个关键词搜一次，汇总 (书名, 作者)；总预算到点不再入队
    private struct Hit: Sendable { let name: String; let author: String }

    private static func collect(sources: [BookSource], keywords: [String]) async -> [(name: String, author: String)] {
        var jobs: [(BookSource, String)] = []
        for s in sources { for k in keywords { jobs.append((s, k)) } }
        let deadline = Date().addingTimeInterval(budget)
        var all: [Hit] = []
        JsJavaBridge.suppressWebViewUI = true
        defer { JsJavaBridge.suppressWebViewUI = false }
        await withTaskGroup(of: [Hit].self) { group in
            var it = jobs.makeIterator()
            var inFlight = 0
            func enqueue() {
                guard Date() < deadline, let job = it.next() else { return }
                inFlight += 1
                group.addTask { await searchOne(source: job.0, keyword: job.1) }
            }
            for _ in 0..<concurrency { enqueue() }
            while inFlight > 0, let got = await group.next() {
                inFlight -= 1
                all.append(contentsOf: got)
                enqueue()
            }
        }
        return all.map { (name: $0.name, author: $0.author) }
    }

    private static func searchOne(source: BookSource, keyword: String) async -> [Hit] {
        final class Once: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
        }
        let once = Once()
        let timeout = CoverSearch.perSourceTimeout
        let books: [ExploredBook] = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                let r = (try? SearchCoordinator.searchSingleSourceBlocking(
                    source: source, keyword: keyword, timeout: timeout)) ?? []
                if once.claim() { cont.resume(returning: r) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout + 2) {
                if once.claim() { cont.resume(returning: []) }
            }
        }
        return books.prefix(20).map { Hit(name: $0.name, author: $0.author) }
    }
}
