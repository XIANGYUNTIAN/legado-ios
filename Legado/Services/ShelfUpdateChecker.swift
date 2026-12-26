import Foundation

/// 书架下拉「检查更新」：对规则书（网络书）重新拉目录，比对章节数 / 最新章，标记有更新的书。
///
/// - 并发受限（滑动窗口，默认 4 路），单本超时 25s，不拖垮正在阅读的网络；
/// - 只检查书源仍存在的书；本地书 / 书源已删除的跳过；
/// - 目录解析走 ChapterLoader（后台串行引擎队列，不占主线程）；
/// - 结果在主线程写回 BookStore（ShelfUpdateRule 判定新章节数）。
@MainActor
enum ShelfUpdateChecker {
    nonisolated static let maxConcurrent = 4
    nonisolated static let perBookTimeout: TimeInterval = 25

    struct Summary {
        var checked = 0
        var updatedBooks = 0
        var newChapters = 0
        var failed = 0
        var skipped = 0

        var message: String {
            if checked == 0 && failed == 0 {
                return skipped > 0 ? "没有可检查的网络书（\(skipped) 本书源已不存在）" : "没有可检查的网络书"
            }
            var parts: [String] = []
            if updatedBooks > 0 {
                parts.append("\(updatedBooks) 本有更新（共 \(newChapters) 章）")
            } else {
                parts.append("已检查 \(checked) 本，暂无更新")
            }
            if failed > 0 { parts.append("\(failed) 本检查失败") }
            return parts.joined(separator: "，")
        }
    }

    private struct Outcome {
        let bookID: String
        let total: Int?
        let latest: String?
    }

    static func check(books: [Book], sources: [BookSource], bookStore: BookStore) async -> Summary {
        var summary = Summary()
        var byURL: [String: BookSource] = [:]
        for s in sources { byURL[BookSource.normalizedURL(s.bookSourceUrl)] = s }

        var jobs: [(Book, BookSource)] = []
        for book in books where book.supportsRuleReading {
            guard let sid = book.sourceId, let source = byURL[BookSource.normalizedURL(sid)] else {
                summary.skipped += 1
                continue
            }
            // 音频源的「目录」是曲目，意义不大且可能很慢；其余（文本 / 漫画 / 视频）都查
            if source.bookSourceType == .audio { continue }
            jobs.append((book, source))
        }
        guard !jobs.isEmpty else { return summary }
        // 后台检查不弹 WebView（startBrowserAwait 类书源直接失败计入 failed）
        JsJavaBridge.suppressWebViewUI = true
        defer { JsJavaBridge.suppressWebViewUI = false }

        let limit = min(Self.maxConcurrent, jobs.count)
        let store = bookStore
        await withTaskGroup(of: Outcome.self) { group in
            var next = 0
            func enqueue() {
                guard next < jobs.count else { return }
                let (book, source) = jobs[next]
                next += 1
                group.addTask {
                    await Self.fetch(book: book, source: source)
                }
            }
            for _ in 0..<limit { enqueue() }
            while let outcome = await group.next() {
                if let total = outcome.total {
                    summary.checked += 1
                    let added = await MainActor.run {
                        store.applyUpdateCheck(bookID: outcome.bookID, total: total,
                                               latestTitle: outcome.latest)
                    }
                    if added > 0 {
                        summary.updatedBooks += 1
                        summary.newChapters += added
                    }
                } else {
                    summary.failed += 1
                }
                enqueue()
            }
        }
        return summary
    }

    /// 单本：拉目录，取章节数（不含卷标题）与最后一个非卷章节标题
    private nonisolated static func fetch(book: Book, source: BookSource) async -> Outcome {
        do {
            let toc = try await SourceSwitchService.race(timeout: perBookTimeout) {
                try await ChapterLoader(book: book, source: source).loadToc()
            }
            let chapters = toc.filter { !$0.isVolume }
            guard !chapters.isEmpty else { return Outcome(bookID: book.id, total: nil, latest: nil) }
            return Outcome(bookID: book.id, total: toc.count, latest: chapters.last?.title)
        } catch {
            return Outcome(bookID: book.id, total: nil, latest: nil)
        }
    }
}
