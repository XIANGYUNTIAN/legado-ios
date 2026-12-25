import Foundation

// MARK: - 换源 + 失效书源自动切源
//
// 公子 2026-12-25 需求（对照小浣熊阅读 0.1.29「换源交互升级 + 失效书源自动切源」）：
//   - 手动换源：阅读页菜单 / 书架长按 → 全部启用书源按书名搜索（作者一致优先并标注），
//     有界并发探测、显示进度 / 延迟 / 最新章节，可筛选排序，点一下切换；
//   - 切换：书留在书架（同一 Book.id），记录原书源，重新拉目录，按章节名对齐进度
//     （ChapterTitleMatcher，失败按比例回退），可「切回原书源」撤销；
//   - 自动切源：当前书源被删 / 被禁用，或目录加载失败（已走完 ChapterLoader/NetworkService
//     自带重试）且判定为「书源本身失效」时，自动找同名同作者的健康书源切换，并给出可撤销提示。
//     视频源不自动切；设备离线 / 代理导致的网络错误不自动切（见 FailureKind）。
//
// 参考小浣熊阅读（Aminark/legado-ios，GPL-3.0，与本仓库同为 GPL-3.0）
// BookSourceSwitchService.recoverUnavailableSource 的流程：逐源「搜索 → 校验作者 → 拉目录」，
// 有界并发、首个成功即返回。此处按本仓库的 SearchCoordinator / ChapterLoader 架构重新实现。

/// 换源候选（某书源搜到的同名书）
struct SourceSwitchCandidate: Identifiable, Equatable {
    var id: String { sourceId + "|" + bookUrl }
    let sourceId: String
    let sourceName: String
    let name: String
    let author: String
    let bookUrl: String
    let coverUrl: String
    let intro: String
    let latestChapter: String
    /// 该书源本次搜索耗时（毫秒）
    let latencyMs: Int
    /// 作者与当前书一致（双方作者都已知时才可能为 true）
    let authorMatched: Bool
    /// 书名规范化后完全相同（否则为「全本 / 第一卷」这类装饰变体）
    let nameExact: Bool
    /// 书源在书源列表中的顺序（排序兜底）
    let sourceOrder: Int
}

/// 手动换源扫描进度快照
struct SourceSwitchScanState: Equatable {
    var candidates: [SourceSwitchCandidate] = []
    var completed = 0
    var total = 0
    var failed = 0
    var finished = false
}

/// 已校验可用、可直接落盘的换源结果
struct PreparedSourceSwitch {
    /// 换源后的书（同一 id；sourceId / bookUrl / 进度已更新，sourceSwitch 记录原书源）
    let book: Book
    let source: BookSource
    let entries: [TocEntry]
    let alignment: ChapterTitleMatcher.Alignment
}

enum SourceSwitchError: LocalizedError {
    case emptyToc
    case timeout
    case missingBookUrl

    var errorDescription: String? {
        switch self {
        case .emptyToc: return "该书源没有返回可读目录"
        case .timeout: return "该书源响应超时"
        case .missingBookUrl: return "该书源结果缺少书籍链接"
        }
    }
}

enum SourceSwitchService {

    /// 手动换源：同时在途的书源数（滑动窗口）
    static let manualConcurrency = 8
    /// 自动切源：同时在途的书源数（后台进行，压低对正常阅读的网络影响）
    static let autoConcurrency = 4
    /// 单源搜索超时
    static let searchTimeout: TimeInterval = 15
    /// 单个候选拉目录超时
    static let tocTimeout: TimeInterval = 30
    /// 自动切源总预算
    static let autoBudget: TimeInterval = 90

    // MARK: - 书源分类

    enum MediaKind { case text, comic, audio, video }

    /// 与 BookReaderView.body 的分流一致：漫画判定优先于视频
    static func kind(of source: BookSource) -> MediaKind {
        if source.bookSourceType == .audio { return .audio }
        if source.isComicLike { return .comic }
        if source.isVideoLike { return .video }
        return .text
    }

    /// 可参与换源的书源：已启用、有 searchUrl、不是当前书源、内容类型一致。
    /// 当前书源已删除（类型未知）时只在文本 / 漫画源里找（视频 / 音频进度无法迁移）。
    static func eligibleSources(for book: Book, sources: [BookSource],
                                current: BookSource?) -> [BookSource] {
        let currentKey = BookSource.normalizedURL(book.sourceId ?? "")
        let wanted: Set<MediaKind> = {
            if let current { return [kind(of: current)] }
            return [.text, .comic]
        }()
        var seen = Set<String>()
        return sources.filter { s in
            guard s.enabled,
                  let search = s.searchUrl, !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return false }
            let key = BookSource.normalizedURL(s.bookSourceUrl)
            guard key != currentKey, seen.insert(key).inserted else { return false }
            return wanted.contains(kind(of: s))
        }
    }

    // MARK: - 书名 / 作者

    static func normalizedName(_ s: String) -> String {
        ChapterTitleMatcher.normalized(s)
    }

    /// 规范化作者；「未知 / 佚名」等视为未知返回 nil
    static func knownAuthor(_ raw: String) -> String? {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["作者：", "作者:", "作者", "作 者："] where t.hasPrefix(prefix) {
            t = String(t.dropFirst(prefix.count))
        }
        // 「张三 著」「张三/连载中」「张三|玄幻」只取作者本身
        if let cut = t.firstIndex(where: { "/|｜丨".contains($0) }) { t = String(t[..<cut]) }
        if t.hasSuffix("著") { t.removeLast() }
        let n = ChapterTitleMatcher.normalized(t)
        switch n {
        case "", "未知", "未知作者", "佚名", "不详", "无名氏", "unknown", "null", "none": return nil
        default: return n
        }
    }

    static func authorsMatch(_ a: String, _ b: String) -> Bool {
        guard let x = knownAuthor(a), let y = knownAuthor(b) else { return false }
        return x == y
    }

    // MARK: - 单源搜索

    private struct OneSearch {
        let candidates: [SourceSwitchCandidate]
        let failed: Bool
    }

    /// 在全局并发队列上同步跑单源搜索（JS 桥可能阻塞线程，不能占协作线程池）
    private static func searchOne(source: BookSource, order: Int, book: Book) async -> OneSearch {
        let keyword = book.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let started = Date()
        let result: Result<[ExploredBook], Error> = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let books = try SearchCoordinator.searchSingleSourceBlocking(
                        source: source, keyword: keyword, timeout: searchTimeout)
                    cont.resume(returning: .success(books))
                } catch {
                    cont.resume(returning: .failure(error))
                }
            }
        }
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        guard case .success(let books) = result else { return OneSearch(candidates: [], failed: true) }
        let wantName = normalizedName(keyword)
        let sourceName = source.bookSourceName.isEmpty ? source.bookSourceUrl : source.bookSourceName
        var seen = Set<String>()
        let candidates: [SourceSwitchCandidate] = books.compactMap { b in
            let url = b.bookUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !url.isEmpty, seen.insert(url).inserted else { return nil }
            let exact = normalizedName(b.name) == wantName
            guard exact || SearchCoordinator.isSameBookName(b.name, keyword) else { return nil }
            return SourceSwitchCandidate(
                sourceId: source.bookSourceUrl, sourceName: sourceName,
                name: b.name, author: b.author, bookUrl: url, coverUrl: b.coverUrl,
                intro: b.intro, latestChapter: b.lastChapter.trimmingCharacters(in: .whitespacesAndNewlines),
                latencyMs: ms, authorMatched: authorsMatch(book.author, b.author),
                nameExact: exact, sourceOrder: order
            )
        }
        return OneSearch(candidates: candidates, failed: false)
    }

    /// 默认排序：作者一致 > 书名完全一致 > 有最新章节 > 延迟低 > 书源顺序
    static func defaultOrder(_ a: SourceSwitchCandidate, _ b: SourceSwitchCandidate) -> Bool {
        if a.authorMatched != b.authorMatched { return a.authorMatched }
        if a.nameExact != b.nameExact { return a.nameExact }
        let la = !a.latestChapter.isEmpty, lb = !b.latestChapter.isEmpty
        if la != lb { return la }
        if a.latencyMs != b.latencyMs { return a.latencyMs < b.latencyMs }
        return a.sourceOrder < b.sourceOrder
    }

    // MARK: - 手动换源扫描

    /// 全部可用书源按书名搜索，有界并发（滑动窗口），每完成一个书源回调一次快照。
    /// 取消调用方 Task 即停止入队；已在途的单源搜索自然超时收尾、结果丢弃。
    static func scan(book: Book, sources: [BookSource], current: BookSource?,
                     onUpdate: @escaping @MainActor (SourceSwitchScanState) -> Void) async {
        let eligible = eligibleSources(for: book, sources: sources, current: current)
        var state = SourceSwitchScanState(total: eligible.count)
        await onUpdate(state)
        JsJavaBridge.suppressWebViewUI = true
        defer { JsJavaBridge.suppressWebViewUI = false }
        await withTaskGroup(of: OneSearch.self) { group in
            var iterator = eligible.enumerated().makeIterator()
            var inFlight = 0
            func enqueue() {
                guard !Task.isCancelled, let pair = iterator.next() else { return }
                inFlight += 1
                let order = pair.offset, source = pair.element
                group.addTask { await searchOne(source: source, order: order, book: book) }
            }
            for _ in 0..<manualConcurrency { enqueue() }
            var ids = Set<String>()
            while inFlight > 0, let one = await group.next() {
                inFlight -= 1
                if Task.isCancelled { break }
                state.completed += 1
                if one.failed { state.failed += 1 }
                for c in one.candidates where ids.insert(c.id).inserted {
                    state.candidates.append(c)
                }
                state.candidates.sort(by: defaultOrder)
                await onUpdate(state)
                enqueue()
            }
            group.cancelAll()
        }
        if Task.isCancelled { return }
        state.finished = true
        await onUpdate(state)
    }

    // MARK: - 换源准备（拉目录 + 对齐进度）

    /// 用候选书源拉目录、对齐进度，生成可直接落盘的新 Book。不修改书架（调用方确认后再写）。
    static func prepare(book: Book, candidate: SourceSwitchCandidate, source: BookSource,
                        automatic: Bool, pageOffset: Int?) async throws -> PreparedSourceSwitch {
        guard !candidate.bookUrl.isEmpty else { throw SourceSwitchError.missingBookUrl }
        var next = book
        next.sourceId = source.bookSourceUrl
        next.bookUrl = candidate.bookUrl
        next.remoteURL = candidate.bookUrl
        next.originName = source.bookSourceName.isEmpty ? source.bookSourceUrl : source.bookSourceName
        if knownAuthor(book.author) == nil, knownAuthor(candidate.author) != nil {
            next.author = candidate.author
        }
        let probe = next
        let entries = try await race(timeout: tocTimeout) {
            try await ChapterLoader(book: probe, source: source).loadToc()
        }
        guard entries.contains(where: { !$0.isVolume }) else { throw SourceSwitchError.emptyToc }
        let alignment = ChapterTitleMatcher.align(
            oldTitle: book.lastChapterTitle, oldIndex: book.lastChapterIndex,
            oldTotal: book.totalChapterCount,
            newTitles: entries.map(\.title), isVolume: entries.map(\.isVolume)
        )
        next.lastChapterIndex = alignment.index
        next.lastChapterTitle = entries[safe: alignment.index]?.title
        next.totalChapterCount = entries.count
        next.lastReadAt = Date()
        next.originalSourceId = book.originalSourceId ?? book.sourceId
        next.sourceSwitch = SourceSwitchRecord(
            sourceId: book.sourceId, bookUrl: book.bookUrl, originName: book.originName,
            chapterIndex: book.lastChapterIndex, chapterTitle: book.lastChapterTitle,
            totalChapterCount: book.totalChapterCount, pageOffset: pageOffset,
            automatic: automatic
        )
        if !automatic { next.autoSwitchOptOut = false }
        return PreparedSourceSwitch(book: next, source: source, entries: entries, alignment: alignment)
    }

    // MARK: - 失效书源自动切源

    /// 自动找同名同作者、目录可读的健康书源。首个成功立即返回（其余在途请求后台收尾、结果丢弃）。
    /// - 作者未知的书不自动切（同名不同书风险太高，只给手动换源）；
    /// - 跳过书架上其它书已占用的同一 书源+bookUrl，避免两本书变成同一本。
    static func recover(book: Book, sources: [BookSource], current: BookSource?,
                        shelf: [Book], pageOffset: Int?,
                        progress: @escaping @MainActor (Int, Int) -> Void) async -> PreparedSourceSwitch? {
        guard knownAuthor(book.author) != nil,
              !normalizedName(book.title).isEmpty else { return nil }
        if let current, kind(of: current) == .video || kind(of: current) == .audio { return nil }
        let eligible = eligibleSources(for: book, sources: sources, current: current)
        guard !eligible.isEmpty else { return nil }
        let occupied = Set(shelf.filter { $0.id != book.id }.compactMap { b -> String? in
            guard let s = b.sourceId, let u = b.bookUrl else { return nil }
            return BookSource.normalizedURL(s) + "|" + u
        })
        let total = eligible.count
        await progress(0, total)

        let once = OnceBox<PreparedSourceSwitch?>()
        return await withCheckedContinuation { (cont: CheckedContinuation<PreparedSourceSwitch?, Never>) in
            once.onResolve = { cont.resume(returning: $0) }
            let worker = Task {
                JsJavaBridge.suppressWebViewUI = true
                defer { JsJavaBridge.suppressWebViewUI = false }
                await withTaskGroup(of: PreparedSourceSwitch?.self) { group in
                    var iterator = eligible.enumerated().makeIterator()
                    var inFlight = 0
                    func enqueue() {
                        guard !Task.isCancelled, !once.isResolved,
                              let pair = iterator.next() else { return }
                        inFlight += 1
                        let order = pair.offset, source = pair.element
                        group.addTask {
                            await probeRecovery(book: book, source: source, order: order,
                                                occupied: occupied, pageOffset: pageOffset)
                        }
                    }
                    for _ in 0..<autoConcurrency { enqueue() }
                    var done = 0
                    while inFlight > 0, let outcome = await group.next() {
                        inFlight -= 1
                        done += 1
                        if once.isResolved { break }
                        await progress(done, total)
                        if let outcome {
                            once.resolve(outcome)
                            break
                        }
                        enqueue()
                    }
                    group.cancelAll()
                }
                once.resolve(nil)
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(autoBudget * 1_000_000_000))
                if !once.isResolved { worker.cancel() }
                once.resolve(nil)
            }
        }
    }

    private static func probeRecovery(book: Book, source: BookSource, order: Int,
                                      occupied: Set<String>, pageOffset: Int?) async -> PreparedSourceSwitch? {
        guard !Task.isCancelled else { return nil }
        let found = await searchOne(source: source, order: order, book: book)
        let sourceKey = BookSource.normalizedURL(source.bookSourceUrl)
        let picks = found.candidates
            .filter { $0.nameExact && $0.authorMatched && !occupied.contains(sourceKey + "|" + $0.bookUrl) }
            .sorted(by: defaultOrder)
            .prefix(2)
        for candidate in picks {
            guard !Task.isCancelled else { return nil }
            if let prepared = try? await prepare(book: book, candidate: candidate, source: source,
                                                 automatic: true, pageOffset: pageOffset) {
                return prepared
            }
        }
        return nil
    }

    // MARK: - 失败归类

    enum FailureKind: Equatable {
        /// 书源自身失效：规则解析失败 / 空结果 / 404 / 5xx / 链接无效
        case sourceBroken
        /// 设备侧网络问题：离线、蜂窝被禁、证书被代理替换、请求被取消——不自动切源
        case deviceNetwork
        /// 无法单凭错误判断（超时 / 连不上 / 域名解析失败 / 403 / 400）：需进一步探测
        case ambiguous
    }

    static func classify(_ error: Error) -> FailureKind {
        if error is RuleError { return .sourceBroken }
        if let e = error as? SourceSwitchError {
            return e == .timeout ? .ambiguous : .sourceBroken
        }
        if let e = error as? NetworkError {
            switch e {
            case .invalidURL, .emptyResponse, .encodingFailed: return .sourceBroken
            case .badStatus(let code):
                if code == 404 || code == 410 || (500...599).contains(code) { return .sourceBroken }
                return .ambiguous
            case .timeout: return .ambiguous
            case .cancelled: return .deviceNetwork
            case .network(let message): return classify(urlErrorCode: leadingCode(message))
            }
        }
        if let e = error as? URLError { return classify(urlErrorCode: e.code.rawValue) }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain { return classify(urlErrorCode: ns.code) }
        return .ambiguous
    }

    /// NetworkService 的错误文案形如「-1009 host：…」，取首个整数
    private static func leadingCode(_ message: String) -> Int? {
        let trimmed = message.trimmingCharacters(in: .whitespaces)
        guard let token = trimmed.split(separator: " ").first else { return nil }
        return Int(token)
    }

    private static func classify(urlErrorCode code: Int?) -> FailureKind {
        guard let code else { return .ambiguous }
        switch code {
        case NSURLErrorNotConnectedToInternet,      // -1009
             NSURLErrorDataNotAllowed,              // -1020
             NSURLErrorInternationalRoamingOff,     // -1018
             NSURLErrorCallIsActive,                // -1019
             NSURLErrorCancelled,                   // -999
             NSURLErrorSecureConnectionFailed,      // -1200（代理 / 抓包常见）
             NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateUntrusted,  // -1202
             NSURLErrorServerCertificateHasUnknownRoot,
             NSURLErrorServerCertificateNotYetValid,
             NSURLErrorClientCertificateRejected,
             NSURLErrorClientCertificateRequired,
             NSURLErrorAppTransportSecurityRequiresSecureConnection:
            return .deviceNetwork
        case NSURLErrorUnsupportedURL, NSURLErrorBadURL:
            return .sourceBroken
        default:
            return .ambiguous
        }
    }

    /// 是否应自动切源。无论哪类错误，都先确认设备能正常上网（离线时 JS 内 ajax 失败
    /// 也会表现为「规则求值为空」）；模糊类错误再确认书源站点本身确实不可达。
    static func shouldAutoSwitch(after error: Error, source: BookSource) async -> Bool {
        let kind = classify(error)
        if kind == .deviceNetwork { return false }
        guard await deviceLooksOnline() else { return false }
        if kind == .sourceBroken { return true }
        guard let target = SourceHealthChecker.targets(from: [source]).first,
              !target.candidates.isEmpty else { return false }
        let result = await SourceHealthChecker.check(target)
        return result.state == .failed
    }

    /// 设备联网探测：任一参考站点 3 秒内有响应即视为在线。
    /// 代理异常时这些请求同样失败 → 判离线 → 不自动切源（公子 12-25 遇到过代理导致多站 400 / -1202）。
    static func deviceLooksOnline() async -> Bool {
        let probes = ["http://captive.apple.com/hotspot-detect.html", "https://www.baidu.com/"]
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        config.timeoutIntervalForResource = 5
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        return await withTaskGroup(of: Bool.self) { group in
            for raw in probes {
                guard let url = URL(string: raw) else { continue }
                group.addTask {
                    var req = URLRequest(url: url)
                    req.httpMethod = "GET"
                    guard let pair = try? await session.data(for: req),
                          let http = pair.1 as? HTTPURLResponse else { return false }
                    return (200...399).contains(http.statusCode)
                }
            }
            for await ok in group where ok {
                group.cancelAll()
                return true
            }
            return false
        }
    }

    // MARK: - 工具

    /// 超时竞速：到时直接返回超时错误，不等被取消的工作真正结束
    /// （ChapterLoader 的规则求值在串行队列上同步执行，取消不能立即生效）。
    static func race<T>(timeout: TimeInterval, _ operation: @escaping () async throws -> T) async throws -> T {
        let once = OnceBox<Result<T, Error>>()
        let result: Result<T, Error> = await withCheckedContinuation { cont in
            once.onResolve = { cont.resume(returning: $0) }
            let work = Task {
                do { once.resolve(.success(try await operation())) }
                catch { once.resolve(.failure(error)) }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                if !once.isResolved { work.cancel() }
                once.resolve(.failure(SourceSwitchError.timeout))
            }
        }
        return try result.get()
    }
}

/// 只结算一次的结果盒（首个结果赢，后到的丢弃）
final class OnceBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var resolved = false
    var onResolve: ((T) -> Void)?

    var isResolved: Bool {
        lock.lock(); defer { lock.unlock() }
        return resolved
    }

    func resolve(_ value: T) {
        lock.lock()
        guard !resolved else { lock.unlock(); return }
        resolved = true
        let callback = onResolve
        onResolve = nil
        lock.unlock()
        callback?(value)
    }
}
