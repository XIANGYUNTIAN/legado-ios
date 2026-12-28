import Foundation
import UIKit

// MARK: - 自动获取封面
//
// 公子 2026-12-27 需求：书架上没封面 / 封面加载失败的书自动补封面。
//   1. 本地 EPUB / CBZ：先用书里自带的封面 / 第一张图（CoverService 显示时就做，不走网络）；
//   2. 否则在已启用书源里按书名搜索（4 路并发、单源 8 秒超时），书名 + 作者一致优先，
//      取第一个能真正下载成图片的 coverUrl；
//   3. 可选 legado 式「封面规则」（自定义搜索地址 + 封面规则），以及豆瓣图书建议兜底。
// 触发：书架出现（10 分钟节流）/ 导入后 / 下拉刷新 / 某本书的远程封面加载失败。
// 只处理缺封面的书；结果写回书籍记录（封面文件 + coverRemoteURL + coverOrigin）；
// 失败记 coverFetchFailedAt，3 天内不再自动重试。手选封面（换封面 / 相册）永不被覆盖。
//
// 参考 legado-E ChangeCoverViewModel（遍历启用书源按书名作者搜索取 coverUrl）与
// BookCover.searchCover（封面规则）；本文件按本仓库 SearchCoordinator 架构独立实现。

enum CoverSearch {
    static let concurrency = 4
    static let perSourceTimeout: TimeInterval = 8
    /// 自动获取：单本书最多问多少个书源 / 总预算
    static let autoMaxSources = 40
    static let autoBudget: TimeInterval = 45

    /// 可用于搜封面的书源：启用、有 searchUrl、内容类型与书一致（漫画包只问漫画源，文字书只问文字源）
    static func eligibleSources(for book: Book, sources: [BookSource]) -> [BookSource] {
        let wantComic: Bool = {
            if book.format == .cbz { return true }
            if let sid = book.sourceId, !sid.isEmpty,
               let cur = sources.first(where: { BookSource.normalizedURL($0.bookSourceUrl) == BookSource.normalizedURL(sid) }) {
                return SourceSwitchService.kind(of: cur) == .comic
            }
            return false
        }()
        var seen = Set<String>()
        return sources.filter { s in
            guard s.enabled, let search = s.searchUrl,
                  !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  seen.insert(BookSource.normalizedURL(s.bookSourceUrl)).inserted else { return false }
            switch SourceSwitchService.kind(of: s) {
            case .comic: return wantComic
            case .text: return !wantComic
            case .audio, .video: return false
            }
        }
    }

    /// 搜索用书名 / 作者：本地书书名常是文件名（「《X》作者：Y」），先拆出来
    static func query(for book: Book) -> (name: String, author: String) {
        let parsed = CoverMatcher.parseFileName(book.title)
        let author = CoverMatcher.normalizeAuthor(book.author) != nil ? book.author : (parsed.author ?? book.author)
        // 本地书：用清洗后的书名（去（1-500章）【完结】精校版 等注记）搜封面
        let name = book.sourceId?.isEmpty == false ? book.title : BookMetadataParser.cleanTitle(parsed.title)
        return (name.trimmingCharacters(in: .whitespacesAndNewlines), author)
    }

    /// 单源搜索（在全局队列上跑阻塞式搜索；超时到点直接放弃等待，线程里的请求自然收尾）
    static func searchOne(source: BookSource, order: Int, name: String) async -> [CoverMatcher.Candidate] {
        final class Once: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
        }
        let once = Once()
        let books: [ExploredBook] = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                let r = (try? SearchCoordinator.searchSingleSourceBlocking(
                    source: source, keyword: name, timeout: perSourceTimeout)) ?? []
                if once.claim() { cont.resume(returning: r) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + perSourceTimeout + 2) {
                if once.claim() { cont.resume(returning: []) }
            }
        }
        let sourceName = source.bookSourceName.isEmpty ? source.bookSourceUrl : source.bookSourceName
        return books.compactMap { b in
            let raw = b.coverUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { return nil }
            let abs = CoverMatcher.absoluteCoverUrl(raw, base: b.bookUrl.isEmpty ? source.bookSourceUrl : b.bookUrl)
            let opts = CoverMatcher.stripOptions(raw)
            var headers = opts.headers
            if headers["Referer"] == nil, headers["referer"] == nil { headers["Referer"] = source.bookSourceUrl }
            return CoverMatcher.Candidate(sourceName: sourceName, sourceOrder: order, name: b.name,
                                          author: b.author, coverUrl: abs, headers: headers)
        }
    }

    /// 有界并发扫描书源：每个书源返回后回调一次（已排名的累计候选、完成数、总数）。
    /// stop() 返回 true 时不再入队新书源（在途的照常收尾）。
    static func scan(book: Book, sources: [BookSource], maxSources: Int? = nil,
                     onProgress: @MainActor @escaping ([CoverMatcher.Ranked], Int, Int) -> Void,
                     stop: @MainActor @escaping () -> Bool) async -> [CoverMatcher.Ranked] {
        let q = query(for: book)
        guard !q.name.isEmpty else { return [] }
        var list = eligibleSources(for: book, sources: sources)
        if let maxSources { list = Array(list.prefix(maxSources)) }
        let total = list.count
        var all: [CoverMatcher.Candidate] = []
        var completed = 0
        var ranked: [CoverMatcher.Ranked] = []
        JsJavaBridge.suppressWebViewUI = true
        defer { JsJavaBridge.suppressWebViewUI = false }
        await withTaskGroup(of: [CoverMatcher.Candidate].self) { group in
            var iterator = list.enumerated().makeIterator()
            var inFlight = 0
            func enqueue() {
                guard !Task.isCancelled, let pair = iterator.next() else { return }
                inFlight += 1
                let order = pair.offset, source = pair.element
                group.addTask { await searchOne(source: source, order: order, name: q.name) }
            }
            for _ in 0..<concurrency { enqueue() }
            while inFlight > 0, let got = await group.next() {
                inFlight -= 1
                if Task.isCancelled { break }
                completed += 1
                all.append(contentsOf: got)
                ranked = CoverMatcher.rank(all, bookName: q.name, bookAuthor: q.author)
                await onProgress(ranked, completed, total)
                let halt = await stop()
                if !halt { enqueue() }
            }
            group.cancelAll()
        }
        return ranked
    }

    // MARK: 封面规则（legado BookCover.coverRule：搜索地址 + 规则，在搜索结果页上直接取封面地址）

    static func searchByCoverRule(name: String, author: String) async -> String? {
        guard let rule = CoverSettings.rule else { return nil }
        let rawUrl = rule.searchUrl.replacingOccurrences(of: "{{author}}", with: author)
        let engine = RuleEngine()
        let request: AnalyzedUrl? = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                engine.setBaseUrl(rawUrl)
                cont.resume(returning: try? AnalyzeUrl.analyze(rawUrl, key: name, page: 1, baseUrl: rawUrl,
                                                               headers: [:], engine: engine))
            }
        }
        guard let request else { return nil }
        let fetched: (Data, HTTPURLResponse)?
        if request.method == "POST" {
            fetched = try? await NetworkService.shared.fetchDataWithBody(
                from: request.url, method: "POST", body: request.body ?? Data(),
                headers: request.headers, timeout: perSourceTimeout)
        } else {
            fetched = try? await NetworkService.shared.fetchDataWithResponse(
                from: request.url, headers: request.headers, timeout: perSourceTimeout)
        }
        guard let fetched,
              let html = try? NetworkService.decodeText(fetched.0, charset: request.charset ?? fetched.1.textEncodingName)
        else { return nil }
        let resp = fetched.1
        let base = resp.url?.absoluteString ?? request.url.absoluteString
        let value: String = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                engine.setBaseUrl(base)
                cont.resume(returning: (try? engine.getString(rule.coverRule, content: html)) ?? "")
            }
        }
        let first = value.split(whereSeparator: { $0 == "\n" }).first.map(String.init) ?? value
        let abs = CoverMatcher.absoluteCoverUrl(first, base: base)
        return CoverMatcher.isUsableCoverUrl(abs) ? abs : nil
    }

    // MARK: 豆瓣图书建议（兜底；只接受书名一致的结果）

    static func searchDouban(name: String) async -> String? {
        guard let q = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://book.douban.com/j/subject_suggest?q=\(q)"),
              let data = try? await NetworkService.shared.fetchData(from: url, timeout: perSourceTimeout),
              let json = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        for item in json {
            guard let t = item["title"] as? String,
                  CoverMatcher.grade(bookName: name, bookAuthor: "", candidateName: t, candidateAuthor: "") != .reject,
                  let cover = (item["pic"] as? String) ?? (item["cover"] as? String),
                  CoverMatcher.isUsableCoverUrl(cover) else { continue }
            return cover.replacingOccurrences(of: "/view/subject/s/", with: "/view/subject/l/")
        }
        return nil
    }
}

@MainActor
final class CoverAutoFetcher: ObservableObject {
    static let shared = CoverAutoFetcher()

    enum Reason { case shelfAppear, imported, pullToRefresh, coverFailed }

    /// 书架出现时的最小间隔
    static let appearThrottle: TimeInterval = 10 * 60

    @Published private(set) var isRunning = false
    @Published private(set) var currentTitle: String?

    private weak var bookStore: BookStore?
    private weak var sourceStore: BookSourceStore?
    private var task: Task<Void, Never>?
    private var rerun = false
    private var lastPassAt: Date?
    /// 本次运行里已尝试过的书（避免同一次启动内反复搜同一本）
    private var triedThisLaunch = Set<String>()

    func attach(bookStore: BookStore, sourceStore: BookSourceStore) {
        self.bookStore = bookStore
        self.sourceStore = sourceStore
    }

    /// 书名 / 作者改了：允许本次启动内再找一次
    func forgetAttempt(_ bookID: String) {
        triedThisLaunch.remove(bookID)
    }

    /// 这本书是否需要自动找封面
    func needsCover(_ book: Book) -> Bool {
        guard !book.coverLocked else { return false }
        let covers = CoverService.shared
        if covers.hasRealCover(book) { return false }
        // 书源给了封面地址、本次还没失败过：交给 BookCoverView 正常下载
        if let r = book.coverRemoteURL, !r.isEmpty, !covers.remoteFailedIDs.contains(book.id) { return false }
        return CoverMatcher.retryDue(lastFailure: book.coverFetchFailedAt)
    }

    func trigger(_ reason: Reason) {
        guard CoverSettings.autoFetch, bookStore != nil else { return }
        if reason == .shelfAppear, let last = lastPassAt, Date().timeIntervalSince(last) < Self.appearThrottle {
            return
        }
        if task != nil { rerun = true; return }
        // 远程封面加载失败会由多张封面同时上报：30 秒内只跑一轮
        if reason == .coverFailed, let last = lastPassAt, Date().timeIntervalSince(last) < 30 { return }
        task = Task { [weak self] in
            await self?.pass()
            guard let self else { return }
            self.task = nil
            if self.rerun { self.rerun = false; self.trigger(.imported) }
        }
    }

    private func pass() async {
        lastPassAt = Date()
        guard let bookStore else { return }
        CoverService.shared.pruneOrphans(keeping: Set(bookStore.books.map(\.id)))
        guard NetworkPathWatcher.shared.isOnline, NetworkPathWatcher.shared.allowsCoverNetwork else { return }
        // 先让显示路径把本地内嵌封面 / 已有地址试一遍（便宜，不搜书源）
        for book in bookStore.books where !book.coverLocked && !CoverService.shared.hasRealCover(book) {
            _ = await CoverService.shared.cover(for: book)
        }
        let targets = bookStore.books.filter { needsCover($0) && !triedThisLaunch.contains($0.id) }
        guard !targets.isEmpty else { return }
        isRunning = true
        defer { isRunning = false; currentTitle = nil }
        for book in targets {
            if Task.isCancelled || !CoverSettings.autoFetch { break }
            guard NetworkPathWatcher.shared.allowsCoverNetwork else { break }
            triedThisLaunch.insert(book.id)
            currentTitle = book.displayTitle
            if let found = await resolve(book) {
                CoverService.shared.setCover(found.0, for: book.id)
                bookStore.setCoverResult(bookID: book.id, remoteURL: found.1, origin: found.2)
            } else {
                bookStore.markCoverFetchFailed(bookID: book.id)
            }
        }
    }

    /// 单本书：封面规则 → 书源搜索 → 豆瓣；每个地址都实际下载校验
    private func resolve(_ book: Book) async -> (UIImage, String, String)? {
        let q = CoverSearch.query(for: book)
        guard !q.name.isEmpty else { return nil }
        if let url = await CoverSearch.searchByCoverRule(name: q.name, author: q.author),
           let img = await CoverImageCache.shared.image(for: url) {
            return (img, url, "rule")
        }
        let started = Date()
        var sawDecisive = false
        let sources = sourceStore?.sources ?? []
        // 出现「书名 + 作者一致」的候选就不再入队新书源（在途的照常收尾）
        let ranked = await CoverSearch.scan(
            book: book, sources: sources, maxSources: CoverSearch.autoMaxSources,
            onProgress: { list, _, _ in
                if list.contains(where: { CoverMatcher.isDecisive($0.grade) }) { sawDecisive = true }
            },
            stop: { sawDecisive || Date().timeIntervalSince(started) > CoverSearch.autoBudget })
        var verified: (UIImage, String)?
        // 按排名逐个下载校验，第一个能解码成像样封面的即用（最多试 6 个）
        for r in ranked.prefix(6) where r.grade >= CoverMatcher.autoMinimumGrade {
            if let img = await CoverImageCache.shared.image(for: r.candidate.coverUrl, headers: r.candidate.headers) {
                verified = (img, r.candidate.coverUrl)
                break
            }
        }
        if let verified { return (verified.0, verified.1, "source") }
        if let url = await CoverSearch.searchDouban(name: q.name),
           let img = await CoverImageCache.shared.image(for: url, referer: "https://book.douban.com/") {
            return (img, url, "douban")
        }
        return nil
    }
}
