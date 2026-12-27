import Foundation
import MediaPlayer
import Combine
import UIKit

/// 一章的听书数据快照（与阅读页的 ReaderChapter 解耦：阅读页关闭后会话仍能独立取正文）
struct ListeningChapter {
    let title: String
    var rawTitle: String?
    var url: String?
    var altUrls: [String] = []
    /// 本地书章节正文（网络章为 nil，按需经 ChapterLoader 抓取 / 读磁盘缓存）
    var text: String?
    var isImagePage = false
}

/// 全局听书会话（后台听书 / 边听边浏览）。
///
/// 旧实现里 SpeechController 归 BookReaderView 所有（@StateObject），退出阅读页 onDisappear 即 stop。
/// 现在由 App 级单例持有唯一的 SpeechController 与「正在听的书 + 章节快照 + 加载器」：
/// - 阅读页在前台时（attach）：正文经阅读页的 ensureChapterText 取（顺带填阅读页缓存），
///   切章转给阅读页跟页；
/// - 阅读页关闭后（detach）：会话用自己的 ChapterLoader（章节磁盘缓存优先）继续取下一章，
///   自行记录进度（书架进度 + PagePositionStore 页偏移），底栏上方显示迷你听书条；
/// - 点迷你条重新打开阅读页，定位到正在朗读的位置。
/// - 书被移出书架 / 换了书源 / 另一本书开始朗读：干净停止。
///
/// 设计参考小浣熊阅读（Aminark/legado-ios，GPL-3.0）`App/Features/Reader/ListeningSessionManager.swift`
/// （commits 43f8278 / 5939d6a）的 attach / detach / reopen 流程，按本仓库的 SpeechController +
/// ChapterLoader 架构改写（不引入其多引擎配置）。
@MainActor
final class ListeningSession: ObservableObject {
    static let shared = ListeningSession()

    /// 全 App 唯一的朗读控制器（锁屏 / 线控 / 正在播放 / 定时停止都挂在它上面）
    let speech = SpeechController()

    /// 正在听的书（nil = 没有听书会话）
    @Published private(set) var book: Book?
    /// 当前可见的阅读页数量（>0 时不显示迷你听书条）
    @Published private(set) var visibleReaders = 0
    /// 点迷你条：请求在顶层重新打开阅读页
    @Published var reopenBook: Book?

    /// 迷你听书条是否显示
    var showsMiniBar: Bool { book != nil && speech.isActive && visibleReaders == 0 }

    private var chapters: [ListeningChapter] = []
    private var loader: ChapterLoader?
    /// 会话开始时这本书是否在书架上（不在书架的书不做「被移出书架即停止」判定）
    private var wasOnShelf = false
    /// 后台取到的正文（只留当前章附近几章）
    private var textCache: [Int: String] = [:]
    private var lastSavedOffset = -1

    /// 前台阅读页挂接（只在阅读页目录加载完成后挂；token 防止旧阅读页的 disappear 摘掉新挂接）
    private struct Attachment {
        let token: UUID
        let bookId: String
        let provider: (Int) async -> String?
        let onChapterChange: (Int) -> Void
    }
    private var attachment: Attachment?

    private weak var bookStore: BookStore?
    private var cancellables: Set<AnyCancellable> = []

    private init() {
        speech.$isActive
            .removeDuplicates()
            .sink { [weak self] active in
                guard !active else { return }
                // 在 willSet 中回调：延到下一拍再清理，读到的是 stop 之后的状态
                Task { @MainActor in self?.speechEnded() }
            }
            .store(in: &cancellables)
        // 后台按字节流保存朗读位置（节流），重新打开阅读页 / 下次进入都回到朗读处
        speech.speakingOffsetSubject
            .sink { [weak self] _ in self?.persistSpokenPosition(force: false) }
            .store(in: &cancellables)
        speech.$isPlaying
            .removeDuplicates()
            .sink { [weak self] playing in
                // willSet 中同步保存：stop() 先置 isPlaying=false 再置 isActive=false，此刻段落 / 偏移仍有效
                if !playing { self?.persistSpokenPosition(force: true) }
            }
            .store(in: &cancellables)
        configureSpeechCallbacks()
    }

    // MARK: - 绑定

    /// App 启动时绑定书架：书被移出书架 / 书源被换掉时停止朗读
    func bind(bookStore: BookStore) {
        guard self.bookStore !== bookStore else { return }
        self.bookStore = bookStore
        bookStore.$books
            .receive(on: DispatchQueue.main)
            .sink { [weak self] books in self?.shelfChanged(books) }
            .store(in: &cancellables)
    }

    func isTracking(bookId: String) -> Bool {
        book?.id == bookId && speech.isActive
    }

    // MARK: - 开始 / 停止

    /// 开始朗读一本书。另一本书正在朗读时先干净停止它（含其定时停止）；
    /// 同一本书「从此处续播」不停止，定时停止继续有效。
    func start(book: Book, chapters: [ListeningChapter], loader: ChapterLoader?,
               chapter: Int, fromOffset offset: Int?) {
        // 与有声书播放互斥：开始朗读先停掉音频
        if AudioSession.shared.isActive { AudioSession.shared.stop() }
        let previousBookID = self.book?.id
        if let current = self.book, current.id != book.id {
            if speech.isActive { speech.stop() }
            clear()
        }
        self.book = book
        self.chapters = chapters
        self.loader = loader
        wasOnShelf = bookStore?.book(id: book.id) != nil
        lastSavedOffset = -1
        speech.bookTitle = book.displayTitle
        speech.chapterCount = chapters.count
        if previousBookID != book.id { speech.artwork = nil }
        speech.start(chapter: chapter, fromOffset: offset)
        loadArtwork(for: book)
    }

    /// 锁屏「正在播放」封面：复用书架封面（CoverService / CoverImageCache，已缓存时几乎零开销）
    private func loadArtwork(for book: Book) {
        let bookID = book.id
        Task { @MainActor [weak self] in
            let (image, _) = await CoverService.shared.cover(for: book)
            guard let self, self.book?.id == bookID, let image else { return }
            self.speech.artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
    }

    /// 迷你条「关闭」
    func stop() {
        speech.stop()
    }

    /// 迷你条点击：重新打开正在听的书（阅读页 load 时定位到朗读处）
    func requestReopen() {
        guard let book else { return }
        persistSpokenPosition(force: true)
        reopenBook = bookStore?.book(id: book.id) ?? book
    }

    // MARK: - 阅读页挂接

    func readerAppeared() { visibleReaders += 1 }

    func readerDisappeared(token: UUID?) {
        visibleReaders = max(0, visibleReaders - 1)
        if let token, attachment?.token == token {
            attachment = nil
            // 离开阅读页：此后进度由会话记录，先把当前朗读位置落盘
            persistSpokenPosition(force: true)
        }
    }

    /// 阅读页目录加载完成后挂接（仅当它就是正在听的书）。阅读页重新加载了目录时同步章节快照与加载器。
    @discardableResult
    func attachReader(bookId: String, chapters: [ListeningChapter], loader: ChapterLoader?,
                      provider: @escaping (Int) async -> String?,
                      onChapterChange: @escaping (Int) -> Void) -> UUID? {
        guard book?.id == bookId, speech.isActive else { return nil }
        if !chapters.isEmpty {
            self.chapters = chapters
            speech.chapterCount = chapters.count
        }
        if let loader { self.loader = loader }
        let token = UUID()
        attachment = Attachment(token: token, bookId: bookId, provider: provider,
                                onChapterChange: onChapterChange)
        return token
    }

    /// 阅读页卸下挂接但仍可见（例如换源后目录重载前）
    func detachProvider(token: UUID?) {
        if let token, attachment?.token == token { attachment = nil }
    }

    // MARK: - SpeechController 回调

    private func configureSpeechCallbacks() {
        speech.chapterTitle = { [weak self] index in self?.chapters[safe: index]?.title ?? "" }
        speech.textProvider = { [weak self] index in
            guard let self else { return nil }
            return await self.text(for: index)
        }
        speech.onChapterChange = { [weak self] index in self?.chapterChanged(index) }
        speech.onChapterReady = { [weak self] index in self?.prefetch(after: index) }
    }

    private func chapterChanged(_ index: Int) {
        lastSavedOffset = -1
        if let attachment, attachment.bookId == book?.id {
            attachment.onChapterChange(index)
            return
        }
        // 后台：会话自己记进度（书架显示 + 下次进入从这一章开始）
        recordShelfProgress(index)
        if let book {
            PagePositionStore.shared.save(bookId: book.id, chapter: index, offset: 0)
        }
    }

    /// 取一章正文：阅读页在前台走阅读页（顺带填它的缓存 / 漫画视频识别），否则会话自己取
    private func text(for index: Int) async -> String? {
        if let attachment, attachment.bookId == book?.id {
            return await attachment.provider(index)
        }
        return await headlessText(index)
    }

    private func headlessText(_ index: Int) async -> String? {
        guard let chapter = chapters[safe: index] else { return "" }
        if let text = chapter.text, !text.isEmpty { return text }
        if chapter.isImagePage { return "" }
        guard let url = chapter.url, !url.isEmpty else { return chapter.text ?? "" }
        if let cached = textCache[index] { return cached }
        guard let loader else { return nil }
        // 章间取下一章时没有声音：申请后台时间，避免抓取途中被系统挂起
        let background = BackgroundTaskBox.begin("legado.listening.chapter")
        defer { background.end() }
        let result = await loader.loadContent(
            index: index, title: chapter.title, url: url, altUrls: chapter.altUrls,
            nextChapterUrl: chapters[safe: index + 1]?.url
        )
        switch result {
        case .text(let text):
            textCache[index] = text
            textCache = textCache.filter { abs($0.key - index) <= 2 }
            return text
        case .comic, .video:
            return ""
        case .failure:
            return nil
        }
    }

    /// 本章开读后预取下一章（写磁盘缓存），章间衔接不必等网络；阅读页在前台时它自己会预取
    private func prefetch(after index: Int) {
        guard attachment == nil, chapters.indices.contains(index + 1),
              chapters[index + 1].text == nil, textCache[index + 1] == nil else { return }
        let next = index + 1
        Task { @MainActor [weak self] in _ = await self?.headlessText(next) }
    }

    // MARK: - 进度

    private func recordShelfProgress(_ index: Int) {
        guard let book, let bookStore else { return }
        if book.supportsRuleReading, let chapter = chapters[safe: index] {
            bookStore.updateProgress(bookID: book.id, chapterIndex: index,
                                     chapterTitle: chapter.rawTitle ?? chapter.title,
                                     totalChapters: chapters.count,
                                     latestChapterTitle: chapters.last?.title)
        } else {
            bookStore.updateProgress(bookID: book.id, chapterIndex: index)
        }
    }

    /// 分页 pageText 中章节标题头长度（与 BookReaderView.ttsHeaderLength 一致：title + "\n\n"）
    func headerLength(_ index: Int) -> Int {
        guard ReaderSettings.shared.showChapterHeader,
              let title = chapters[safe: index]?.title, !title.isEmpty else { return 0 }
        return (title as NSString).length + 2
    }

    /// 阅读页不在前台时，把朗读位置写成「页位置」（页文本坐标 = 标题头 + 正文偏移）
    private func persistSpokenPosition(force: Bool) {
        guard attachment == nil, let book, speech.isActive, !speech.paragraphs.isEmpty else { return }
        let offset = headerLength(speech.chapterIndex) + speech.speakingOffset
        guard force || abs(offset - lastSavedOffset) >= 200 else { return }
        lastSavedOffset = offset
        PagePositionStore.shared.save(bookId: book.id, chapter: speech.chapterIndex, offset: offset)
        recordShelfProgress(speech.chapterIndex)
    }

    // MARK: - 结束

    private func speechEnded() {
        guard !speech.isActive else { return }   // 已被新一轮 start 接上
        clear()
    }

    private func clear() {
        book = nil
        chapters = []
        loader = nil
        textCache = [:]
        attachment = nil
        reopenBook = nil
        lastSavedOffset = -1
    }

    private func shelfChanged(_ books: [Book]) {
        guard let current = book, speech.isActive, wasOnShelf else { return }
        guard let shelf = books.first(where: { $0.id == current.id }) else {
            // 书被移出书架
            speech.stop()
            return
        }
        // 书架上换了书源（长按换源 / 撤销）：旧书源的目录与加载器作废
        if (shelf.sourceId ?? "") != (current.sourceId ?? "") || (shelf.bookUrl ?? "") != (current.bookUrl ?? "") {
            speech.stop()
        }
    }
}

/// beginBackgroundTask 的标识盒子（过期回调与正常结束都只 end 一次）
@MainActor
private final class BackgroundTaskBox {
    private var id: UIBackgroundTaskIdentifier = .invalid

    static func begin(_ name: String) -> BackgroundTaskBox {
        let box = BackgroundTaskBox()
        box.id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak box] in
            MainActor.assumeIsolated { box?.end() }
        }
        return box
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
