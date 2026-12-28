import Foundation
import CoreFoundation
import UIKit

/// 书籍导入/下载时的错误，便于在界面给出可读提示
enum BookImportError: LocalizedError {
    case invalidURL
    case invalidFormat(String)
    case badStatus(Int)
    case emptyContent
    case encodingFailed
    case downloadFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "链接格式不正确（需 http(s) 链接）"
        case .invalidFormat(let ext): return "不支持的格式：.\(ext)（支持 TXT / EPUB / PDF / DOCX / MOBI / AZW3 / DOC / CBZ）"
        case .badStatus(let code): return "服务器返回 HTTP \(code)"
        case .emptyContent: return "文件内容为空"
        case .encodingFailed: return "文本解码失败（非 UTF-8 / GB18030）"
        case .downloadFailed(let msg): return "下载失败：\(msg)"
        }
    }
}

/// 书架本地存储：Documents/Books 存放实体文件，Documents/bookshelf.json 记录清单
@MainActor
final class BookStore: ObservableObject {
    @Published private(set) var books: [Book] = []

    private let documentsDir: URL
    private let booksDir: URL
    private let fileURL: URL
    /// 书架 JSON 写入器：后台编码 + 原子写；阅读进度这类高频改动约 1s 合并一次，
    /// App 进入后台 / 终止时自动落盘
    private let writer: JSONFileWriter<[Book]>

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        documentsDir = docs
        booksDir = docs.appendingPathComponent("Books", isDirectory: true)
        fileURL = docs.appendingPathComponent("bookshelf.json")
        writer = JSONFileWriter(url: fileURL, delay: 1.0)
        try? FileManager.default.createDirectory(at: booksDir, withIntermediateDirectories: true)
        load()
        migrateLocalMetadataIfNeeded()
    }

    private func load() {
        // 整文件解码失败时先备份原文件（.corrupt-<时间戳>.bak），避免下次保存清空书架
        guard let arr = JSONFileGuard.load([Book].self, from: fileURL) else { return }
        books = arr
    }

    /// 结构性改动（增删书）：立即排队后台写入
    private func persist() {
        writer.scheduleImmediate(books)
    }

    /// 高频改动（阅读进度、封面地址）：防抖约 1s 合并写入
    private func persistDebounced() {
        writer.schedule(books)
    }

    /// 由相对路径还原完整文件 URL
    func fileURL(for book: Book) -> URL? {
        guard let rel = book.fileRelativePath else { return nil }
        return documentsDir.appendingPathComponent(rel)
    }

    // MARK: - 导入入口

    /// 从系统文件选择器选中的本地文件导入（TXT / EPUB）
    func importLocalFile(at url: URL) async throws -> Book {
        let secured = url.startAccessingSecurityScopedResource()
        defer { if secured { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        return try importBookData(
            data,
            suggestedName: url.deletingPathExtension().lastPathComponent,
            ext: url.pathExtension.lowercased(),
            remoteURL: nil,
            originalFileName: url.lastPathComponent
        )
    }

    /// 由调用方提供文件数据直接入库（如 .fileImporter 回调内已同步读取的数据）。
    /// 与 importLocalFile 的区别：安全作用域 URL 只在选择器回调期间有效，
    /// 旧实现把 URL 带进异步任务再读文件，作用域已失效导致读取失败。
    /// - originalFileName: 原始文件名（含扩展名，如「《斗破苍穹》作者：天蚕土豆.txt」）；不传时用 suggestedName.ext
    func importBook(data: Data, suggestedName: String, ext: String, originalFileName: String? = nil) async throws -> Book {
        try importBookData(
            data,
            suggestedName: suggestedName,
            ext: ext,
            remoteURL: nil,
            originalFileName: originalFileName
        )
    }

    /// 导入本地漫画包（.cbz / 含图片的 .zip）。
    /// 与 importBookData 不同：不把整个文件读进内存——直接拷贝文件，再用 ZIPFoundation
    /// 只读中央目录校验（加密 / 损坏 / 无图片会给出明确错误并删掉拷贝）。
    /// - removeSource: 来源是系统交给我们的临时拷贝（Open In 的 Inbox）时，导入后删掉。
    func importComicArchive(at source: URL, suggestedName: String? = nil, removeSource: Bool = false) async throws -> Book {
        let secured = source.startAccessingSecurityScopedResource()
        defer { if secured { source.stopAccessingSecurityScopedResource() } }

        let baseName = (suggestedName?.isEmpty == false ? suggestedName! : source.deletingPathExtension().lastPathComponent)
        let fileMeta = BookMetadataParser.parseFileName(source.lastPathComponent)
        let displayBase: String = fileMeta.title ?? BookMetadataParser.cleanTitle(baseName)
        let safeName = Self.safeFileStem(displayBase)
        let fileName = "\(safeName.isEmpty ? "comic" : safeName)_\(String(UUID().uuidString.prefix(8))).cbz"
        let dest = booksDir.appendingPathComponent(fileName)
        try FileManager.default.copyItem(at: source, to: dest)
        if removeSource { try? FileManager.default.removeItem(at: source) }

        let info: (chapters: [ComicChapterGroup], metadata: ComicArchiveMetadata, cover: UIImage?)
        do {
            info = try await ComicArchiveStore.shared.inspect(url: dest, fallbackTitle: displayBase)
        } catch {
            try? FileManager.default.removeItem(at: dest)
            throw error
        }

        let size = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.int64Value
        var metaTitle: String? = nil
        for candidate in [info.metadata.series, info.metadata.title] {
            guard let raw = candidate else { continue }
            let cleaned: String = BookMetadataParser.cleanTitle(raw)
            if !BookMetadataParser.isUnusableTitle(cleaned) { metaTitle = cleaned; break }
        }
        let fallbackTitle: String = BookMetadataParser.isUnusableTitle(displayBase) ? "未命名漫画" : displayBase
        let metaAuthor = BookMetadataParser.plausibleAuthor(info.metadata.author)
        var book = Book(
            id: UUID().uuidString,
            title: metaTitle ?? fallbackTitle,
            author: metaAuthor ?? fileMeta.author ?? "未知",
            format: .cbz,
            fileRelativePath: "Books/\(fileName)",
            remoteURL: nil,
            addedAt: Date(),
            fileSize: size
        )
        book.totalChapterCount = info.chapters.count
        book.originalFileName = source.lastPathComponent
        if let cover = info.cover { CoverService.shared.setCover(cover, for: book.id) }
        books.append(book)
        persist()
        return book
    }

    /// 是否按漫画包导入：.cbz 一律是；.zip 只有里面有图片才是（否则仍走旧的 EPUB/DOCX 嗅探）
    nonisolated static func shouldImportAsComic(_ url: URL) -> Bool {
        switch url.pathExtension.lowercased() {
        case "cbz": return true
        case "zip": return ComicArchive.looksLikeComicArchive(url: url)
        default: return false
        }
    }

    /// 从远程书籍链接下载并导入（解析、下载、入库）
    func importRemoteBook(from link: String) async throws -> Book {
        let trimmed = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw BookImportError.invalidURL
        }

        let data: Data
        let http: HTTPURLResponse
        do {
            (data, http) = try await NetworkService.shared.fetchDataWithResponse(
                from: url,
                timeout: 30
            )
        } catch let error as NetworkError {
            switch error {
            case .timeout:
                throw BookImportError.downloadFailed("请求超时，请检查网络或链接")
            case .badStatus(let code):
                throw BookImportError.badStatus(code)
            default:
                throw BookImportError.downloadFailed(error.localizedDescription)
            }
        } catch {
            throw BookImportError.downloadFailed(error.localizedDescription)
        }

        let ext = inferExtension(url: url, response: http)
        let rawName = Self.remoteFileName(response: http) ?? (url.pathComponents.last?.removingPercentEncoding ?? "remote")
        let name = (rawName as NSString).deletingPathExtension
        return try importBookData(data, suggestedName: name, ext: ext, remoteURL: trimmed, originalFileName: rawName)
    }

    // MARK: - 内部

    private func inferExtension(url: URL, response: URLResponse) -> String {
        if let mime = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type")?.lowercased() {
            if mime.contains("epub") { return "epub" }
            if mime.contains("pdf") { return "pdf" }
            if mime.contains("docx") || mime.contains("wordprocessingml") { return "docx" }
            if mime.contains("mobipocket") || mime.contains("x-mobipocket") { return "mobi" }
            if mime.contains("text") { return "txt" }
        }
        let ext = url.pathExtension.lowercased()
        if ["txt", "epub", "pdf", "docx", "mobi", "azw3", "doc"].contains(ext) { return ext }
        return "txt"
    }

    /// 统一校验 + 落盘 + 写清单
    private func importBookData(_ data: Data, suggestedName: String, ext: String, remoteURL: String?,
                                originalFileName: String? = nil) throws -> Book {
        guard !data.isEmpty else { throw BookImportError.emptyContent }

        // 扩展名无法识别（无扩展名 / 云盘文件 UTI 异常）时按内容嗅探：
        // %PDF → PDF；PK 魔数 → EPUB / DOCX（进一步区分）；BOOK（PalmDB）→ MOBI；
        // 可解码为文本且无 NUL → TXT。
        let known = ["txt", "epub", "pdf", "docx", "mobi", "azw3", "doc"]
        var lower = ext.lowercased()
        if !known.contains(lower) {
            if Self.isPdfData(data) {
                lower = "pdf"
            } else if Self.isZipData(data) {
                lower = Self.zipLikelyDocx(data) ? "docx" : "epub"
            } else if Self.isMobiData(data) {
                lower = "mobi"
            } else if Self.looksLikeText(data) {
                lower = "txt"
            } else {
                throw BookImportError.invalidFormat(ext.isEmpty ? "未知" : ext)
            }
        }

        // 按格式做基本可解析性校验（深入解压/抽取在 LocalBookReader 完成）
        switch lower {
        case "txt":
            let decoded = String(data: data, encoding: .utf8)
                ?? {
                    let gb = CFStringConvertEncodingToNSStringEncoding(
                        CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
                    )
                    return String(data: data, encoding: String.Encoding(rawValue: gb))
                }()
            if decoded == nil { throw BookImportError.encodingFailed }
        case "pdf":
            guard Self.isPdfData(data) else { throw BookImportError.invalidFormat("pdf") }
        case "epub", "docx":
            guard Self.isZipData(data) else { throw BookImportError.invalidFormat(lower) }
        case "mobi", "azw3":
            guard Self.isMobiData(data) else { throw BookImportError.invalidFormat(lower) }
        case "doc":
            break  // 二进制 OLE2，导入时放行，阅读时给出「另存为 docx/txt」提示
        default:
            break
        }

        // 原始文件名（保留在记录里）；书名 / 作者从文件名 + 内容解析（去注记、拆作者）
        let original: String = {
            if let o = originalFileName?.trimmingCharacters(in: .whitespacesAndNewlines), !o.isEmpty { return o }
            return ext.isEmpty ? suggestedName : "\(suggestedName).\(ext)"
        }()
        let format = BookFormat(rawValue: lower) ?? .txt
        let fileMeta = BookMetadataParser.parseFileName(original)
        let stem = Self.safeFileStem(fileMeta.title ?? "")
        let fileName = "\(stem.isEmpty ? "book" : stem)_\(String(UUID().uuidString.prefix(8))).\(lower)"
        let dest = booksDir.appendingPathComponent(fileName)
        try data.write(to: dest, options: .atomic)

        let meta = BookMetadataReader.read(fileURL: dest, format: format, fileName: original)
        var book = Book(
            id: UUID().uuidString,
            title: meta.title,
            author: meta.author ?? "未知",
            format: format,
            fileRelativePath: "Books/\(fileName)",
            remoteURL: remoteURL,
            addedAt: Date(),
            fileSize: Int64(data.count)
        )
        book.originalFileName = original
        books.append(book)
        persist()
        // 「作者_书名」等只靠分隔符切出的文件名：后台用书源搜索结果核对顺序，读反了静默改正
        LocalMetaVerifier.shared.enqueueIfAmbiguous(book)
        return book
    }

    func delete(at offsets: IndexSet) {
        for index in offsets {
            let book = books[index]
            if let rel = book.fileRelativePath {
                try? FileManager.default.removeItem(at: documentsDir.appendingPathComponent(rel))
            }
        }
        for index in offsets { CoverService.shared.removeCover(for: books[index].id) }
        let removed = offsets.map { books[$0] }
        books.remove(atOffsets: offsets)
        persist()
        clearChapterCache(of: removed)
    }

    /// 批量删除：按 book.id 集合删除，并一并清理本地实体文件（书架视图勾选删除用）
    func delete(ids: [String]) {
        guard !ids.isEmpty else { return }
        let set = Set(ids)
        for book in books where set.contains(book.id) {
            if let rel = book.fileRelativePath {
                try? FileManager.default.removeItem(at: documentsDir.appendingPathComponent(rel))
            }
        }
        for id in set { CoverService.shared.removeCover(for: id) }
        let removed = books.filter { set.contains($0.id) }
        books.removeAll { set.contains($0.id) }
        persist()
        clearChapterCache(of: removed)
    }

    /// 移出书架 / 换源后不再被引用的章节磁盘缓存：后台清掉（当前书源 + 换源记录里的原书源）。
    /// 书架上仍有书指向同一书源 + bookUrl（重复加入、或换源后仍可「切回」的原书源）时保留那份缓存。
    /// 换源只会丢掉「上上个」书源的缓存：上一个书源记在换源记录里，切回时仍可离线读。
    private func clearChapterCache(of removed: [Book]) {
        guard !removed.isEmpty else { return }
        let stillUsed = Set(books.flatMap { ChapterCache.referencedHashes($0) })
        let doomed = Set(removed.flatMap { ChapterCache.referencedHashes($0) }).subtracting(stillUsed)
        guard !doomed.isEmpty else { return }
        Task.detached(priority: .utility) {
            for key in doomed { ChapterCache.shared.store.clear(key) }
        }
    }

    /// ZIP / EPUB / DOCX 魔数判定（PK\x03\x04）
    private static func isZipData(_ data: Data) -> Bool {
        data.count >= 4 && data[0] == 0x50 && data[1] == 0x4B && data[2] == 0x03 && data[3] == 0x04
    }

    /// PDF 魔数判定（%PDF-）
    private static func isPdfData(_ data: Data) -> Bool {
        data.count >= 5 && data[0] == 0x25 && data[1] == 0x50 && data[2] == 0x44 && data[3] == 0x46 && data[4] == 0x2D
    }

    /// PalmDB 魔数判定（偏移 60..64 为 "BOOK"，MOBI/AZW3 通用）
    private static func isMobiData(_ data: Data) -> Bool {
        data.count >= 64 && String(bytes: data[60..<64], encoding: .ascii) == "BOOK"
    }

    /// ZIP 容器内若含 word/document.xml → 判定为 DOCX（否则按 EPUB 处理）
    private static func zipLikelyDocx(_ data: Data) -> Bool {
        let probe = data.prefix(min(data.count, 2_000_000))
        guard let marker = "word/document.xml".data(using: .utf8) else { return false }
        return probe.range(of: marker) != nil
    }

    /// 文本嗅探：抽样前 4KB，含 NUL 字节视为二进制；UTF-8 / GB18030 可解码视为文本
    private static func looksLikeText(_ data: Data) -> Bool {
        let sample = data.prefix(4096)
        if sample.contains(0) { return false }
        if String(data: sample, encoding: .utf8) != nil { return true }
        let gb = CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        )
        return String(data: sample, encoding: String.Encoding(rawValue: gb)) != nil
    }

    /// 添加规则阅读书籍（保留 sourceId + bookUrl，不落本地文件）
    func addBook(_ book: Book) {
        books.append(book)
        persist()
    }

    /// 持久化阅读进度（章节下标 + 时间），供阅读器跨会话恢复。
    /// chapterTitle / totalChapters 供换源时按章节名对齐进度（可不传，保持原值）。
    func updateProgress(bookID: String, chapterIndex: Int,
                        chapterTitle: String? = nil, totalChapters: Int? = nil,
                        latestChapterTitle: String? = nil) {
        guard let i = books.firstIndex(where: { $0.id == bookID }) else { return }
        var changed = false
        if books[i].lastChapterIndex != chapterIndex {
            books[i].lastChapterIndex = chapterIndex
            books[i].lastReadAt = Date()
            changed = true
        }
        if let chapterTitle, !chapterTitle.isEmpty, books[i].lastChapterTitle != chapterTitle {
            books[i].lastChapterTitle = chapterTitle
            changed = true
        }
        if let totalChapters, totalChapters > 0, books[i].totalChapterCount != totalChapters {
            books[i].totalChapterCount = totalChapters
            changed = true
        }
        if let latestChapterTitle, !latestChapterTitle.isEmpty, books[i].latestChapterTitle != latestChapterTitle {
            books[i].latestChapterTitle = latestChapterTitle
            changed = true
        }
        if changed {
            persistDebounced()
            ReadHistoryStore.shared.record(books[i])
        }
    }

    func book(id: String) -> Book? {
        books.first { $0.id == id }
    }

    // MARK: - 换源

    /// 落盘换源结果：同一本书（同 id）换书源 / bookUrl / 进度，记录原书源供撤销。
    /// 分页位置：按标题确认到同一章时保留章内偏移，否则从章首开始。
    /// 书不在书架（从搜索直接打开阅读）时只返回新 Book，不入架。
    @discardableResult
    func applySourceSwitch(_ prepared: PreparedSourceSwitch) -> Book {
        var next = prepared.book
        let bookID = next.id
        let oldOffset = next.sourceSwitch.flatMap { rec in
            rec.pageOffset ?? PagePositionStore.shared.offset(bookId: bookID, chapter: rec.chapterIndex)
        }
        if next.sourceSwitch?.pageOffset == nil { next.sourceSwitch?.pageOffset = oldOffset }
        let keepOffset = prepared.alignment.method == .exact ? (oldOffset ?? 0) : 0
        PagePositionStore.shared.save(bookId: next.id, chapter: next.lastChapterIndex, offset: keepOffset)
        if let i = books.firstIndex(where: { $0.id == next.id }) {
            // 期间封面等可能被回填过：以书架上的最新值为底
            next.coverRemoteURL = books[i].coverRemoteURL ?? next.coverRemoteURL
            let before = books[i]
            books[i] = next
            persist()
            clearChapterCache(of: [before])
        }
        return next
    }

    /// 切回上一个书源（撤销换源）。返回切回后的 Book；没有换源记录返回 nil。
    /// 切回后记录反向保存，可再次切换回来；撤销的是自动切源时，该书不再自动切源。
    @discardableResult
    func revertSourceSwitch(_ current: Book) -> Book? {
        // 以调用方的快照为准（阅读器里的进度比书架防抖落盘的更新）
        let base = current
        guard let rec = base.sourceSwitch,
              let sid = rec.sourceId, !sid.isEmpty,
              let url = rec.bookUrl, !url.isEmpty else { return nil }
        var next = base
        next.sourceId = sid
        next.bookUrl = url
        next.remoteURL = url
        next.originName = rec.originName
        next.lastChapterIndex = rec.chapterIndex
        next.lastChapterTitle = rec.chapterTitle
        next.totalChapterCount = rec.totalChapterCount
        next.lastReadAt = Date()
        next.sourceSwitch = SourceSwitchRecord(
            sourceId: base.sourceId, bookUrl: base.bookUrl, originName: base.originName,
            chapterIndex: base.lastChapterIndex, chapterTitle: base.lastChapterTitle,
            totalChapterCount: base.totalChapterCount,
            pageOffset: PagePositionStore.shared.offset(bookId: base.id, chapter: base.lastChapterIndex),
            automatic: false
        )
        if rec.automatic { next.autoSwitchOptOut = true }
        PagePositionStore.shared.save(bookId: next.id, chapter: rec.chapterIndex, offset: rec.pageOffset ?? 0)
        if let i = books.firstIndex(where: { $0.id == next.id }) {
            let before = books[i]
            books[i] = next
            persist()
            clearChapterCache(of: [before])
        }
        return next
    }

    /// 回填封面远程地址（封面服务抓到网络封面后调用），便于下次直接复用、离线缓存
    func setCoverURL(bookID: String, url: String) {
        guard let i = books.firstIndex(where: { $0.id == bookID }) else { return }
        guard books[i].coverRemoteURL != url else { return }
        books[i].coverRemoteURL = url
        persistDebounced()
    }

    /// 自动 / 手动取到封面后落盘：记录来源与地址，清掉失败记录
    func setCoverResult(bookID: String, remoteURL: String?, origin: String) {
        guard let i = books.firstIndex(where: { $0.id == bookID }) else { return }
        if let remoteURL { books[i].coverRemoteURL = remoteURL }
        books[i].coverOrigin = origin
        books[i].coverFetchFailedAt = nil
        persistDebounced()
    }

    /// 自动获取封面失败：记下时间，3 天内不再自动重试
    func markCoverFetchFailed(bookID: String, at date: Date = Date()) {
        guard let i = books.firstIndex(where: { $0.id == bookID }) else { return }
        books[i].coverFetchFailedAt = date
        persistDebounced()
    }

    /// 「恢复自动封面」：清掉手选来源与失败记录（远程地址也清掉，避免再次命中失效地址）
    func resetCover(bookID: String) {
        guard let i = books.firstIndex(where: { $0.id == bookID }) else { return }
        books[i].coverOrigin = nil
        books[i].coverFetchFailedAt = nil
        books[i].coverRemoteURL = nil
        persistDebounced()
    }
}

// MARK: - 书架分组 / 检查更新 / 阅读记录 / 备份恢复（界面重设计 Phase 3B）

extension BookStore {
    /// 批量设置分组（nil = 移出分组）
    func setGroup(_ groupId: String?, for ids: [String]) {
        let set = Set(ids)
        var changed = false
        for i in books.indices where set.contains(books[i].id) && books[i].groupId != groupId {
            books[i].groupId = groupId
            changed = true
        }
        if changed { persist() }
    }

    /// 分组被删除：组内书籍回到未分组
    func clearGroup(_ groupId: String) {
        var changed = false
        for i in books.indices where books[i].groupId == groupId {
            books[i].groupId = nil
            changed = true
        }
        if changed { persist() }
    }

    /// 从书架打开：清掉更新标记，并记一条阅读记录
    func markOpened(_ bookID: String) {
        guard let i = books.firstIndex(where: { $0.id == bookID }) else { return }
        ReadHistoryStore.shared.record(books[i])
        if books[i].newChapterCount != 0 {
            books[i].newChapterCount = 0
            persistDebounced()
        }
    }

    /// 写入一次检查更新的结果（章节数 + 最新章），返回新章节数
    @discardableResult
    func applyUpdateCheck(bookID: String, total: Int, latestTitle: String?) -> Int {
        guard total > 0, let i = books.firstIndex(where: { $0.id == bookID }) else { return 0 }
        let added = ShelfUpdateRule.newChapters(oldTotal: books[i].totalChapterCount,
                                                oldLatest: books[i].latestChapterTitle,
                                                newTotal: total, newLatest: latestTitle)
        books[i].totalChapterCount = total
        if let latestTitle, !latestTitle.isEmpty { books[i].latestChapterTitle = latestTitle }
        if added > 0 { books[i].newChapterCount += added }
        persistDebounced()
        return added
    }

    /// 从备份恢复书架：按 id（其次 书源+bookUrl）合并。
    /// - 书架上已有：进度以较新的 lastReadAt 为准，分组 / 换源记录取备份
    /// - 书架上没有：规则书直接加入；本地书（文件不在备份里）只有本机仍有同名文件时才加入
    /// 返回 (新增, 更新, 跳过)
    func restoreShelf(_ incoming: [Book]) -> (added: Int, updated: Int, skipped: Int) {
        var added = 0, updated = 0, skipped = 0
        var merged = books
        for var b in incoming {
            let idx = merged.firstIndex(where: { $0.id == b.id })
                ?? (b.supportsRuleReading ? merged.firstIndex(where: {
                    $0.supportsRuleReading && $0.sourceId == b.sourceId && $0.bookUrl == b.bookUrl
                }) : nil)
            if let idx {
                var cur = merged[idx]
                let curRead = cur.lastReadAt ?? .distantPast
                let newRead = b.lastReadAt ?? .distantPast
                if newRead > curRead {
                    cur.lastChapterIndex = b.lastChapterIndex
                    cur.lastReadAt = b.lastReadAt
                    cur.lastChapterTitle = b.lastChapterTitle ?? cur.lastChapterTitle
                }
                if cur.supportsRuleReading && b.supportsRuleReading && newRead > curRead {
                    cur.sourceId = b.sourceId
                    cur.bookUrl = b.bookUrl
                    cur.originName = b.originName
                    cur.sourceSwitch = b.sourceSwitch
                }
                cur.groupId = b.groupId ?? cur.groupId
                cur.totalChapterCount = cur.totalChapterCount ?? b.totalChapterCount
                cur.latestChapterTitle = cur.latestChapterTitle ?? b.latestChapterTitle
                cur.coverRemoteURL = cur.coverRemoteURL ?? b.coverRemoteURL
                merged[idx] = cur
                updated += 1
            } else if b.supportsRuleReading {
                b.newChapterCount = 0
                merged.append(b)
                added += 1
            } else if let rel = b.fileRelativePath,
                      FileManager.default.fileExists(atPath: documentsDir.appendingPathComponent(rel).path) {
                merged.append(b)
                added += 1
            } else {
                skipped += 1
            }
        }
        books = merged
        persist()
        return (added, updated, skipped)
    }
}

// MARK: - 本地书元数据（书名 / 作者）：编辑、一次性迁移、改名后补封面

extension BookStore {
    /// 落盘文件名主干：去空白 / 路径符 / 开头的点，最长 60 字
    nonisolated static func safeFileStem(_ raw: String) -> String {
        let bad: Set<Character> = ["/", ":", "\\", "?", "*", "\"", "<", ">", "|"]
        var s = String(raw.filter { !$0.isWhitespace && !bad.contains($0) && !$0.isNewline })
        while s.hasPrefix(".") { s.removeFirst() }
        return String(s.prefix(60))
    }

    /// Content-Disposition 里的文件名（filename*=UTF-8''… 优先）
    nonisolated static func remoteFileName(response: HTTPURLResponse) -> String? {
        guard let cd = response.value(forHTTPHeaderField: "Content-Disposition") else { return nil }
        if let r = cd.range(of: #"filename\*\s*=\s*[^']*'[^']*'([^;]+)"#, options: .regularExpression) {
            let part = String(cd[r]).components(separatedBy: "'").last ?? ""
            if let v = part.removingPercentEncoding?.trimmingCharacters(in: .whitespaces), !v.isEmpty { return v }
        }
        if let r = cd.range(of: #"filename\s*=\s*"?[^";]+"?"#, options: .regularExpression) {
            var v = String(cd[r])
            v = v.replacingOccurrences(of: #"^filename\s*=\s*"#, with: "", options: .regularExpression)
            v = v.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            if !v.isEmpty { return v.removingPercentEncoding ?? v }
        }
        return nil
    }

    /// 「编辑书籍信息」/ 迁移：改书名作者。生成封面的书清掉失败记录并重新自动找封面（按新书名搜）
    func updateMetadata(bookID: String, title: String, author: String) {
        guard let i = books.firstIndex(where: { $0.id == bookID }) else { return }
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let a = author.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        let newAuthor = a.isEmpty ? "未知" : a
        guard books[i].title != t || books[i].author != newAuthor else { return }
        books[i].title = t
        books[i].author = newAuthor
        let refetch = prepareCoverRefetch(at: i)
        persist()
        if refetch { CoverAutoFetcher.shared.trigger(.imported) }
    }

    /// 书名 / 作者变了：生成封面按新书名重画；没有真实封面、也不是手选封面的书清掉失败记录，交给自动封面重新找。
    /// 返回是否需要触发自动封面。
    @discardableResult
    private func prepareCoverRefetch(at i: Int) -> Bool {
        let book = books[i]
        CoverService.shared.invalidateGenerated(book.id)
        guard !book.coverLocked, !CoverService.shared.hasRealCover(book) else { return false }
        books[i].coverFetchFailedAt = nil
        CoverAutoFetcher.shared.forgetAttempt(book.id)
        return true
    }

    /// 「从文件重新识别」：按原始文件名 + 内容重新解析（后台读文件）
    func reparseMetadata(bookID: String) async -> BookMetadataParser.Meta? {
        guard let book = book(id: bookID), let url = fileURL(for: book) else { return nil }
        let name = Self.migrationFileName(book)
        let format = book.format
        return await Task.detached(priority: .userInitiated) {
            BookMetadataReader.read(fileURL: url, format: format, fileName: name)
        }.value
    }

    /// 迁移 / 重新识别用的文件名：原始文件名 → 旧版书名（= 旧版导入时的文件名主干）+ 扩展名 → 落盘文件名去 UUID
    nonisolated static func migrationFileName(_ book: Book) -> String {
        if let o = book.originalFileName, !o.isEmpty { return o }
        let ext = book.fileRelativePath.map { ($0 as NSString).pathExtension } ?? book.format.rawValue
        if !BookMetadataParser.isUnusableTitle(book.title) { return "\(book.title).\(ext)" }
        if let rel = book.fileRelativePath {
            let stem = BookMetadataParser.storedFileStem(rel)
            return "\(stem).\(ext)"
        }
        return "\(book.title).\(ext)"
    }

    private static let metadataMigrationKey = "bookMeta.migrated.v1"

    /// 一次性迁移：作者空 / 未知，或书名为空 / 「txt」的本地书，按文件名 + 内容重新解析书名作者。
    /// 漫画包（标题可能来自 ComicInfo）只在书名不可用时改书名，作者照补。
    func migrateLocalMetadataIfNeeded() {
        guard !UserDefaults.standard.bool(forKey: Self.metadataMigrationKey) else { return }
        let docs = documentsDirectory
        typealias Target = (id: String, url: URL, format: BookFormat, name: String, titleBad: Bool)
        var targets: [Target] = []
        for b in books {
            guard b.isLocalFile, BookMetadataParser.needsMigration(title: b.title, author: b.author),
                  let rel = b.fileRelativePath else { continue }
            let t: Target = (id: b.id, url: docs.appendingPathComponent(rel), format: b.format,
                             name: Self.migrationFileName(b), titleBad: BookMetadataParser.isUnusableTitle(b.title))
            targets.append(t)
        }
        let snapshot = targets
        guard !targets.isEmpty else {
            UserDefaults.standard.set(true, forKey: Self.metadataMigrationKey)
            return
        }
        Task { [weak self] in
            let results = await Task.detached(priority: .utility) { () -> [(String, BookMetadataParser.Meta, Bool, String)] in
                var out: [(String, BookMetadataParser.Meta, Bool, String)] = []
                for t in snapshot where FileManager.default.fileExists(atPath: t.url.path) {
                    let meta = BookMetadataReader.read(fileURL: t.url, format: t.format, fileName: t.name)
                    out.append((t.id, meta, t.titleBad || t.format != .cbz, t.name))
                }
                return out
            }.value
            self?.applyMigration(results)
        }
    }

    private func applyMigration(_ results: [(String, BookMetadataParser.Meta, Bool, String)]) {
        var changed = false
        var refetch = false
        for (id, meta, replaceTitle, name) in results {
            guard let i = books.firstIndex(where: { $0.id == id }) else { continue }
            var touched = false
            if replaceTitle, meta.title != "未命名" || BookMetadataParser.isUnusableTitle(books[i].title),
               books[i].title != meta.title {
                books[i].title = meta.title
                touched = true
            }
            if let a = meta.author, BookMetadataParser.plausibleAuthor(books[i].author) == nil, books[i].author != a {
                books[i].author = a
                touched = true
            }
            if books[i].originalFileName == nil { books[i].originalFileName = name; changed = true }
            if touched {
                changed = true
                if prepareCoverRefetch(at: i) { refetch = true }
            }
        }
        UserDefaults.standard.set(true, forKey: Self.metadataMigrationKey)
        if changed { persist() }
        if refetch { CoverAutoFetcher.shared.trigger(.imported) }
    }

    fileprivate var documentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
    }
}
