import Foundation

/// 全本 / 区间下载 TXT（审计 #22）。
///
/// 旧实现逐章调阅读器的 ensureChapterText：整本书写进视图 @State（chapterTexts / chapters[].text），
/// 每章触发一次视图刷新，关掉下载面板后 Task 还在跑。现在：
/// - 后台 Task 逐章取正文（优先磁盘缓存，网络抓取成功后顺带写缓存），**边取边写**临时文件，
///   内存里只保留当前一章；
/// - 每章开始前检查取消（关掉面板即取消，删除半成品文件）；
/// - 进度回调节流（约 4 次/秒）；
/// - 加载失败 / 非文本（漫画、视频）的章节跳过，不写进 TXT，最后汇总报告。
enum BookDownloader {

    /// 待下载章节的快照（不含 UIImage 等非 Sendable 内容）
    struct Item: Sendable {
        let index: Int
        let title: String
        /// 已在内存中的显示文本（本地书 / 已加载的网络章）；nil 时按 url 抓取
        let text: String?
        let url: String?
        let altUrls: [String]
        let nextUrl: String?
        let isImagePage: Bool
    }

    struct Outcome {
        /// 写出的文件（一章都没写成功或已取消时为 nil）
        let fileURL: URL?
        let written: Int
        /// 跳过的章节名
        let failed: [String]
        let cancelled: Bool
    }

    /// - Parameters:
    ///   - loader: 网络书的章节加载器（本地书传 nil）
    ///   - progress: (已处理, 总数)，节流后回调（任意线程）
    static func run(bookTitle: String, author: String, fileName: String,
                    items: [Item], loader: ChapterLoader?,
                    progress: @escaping @Sendable (Int, Int) -> Void) async -> Outcome {
        let fm = FileManager.default
        var clean = fileName.filter { !$0.isWhitespace && $0 != "/" && $0 != ":" && $0 != "\\" }
        if clean.count > 60 { clean = String(clean.prefix(60)) }
        let base = clean.isEmpty ? "book" : clean
        var target = fm.temporaryDirectory.appendingPathComponent("\(base)_\(UUID().uuidString.prefix(6)).txt")
        if !fm.createFile(atPath: target.path, contents: nil),
           let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            // 临时目录不可写时退到 Documents
            target = docs.appendingPathComponent(target.lastPathComponent)
            _ = fm.createFile(atPath: target.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: target) else {
            return Outcome(fileURL: nil, written: 0, failed: items.map { $0.title }, cancelled: false)
        }

        func append(_ string: String) -> Bool {
            do {
                try handle.write(contentsOf: Data(string.utf8))
                return true
            } catch {
                return false
            }
        }

        var header = bookTitle.isEmpty ? "未命名" : bookTitle
        if !author.isEmpty, author != "未知" { header += "\n作者：\(author)" }
        header += "\n\n"
        _ = append(header)

        let total = items.count
        var done = 0
        var written = 0
        var failed: [String] = []
        var lastReport = Date.distantPast
        var cancelled = false

        for item in items {
            if Task.isCancelled { cancelled = true; break }
            var body: String? = nil
            if let text = item.text {
                body = text
            } else if item.isImagePage {
                body = ""   // 扫描页：只写章名（与旧导出一致）
            } else if let url = item.url, !url.isEmpty, let loader {
                let result = await loader.loadContent(index: item.index, title: item.title, url: url,
                                                      altUrls: item.altUrls, nextChapterUrl: item.nextUrl)
                if case .text(let text) = result { body = text }
            } else if item.url == nil || item.url?.isEmpty == true {
                body = ""
            }
            if Task.isCancelled { cancelled = true; break }
            if let body {
                let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
                var block = title.isEmpty ? "" : "\(title)\n\n"
                block += body
                block += "\n\n"
                if append(block) { written += 1 } else { failed.append(item.title) }
            } else {
                failed.append(item.title)
            }
            done += 1
            let now = Date()
            if now.timeIntervalSince(lastReport) >= 0.25 || done == total {
                lastReport = now
                progress(done, total)
            }
        }
        try? handle.close()

        if cancelled || written == 0 {
            try? fm.removeItem(at: target)
            return Outcome(fileURL: nil, written: written, failed: failed, cancelled: cancelled)
        }
        return Outcome(fileURL: target, written: written, failed: failed, cancelled: false)
    }
}
