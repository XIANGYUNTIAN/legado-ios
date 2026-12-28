import Foundation
import AVFoundation
import MediaPlayer
import Combine
import UIKit

/// 有声书的一集（对应目录里的一个章节）
struct AudioEpisode: Identifiable, Equatable {
    let id: String
    let title: String
    /// 章节地址规则（可能带 `##$##,{webView:true}` 选项）
    let url: String?
    let altUrls: [String]
    let isVolume: Bool
}

/// 有声书进度：按书保存「第几集」与「每集播放到第几秒」。
/// 与阅读进度（Book.lastChapterIndex）分开：同一本书的文本进度与音频进度互不覆盖。
enum AudioProgressStore {
    private static func key(_ bookID: String, _ suffix: String) -> String { "audio.\(suffix).\(bookID)" }

    static func index(bookID: String) -> Int {
        UserDefaults.standard.integer(forKey: key(bookID, "index"))
    }

    static func setIndex(_ index: Int, bookID: String) {
        UserDefaults.standard.set(index, forKey: key(bookID, "index"))
    }

    static func position(bookID: String, episode: Int) -> Double {
        UserDefaults.standard.double(forKey: key(bookID, "pos.\(episode)"))
    }

    static func setPosition(_ seconds: Double, bookID: String, episode: Int) {
        guard seconds.isFinite, seconds >= 0 else { return }
        UserDefaults.standard.set(seconds, forKey: key(bookID, "pos.\(episode)"))
    }

    static func clear(bookID: String) {
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("audio.") && key.hasSuffix(".\(bookID)") {
            defaults.removeObject(forKey: key)
        }
    }
}

/// 全局有声书播放会话（后台播放 / 锁屏控制 / 自动下一集）。
///
/// 与听书（SpeechController）互斥：开始播放音频会停掉朗读，开始朗读会停掉音频。
/// 地址解析顺序：章节直链 → 正文规则结果 → 页面 HTML → WebView 嗅探（includeAudio）。
@MainActor
final class AudioSession: ObservableObject {
    static let shared = AudioSession()

    @Published private(set) var book: Book?
    @Published private(set) var episodes: [AudioEpisode] = []
    @Published private(set) var index = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var position: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var rate: Double = 1.0
    /// 定时停止的截止时间（nil = 未开启）
    @Published private(set) var sleepDeadline: Date?
    /// 播完本集停止
    @Published private(set) var sleepAtEpisodeEnd = false
    /// 正在显示完整播放页的数量（>0 时不显示迷你条）
    @Published private(set) var visiblePlayers = 0

    /// 迷你条是否显示
    var showsMiniBar: Bool { book != nil && visiblePlayers == 0 }
    var isActive: Bool { book != nil }
    var currentEpisode: AudioEpisode? { episodes[safe: index] }

    private var player: AVPlayer?
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var loader: ChapterLoader?
    private var source: BookSource?
    private weak var bookStore: BookStore?
    private var prefetched: [Int: URL] = [:]
    private var loadToken = UUID()
    private var lastPersisted = Date.distantPast
    private var wasPlayingBeforeInterruption = false
    private var artwork: MPMediaItemArtwork?
    private var activeSniffer: WebViewSniffer?
    private var remoteTargets: [(MPRemoteCommand, Any)] = []
    private var cancellables: Set<AnyCancellable> = []

    private enum Keys {
        static let rate = "audio.rateMultiplier"
    }

    private init() {
        let saved = UserDefaults.standard.double(forKey: Keys.rate)
        rate = saved > 0 ? saved : 1.0
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleInterruption(_:)),
            name: AVAudioSession.interruptionNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification, object: nil)
    }

    func bind(bookStore: BookStore) {
        self.bookStore = bookStore
    }

    // MARK: - 开始 / 停止

    /// 开始播放一本书。`index` 为 nil 时从上次保存的集继续。
    func start(book: Book, episodes allEpisodes: [AudioEpisode], index: Int?,
               loader: ChapterLoader?, source: BookSource?) {
        // 与朗读互斥
        if ListeningSession.shared.speech.isActive { ListeningSession.shared.stop() }
        let list = allEpisodes.filter { !$0.isVolume }
        guard !list.isEmpty else {
            self.book = book
            self.episodes = []
            self.errorMessage = "目录为空"
            return
        }
        if self.book?.id != book.id { teardownPlayer() }
        self.book = book
        self.episodes = list
        self.loader = loader
        self.source = source
        self.artwork = nil
        let saved = AudioProgressStore.index(bookID: book.id)
        let start = min(max(0, index ?? saved), list.count - 1)
        loadArtwork()
        load(index: start, autoplay: true)
    }

    /// 停止并清空会话（迷你条「关闭」）
    func stop() {
        persistPosition(force: true)
        teardownPlayer()
        removeRemoteCommands()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        book = nil
        episodes = []
        index = 0
        position = 0
        duration = 0
        isLoading = false
        errorMessage = nil
        sleepDeadline = nil
        sleepAtEpisodeEnd = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: - 播放控制

    func togglePlayPause() {
        isPlaying ? pause() : resume()
    }

    func pause() {
        player?.pause()
        isPlaying = false
        persistPosition(force: true)
        updateNowPlaying()
    }

    func resume() {
        guard let player else { return }
        configureAudioSession()
        player.playImmediately(atRate: Float(rate))
        isPlaying = true
        updateNowPlaying()
    }

    func seek(to seconds: Double) {
        guard let player, seconds.isFinite else { return }
        let target = max(0, min(seconds, duration > 0 ? duration : seconds))
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
        position = target
        persistPosition(force: true)
        updateNowPlaying()
    }

    func skip(by delta: Double) {
        seek(to: position + delta)
    }

    func next() {
        guard index + 1 < episodes.count else { return }
        load(index: index + 1, autoplay: true)
    }

    /// 选集播放
    func play(index newIndex: Int) {
        guard episodes.indices.contains(newIndex) else { return }
        load(index: newIndex, autoplay: true)
    }

    func previous() {
        if position > 5 || index == 0 { seek(to: 0); return }
        load(index: index - 1, autoplay: true)
    }

    func setRate(_ newRate: Double) {
        rate = newRate
        UserDefaults.standard.set(newRate, forKey: Keys.rate)
        if isPlaying { player?.rate = Float(newRate) }
        updateNowPlaying()
    }

    // MARK: - 定时停止

    func setSleep(minutes: Int) {
        sleepAtEpisodeEnd = false
        sleepDeadline = minutes > 0 ? Date().addingTimeInterval(Double(minutes) * 60) : nil
    }

    func setSleepAtEpisodeEnd(_ on: Bool) {
        sleepAtEpisodeEnd = on
        if on { sleepDeadline = nil }
    }

    func cancelSleep() {
        sleepDeadline = nil
        sleepAtEpisodeEnd = false
    }

    // MARK: - 播放页显示状态

    func playerAppeared() { visiblePlayers += 1 }
    func playerDisappeared() { visiblePlayers = max(0, visiblePlayers - 1) }

    // MARK: - 加载

    private func load(index newIndex: Int, autoplay: Bool) {
        guard let book, episodes.indices.contains(newIndex) else { return }
        persistPosition(force: true)
        index = newIndex
        position = 0
        duration = 0
        errorMessage = nil
        isLoading = true
        AudioProgressStore.setIndex(newIndex, bookID: book.id)
        bookStore?.updateProgress(bookID: book.id, chapterIndex: newIndex,
                                  chapterTitle: episodes[newIndex].title,
                                  totalChapters: episodes.count)
        let token = UUID()
        loadToken = token
        let episode = episodes[newIndex]
        Task { [weak self] in
            guard let self else { return }
            let resolved = await self.resolve(episode: episode, index: newIndex)
            guard self.loadToken == token else { return }
            switch resolved {
            case .success(let url):
                let saved = AudioProgressStore.position(bookID: book.id, episode: newIndex)
                let startAt = AudioUrlResolver.resumePosition(saved: saved, duration: 0)
                self.play(url: url, startAt: startAt, autoplay: autoplay)
                self.prefetchNext()
            case .failure(let message):
                self.isLoading = false
                self.isPlaying = false
                self.errorMessage = message
            }
        }
    }

    private enum ResolveResult {
        case success(URL)
        case failure(String)
    }

    private func resolve(episode: AudioEpisode, index epIndex: Int) async -> ResolveResult {
        if let cached = prefetched[epIndex] {
            prefetched[epIndex] = nil
            return .success(cached)
        }
        let raw = episode.url ?? ""
        let (clean, webView) = AudioUrlResolver.parseURLOption(raw)
        let base = book?.bookUrl.flatMap { URLSanitizer.sanitize($0) } ?? source?.bookSourceURL
        if let u = AudioUrlResolver.absolutize(clean, base: base),
           AudioUrlResolver.isAudioURL(u.absoluteString) {
            return .success(u)
        }
        guard let loader, let book else { return .failure("缺少书源加载器") }
        let pageRule = clean.isEmpty ? (book.bookUrl ?? "") : clean
        do {
            let payload = try await loader.loadMediaPayload(
                title: episode.title, url: pageRule,
                nextChapterUrl: episodes[safe: epIndex + 1]?.url)
            if let found = AudioUrlResolver.firstAudioURL(in: payload.raw, base: payload.pageURL)
                ?? AudioUrlResolver.firstAudioURL(in: payload.html, base: payload.pageURL),
               let u = AudioUrlResolver.absolutize(found, base: payload.pageURL) {
                return .success(u)
            }
            // 正文规则返回的是另一张网页（如「制作书源」生成的 iframe 播放器地址 / `@js:baseUrl`）时嗅探那一页
            let rawPage = AudioUrlResolver.parseURLOption(payload.raw).url
            let looksURL = rawPage.hasPrefix("http") || rawPage.hasPrefix("//") || rawPage.hasPrefix("/")
            let rawTarget: URL? = (looksURL && !rawPage.contains("<") && !rawPage.contains("\n"))
                ? AudioUrlResolver.absolutize(rawPage, base: payload.pageURL) : nil
            let target = webView
                ? (AudioUrlResolver.absolutize(clean, base: base) ?? payload.pageURL)
                : (rawTarget ?? payload.pageURL)
            if let u = await sniff(pageURL: target, headers: payload.headers) {
                return .success(u)
            }
            return .failure("没找到音频地址，可能需要在网页里登录或该集已失效")
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    /// 预取下一集地址（切集时秒开）
    private func prefetchNext() {
        let nextIndex = index + 1
        guard episodes.indices.contains(nextIndex), prefetched[nextIndex] == nil else { return }
        let episode = episodes[nextIndex]
        Task { [weak self] in
            guard let self else { return }
            if case .success(let url) = await self.resolve(episode: episode, index: nextIndex) {
                self.prefetched[nextIndex] = url
            }
        }
    }

    private func sniff(pageURL: URL, headers: [String: String]) async -> URL? {
        await withCheckedContinuation { (cont: CheckedContinuation<URL?, Never>) in
            let sniffer = WebViewSniffer()
            activeSniffer = sniffer
            sniffer.sniff(pageURL: pageURL, headers: headers,
                          sourceRegexPattern: source?.ruleContent?.sourceRegex,
                          webJs: source?.ruleContent?.webJs,
                          includeAudio: true,
                          timeout: 15) { [weak self] urls in
                Task { @MainActor in
                    self?.activeSniffer = nil
                    cont.resume(returning: urls.first)
                }
            }
        }
    }

    // MARK: - AVPlayer

    private func play(url: URL, startAt: Double, autoplay: Bool) {
        teardownPlayer()
        let headers = resolvedHeaders()
        let item = MediaAssetFactory.playerItem(url: url, headers: headers)
        let p = AVPlayer(playerItem: item)
        p.automaticallyWaitsToMinimizeStalling = true
        player = p
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
            Task { @MainActor in
                guard let self, self.player?.currentItem === observed else { return }
                switch observed.status {
                case .readyToPlay:
                    self.isLoading = false
                    if startAt > 0 {
                        await p.seek(to: CMTime(seconds: startAt, preferredTimescale: 600),
                                     toleranceBefore: .zero, toleranceAfter: .zero)
                    }
                    if autoplay {
                        p.playImmediately(atRate: Float(self.rate))
                        self.isPlaying = true
                    }
                    self.updateNowPlaying()
                case .failed:
                    self.isLoading = false
                    self.isPlaying = false
                    self.errorMessage = observed.error?.localizedDescription ?? "播放失败"
                default:
                    break
                }
            }
        }
        addTimeObserver(p)
        configureAudioSession()
        installRemoteCommands()
        if autoplay {
            p.playImmediately(atRate: Float(rate))
            isPlaying = true
        }
        updateNowPlaying()
    }

    private func teardownPlayer() {
        if let timeObserver, let player { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        statusObservation?.invalidate()
        statusObservation = nil
        player?.pause()
        player = nil
        isPlaying = false
    }

    private func addTimeObserver(_ p: AVPlayer) {
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = p.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in self?.tick(time) }
        }
    }

    private func tick(_ time: CMTime) {
        guard let player else { return }
        let seconds = time.seconds
        if seconds.isFinite, seconds >= 0 { position = seconds }
        if let d = player.currentItem?.duration.seconds, d.isFinite, d > 0 { duration = d }

        if let deadline = sleepDeadline, Date() >= deadline {
            sleepDeadline = nil
            finishSleep()
            return
        }
        if isPlaying, duration > 0, AudioUrlResolver.isFinished(position: position, duration: duration) {
            if sleepAtEpisodeEnd {
                sleepAtEpisodeEnd = false
                position = duration
                finishSleep()
                return
            }
            if index + 1 < episodes.count {
                load(index: index + 1, autoplay: true)
            } else {
                pause()
                position = duration
            }
            return
        }
        persistPosition(force: false)
        updateNowPlaying()
    }

    /// 定时到点 / 本集结束：停止播放（保存进度）。不在播放页时整段退出（迷你条与锁屏「正在播放」一并消失）；
    /// 播放页开着时只停在原处，避免页面被清空，下次点播放接着听。
    private func finishSleep() {
        pause()
        if visiblePlayers == 0 { stop() }
    }

    private func persistPosition(force: Bool) {
        guard let book else { return }
        let now = Date()
        if !force, now.timeIntervalSince(lastPersisted) < 5 { return }
        lastPersisted = now
        AudioProgressStore.setPosition(position, bookID: book.id, episode: index)
    }

    private func resolvedHeaders() -> [String: String] {
        guard let source else { return [:] }
        let engine = RuleEngine()
        engine.setSource(source)
        if let book { engine.setBook(book) }
        var headers = AnalyzeUrl.sourceHeaders(for: source, engine: engine)
        if headers["Referer"] == nil, headers["referer"] == nil,
           let ref = book?.bookUrl.flatMap { URLSanitizer.sanitize($0) }?.absoluteString {
            headers["Referer"] = ref
        }
        return headers
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [])
        try? session.setActive(true)
    }

    // MARK: - 锁屏 / 线控 / 正在播放

    private func installRemoteCommands() {
        guard remoteTargets.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()
        func add(_ command: MPRemoteCommand, _ action: @escaping @MainActor (AudioSession) -> Void) {
            command.isEnabled = true
            let target = command.addTarget { _ in
                Task { @MainActor in
                    guard AudioSession.shared.isActive else { return }
                    action(AudioSession.shared)
                }
                return .success
            }
            remoteTargets.append((command, target))
        }
        add(center.playCommand) { $0.resume() }
        add(center.pauseCommand) { $0.pause() }
        add(center.togglePlayPauseCommand) { $0.togglePlayPause() }
        add(center.nextTrackCommand) { $0.next() }
        add(center.previousTrackCommand) { $0.previous() }
        add(center.skipForwardCommand) { $0.skip(by: 15) }
        add(center.skipBackwardCommand) { $0.skip(by: -15) }
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: 15)]
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: 15)]
        center.changePlaybackPositionCommand.isEnabled = true
        let seekTarget = center.changePlaybackPositionCommand.addTarget { event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in AudioSession.shared.seek(to: e.positionTime) }
            return .success
        }
        remoteTargets.append((center.changePlaybackPositionCommand, seekTarget))
    }

    private func removeRemoteCommands() {
        for (command, target) in remoteTargets { command.removeTarget(target) }
        remoteTargets.removeAll()
    }

    private func updateNowPlaying() {
        guard let book, let episode = currentEpisode else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: episode.title,
            MPMediaItemPropertyArtist: book.displayTitle,
            MPMediaItemPropertyAlbumTitle: book.author,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? rate : 0,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position
        ]
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func loadArtwork() {
        guard let book else { return }
        let bookID = book.id
        Task { [weak self] in
            let (image, _) = await CoverService.shared.cover(for: book)
            guard let self, self.book?.id == bookID, let image else { return }
            self.artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            self.updateNowPlaying()
        }
    }

    // MARK: - 中断 / 拔耳机

    @objc private func handleInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
        let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionsRaw).contains(.shouldResume)
        Task { @MainActor in
            switch type {
            case .began:
                self.wasPlayingBeforeInterruption = self.isPlaying
                self.pause()
            case .ended:
                let resume = self.wasPlayingBeforeInterruption && shouldResume
                self.wasPlayingBeforeInterruption = false
                if resume, self.isActive { self.resume() }
            @unknown default:
                break
            }
        }
    }

    @objc private func handleRouteChange(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
        // 拔耳机 / 断开蓝牙：暂停，避免外放
        if reason == .oldDeviceUnavailable {
            Task { @MainActor in if self.isPlaying { self.pause() } }
        }
    }
}
