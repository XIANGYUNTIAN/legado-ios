import Foundation
import Combine
import AVFoundation
import MediaPlayer

/// 听书控制器（P2：系统朗读）
///
/// - 正文按段落切分，逐段朗读，读完自动衔接下一章（参考小浣熊 / 六阅的听书流程）；
/// - 可从当前阅读位置（章内字符偏移）开始朗读，长段落从页首字开始读；
/// - 后台播放 + 锁屏 / 耳机线控（播放、暂停、上一章、下一章）+ 正在播放信息；
/// - 语速（0.5×–2.0×）、音色、定时停止，设置持久化到 UserDefaults；
/// - 来电等音频中断自动暂停，中断结束且系统允许时自动恢复。
@MainActor
final class SpeechController: NSObject, ObservableObject {
    // MARK: 状态
    @Published private(set) var isActive = false
    /// 播放意图（UI 显示用）：加载章节期间若用户想继续听，也为 true
    @Published private(set) var isPlaying = false
    @Published private(set) var isLoading = false
    @Published private(set) var chapterIndex = 0
    @Published private(set) var paragraphIndex = 0
    @Published private(set) var paragraphs: [String] = []
    /// 各段在章节正文中的起始位置（UTF-16 偏移，与分页 NSRange 同坐标）；注入的标题段为 0
    private(set) var paragraphOffsets: [Int] = []
    /// paragraphs[0] 是否为额外注入的章节标题（正文本身不含）
    @Published private(set) var titleInjected = false
    /// 章节正文加载失败（网络 / 书源错误）：停在该章并暂停，点播放重试本章（不再连跳后续章节）
    @Published private(set) var loadFailure: String?
    /// 定时停止的截止时间（只在设置 / 取消时发布一次；倒计时由 SpeechPlayerBar 用 TimelineView 自行渲染，
    /// 避免每秒发布导致整个阅读页 body 重算）
    @Published private(set) var sleepDeadline: Date?
    /// 定时停止在暂停期间冻结的剩余秒数（暂停时倒计时同步暂停，恢复播放后按剩余时间继续；
    /// 与 sleepDeadline 互斥：运行中只有 deadline，暂停中只有 remaining）
    @Published private(set) var sleepPausedRemaining: TimeInterval?
    /// 「本章结束停止」：读完当前章最后一段即暂停（与按时长定时互斥）
    @Published private(set) var sleepAtChapterEnd = false
    /// 是否设置了定时停止（运行中或暂停中，或本章结束停止）
    var hasSleepTimer: Bool { sleepDeadline != nil || sleepPausedRemaining != nil || sleepAtChapterEnd }
    /// 「自定义定时」输入框（菜单里点「自定义…」后由宿主视图弹出）
    @Published var customSleepPromptShown = false

    /// 段内朗读进度（章内 UTF-16 偏移）。不走 @Published：按约 40 字节流发布，
    /// 阅读器用 onReceive 跟页，不触发整页重算。
    let speakingOffsetSubject = PassthroughSubject<Int, Never>()

    // MARK: 设置
    @Published var rateMultiplier: Double {
        didSet {
            UserDefaults.standard.set(rateMultiplier, forKey: Keys.rate)
            restartCurrentParagraphIfPlaying()
        }
    }
    @Published var voiceIdentifier: String? {
        didSet {
            UserDefaults.standard.set(voiceIdentifier, forKey: Keys.voice)
            restartCurrentParagraphIfPlaying()
        }
    }

    // MARK: 数据源（由 ListeningSession 注入；阅读页在前台时经会话转给阅读页）
    var bookTitle = ""
    /// 锁屏 / 控制中心「正在播放」封面（书封面；没有则不显示）
    var artwork: MPMediaItemArtwork? {
        didSet { updateNowPlaying() }
    }
    var chapterCount = 0
    var chapterTitle: (Int) -> String = { _ in "" }
    /// 章节正文：nil 表示**加载失败**（暂停在该章，可重试）；空串表示本章无可读文本（跳到下一章）
    var textProvider: (Int) async -> String? = { _ in "" }
    var onChapterChange: (Int) -> Void = { _ in }
    /// 一章正文已就绪并开始朗读（会话据此预取下一章、记录进度）
    var onChapterReady: (Int) -> Void = { _ in }

    private let synthesizer = AVSpeechSynthesizer()
    private var sleepTimer: Timer?
    /// 定时进行中每 30 秒刷新一次锁屏信息（剩余时间）
    private var sleepTicker: Timer?
    /// 到点后等句末再暂停（最多 windDownLimit 秒）
    private var sleepWindingDown = false
    private var windDownTimer: Timer?
    private var windDownFromLocation = 0
    /// 「本章结束停止」停在章尾：恢复播放时直接进下一章
    private var resumeAtNextChapter = false
    /// 章节加载代号：加载期间切章 / 停止后，过期的加载结果被丢弃
    private var loadToken = 0
    /// 用户的播放意图：暂停置 false。章节加载完成后只有为 true 才开读（#11）
    private var wantsPlaying = false
    /// 当前正在朗读的 utterance；didFinish / willSpeak 回调按对象身份比对，过滤过期回调（#12）
    private var currentUtterance: AVSpeechUtterance?
    /// 当前 utterance 在段内的起点（从页中间开始读、或改语速从读到处重读时 > 0）
    private var utteranceBase = 0
    /// 当前 utterance 已读到的位置（相对 utterance 字符串，UTF-16）
    private var spokenLocation = 0
    /// 最近一次发布的段内偏移（节流用）
    private var lastPublishedOffset = Int.min
    /// 首次加载时从段内该位置开始读（start(chapter:fromOffset:) 用）
    private var pendingStartOffset: Int?
    /// 音频中断开始时是否在播放（中断结束且 shouldResume 时恢复）
    private var wasPlayingBeforeInterruption = false

    /// 段内跟页节流：每前进约这么多个字发布一次
    private static let followStride = 40

    /// 锁屏 / 耳机线控全局只注册一次（多个阅读页实例共用），命令转发到当前活动的控制器
    private static weak var activeController: SpeechController?
    private static var remoteTargets: [(MPRemoteCommand, Any)] = []

    private enum Keys {
        static let rate = "tts.rateMultiplier"
        static let voice = "tts.voiceIdentifier"
    }

    var currentParagraph: String { paragraphs[safe: paragraphIndex] ?? "" }
    /// 当前段在章节正文中的 UTF-16 偏移
    var currentOffset: Int { paragraphOffsets[safe: paragraphIndex] ?? 0 }
    /// 正在朗读的位置（章内 UTF-16 偏移，精确到字）：段起点 + 段内起读点 + 已读位置。
    /// 注入的标题段不在正文中，固定为 0。
    var speakingOffset: Int {
        if titleInjected && paragraphIndex == 0 { return 0 }
        return currentOffset + utteranceBase + spokenLocation
    }

    override init() {
        let savedRate = UserDefaults.standard.double(forKey: Keys.rate)
        rateMultiplier = savedRate > 0 ? savedRate : 1.0
        voiceIdentifier = UserDefaults.standard.string(forKey: Keys.voice)
        super.init()
        synthesizer.delegate = self
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleInterruption(_:)),
            name: AVAudioSession.interruptionNotification, object: nil)
    }

    /// 可选的中文音色（无中文音色时列出全部）
    static var availableVoices: [AVSpeechSynthesisVoice] {
        let all = AVSpeechSynthesisVoice.speechVoices()
        let zh = all.filter { $0.language.hasPrefix("zh") }
        return (zh.isEmpty ? all : zh).sorted { lhs, rhs in
            if lhs.quality != rhs.quality { return lhs.quality.rawValue > rhs.quality.rawValue }
            return lhs.name < rhs.name
        }
    }

    // MARK: - 控制

    func start(chapter: Int) {
        start(chapter: chapter, fromOffset: nil)
    }

    /// 从章内某个正文偏移（UTF-16，不含阅读器注入的章节标题头）开始朗读；nil / 0 为章首。
    /// 选中「偏移落在其范围内」的段落，并从段内该字开始读（#10）。
    func start(chapter: Int, fromOffset offset: Int?) {
        isActive = true
        wantsPlaying = true
        isPlaying = true
        Self.activeController = self
        configureAudioSession()
        Self.installRemoteCommandsIfNeeded()
        if let offset, offset > 0 {
            pendingStartOffset = offset
        } else {
            pendingStartOffset = nil
        }
        loadChapter(chapter, paragraph: 0)
    }

    func togglePlayPause() {
        if isPlaying { pause() } else { resume() }
    }

    func pause() {
        guard isActive, wantsPlaying || isPlaying else { return }
        // 到点后等句末期间用户自己按了暂停：定时就此结束，恢复后不再被补一刀
        if sleepWindingDown { cancelSleepTimer() }
        wantsPlaying = false
        if synthesizer.isSpeaking && !synthesizer.isPaused {
            synthesizer.pauseSpeaking(at: .word)
        }
        isPlaying = false
        // 暂停即冻结定时停止的倒计时（参考小浣熊 0.1.27：暂停后倒计时不应继续走完把书停掉）
        pauseSleepCountdown()
        updateNowPlaying()
    }

    func resume() {
        guard isActive else { return }
        wantsPlaying = true
        Self.activeController = self
        configureAudioSession()
        if synthesizer.isPaused, currentUtterance != nil {
            synthesizer.continueSpeaking()
            isPlaying = true
            resumeSleepCountdown()
        } else if !isLoading, paragraphs.isEmpty {
            // 本章加载失败后点播放：重新加载本章
            isPlaying = true
            resumeSleepCountdown()
            loadChapter(chapterIndex, paragraph: 0)
        } else if isLoading {
            // 章节还在加载：只记录意图，加载完成后开读
            isPlaying = true
            resumeSleepCountdown()
        } else if resumeAtNextChapter {
            // 「本章结束停止」停在章尾：接着读下一章
            resumeAtNextChapter = false
            isPlaying = true
            nextChapter()
        } else {
            // 加载期间暂停过（保留了段内起读点）或段尾间隙暂停：从记录的位置接着读
            speakCurrent(from: utteranceBase + spokenLocation)
        }
        updateNowPlaying()
    }

    func stop() {
        loadToken += 1
        wantsPlaying = false
        pendingStartOffset = nil
        currentUtterance = nil
        synthesizer.stopSpeaking(at: .immediate)
        isPlaying = false
        isActive = false
        isLoading = false
        loadFailure = nil
        cancelSleepTimer()
        if Self.activeController === self || Self.activeController == nil {
            Self.activeController = nil
            Self.removeRemoteCommands()
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func nextParagraph() {
        if paragraphIndex + 1 < paragraphs.count {
            paragraphIndex += 1
            speakCurrent()
        } else {
            nextChapter()
        }
    }

    func previousParagraph() {
        guard paragraphIndex > 0 else { return }
        paragraphIndex -= 1
        speakCurrent()
    }

    func nextChapter() {
        guard chapterIndex + 1 < chapterCount else {
            stop()
            return
        }
        loadChapter(chapterIndex + 1, paragraph: 0)
    }

    func previousChapter() {
        guard chapterIndex > 0 else { return }
        loadChapter(chapterIndex - 1, paragraph: 0)
    }

    /// 定时停止：minutes 为 nil 取消。只发布一次截止时间，到点由一次性 Timer 停止。
    /// 暂停状态下设置：只记录时长，恢复播放时才开始倒计时。
    func setSleepTimer(minutes: Int?) {
        cancelSleepTimer()
        defer { updateNowPlaying() }
        guard let minutes, minutes > 0 else { return }
        let interval = TimeInterval(minutes * 60)
        if isActive && !isPlaying {
            sleepPausedRemaining = interval
        } else {
            scheduleSleepTimer(after: interval)
        }
    }

    /// 本章结束停止：读完当前章最后一段暂停（手动切章不触发；跨章后自动作用于新的当前章）
    func setSleepAtChapterEnd() {
        cancelSleepTimer()
        sleepAtChapterEnd = true
        updateNowPlaying()
    }

    private func scheduleSleepTimer(after interval: TimeInterval) {
        sleepTimer?.invalidate()
        sleepDeadline = Date().addingTimeInterval(interval)
        let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.sleepTimerFired() }
        }
        RunLoop.main.add(timer, forMode: .common)
        sleepTimer = timer
        startSleepTicker()
    }

    private func startSleepTicker() {
        sleepTicker?.invalidate()
        let ticker = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateNowPlaying() }
        }
        RunLoop.main.add(ticker, forMode: .common)
        sleepTicker = ticker
    }

    /// 暂停：记录剩余时间并停掉 Timer（倒计时冻结）
    private func pauseSleepCountdown() {
        guard let deadline = sleepDeadline else { return }
        sleepTimer?.invalidate()
        sleepTimer = nil
        sleepTicker?.invalidate()
        sleepTicker = nil
        sleepDeadline = nil
        sleepPausedRemaining = max(0, deadline.timeIntervalSinceNow)
    }

    /// 恢复播放（含暂停中点上一段 / 下一段直接开读）：按剩余时间继续倒计时；剩余已耗尽则立即停止
    private func resumeSleepCountdown() {
        guard let remaining = sleepPausedRemaining else { return }
        sleepPausedRemaining = nil
        if remaining <= 0.5 {
            // 暂停时已到点、用户又主动点了播放：定时作废，按用户意愿继续读
            updateNowPlaying()
        } else {
            scheduleSleepTimer(after: remaining)
        }
    }

    // MARK: - 内部

    private func sleepTimerFired() {
        guard let deadline = sleepDeadline else { return }
        if deadline.timeIntervalSinceNow <= 0.5 {
            beginSleepWindDown()
        } else {
            // Timer 提前触发（极少见）：按剩余时间补一次
            scheduleSleepTimer(after: deadline.timeIntervalSinceNow)
        }
    }

    private func cancelSleepTimer() {
        sleepTimer?.invalidate()
        sleepTimer = nil
        sleepTicker?.invalidate()
        sleepTicker = nil
        windDownTimer?.invalidate()
        windDownTimer = nil
        sleepWindingDown = false
        if sleepDeadline != nil { sleepDeadline = nil }
        if sleepPausedRemaining != nil { sleepPausedRemaining = nil }
        if sleepAtChapterEnd { sleepAtChapterEnd = false }
    }

    /// 到点：不在半个字上掐断——读到句末（或本段读完）再暂停，最多再等 windDownLimit 秒
    private func beginSleepWindDown() {
        sleepTimer?.invalidate()
        sleepTimer = nil
        sleepDeadline = nil
        guard isPlaying, currentUtterance != nil else {
            finishSleep()
            return
        }
        sleepWindingDown = true
        windDownFromLocation = spokenLocation
        windDownTimer?.invalidate()
        let t = Timer(timeInterval: ListeningSleepPolicy.windDownLimit, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.finishSleep() }
        }
        RunLoop.main.add(t, forMode: .common)
        windDownTimer = t
    }

    /// 定时结束：清掉定时并暂停（保留朗读位置，醒来点播放接着读；锁屏显示已暂停）
    private func finishSleep(atSentenceStart: Bool = false) {
        cancelSleepTimer()
        // 句末触发时下一句刚要开口：立即暂停，恢复时从这句句首接着读
        if atSentenceStart, synthesizer.isSpeaking, !synthesizer.isPaused {
            synthesizer.pauseSpeaking(at: .immediate)
        }
        if isActive { pause() }
        updateNowPlaying()
    }

    private func loadChapter(_ index: Int, paragraph: Int) {
        loadToken += 1
        resumeAtNextChapter = false
        currentUtterance = nil
        synthesizer.stopSpeaking(at: .immediate)
        chapterIndex = index
        paragraphIndex = paragraph
        paragraphs = []
        paragraphOffsets = []
        titleInjected = false
        utteranceBase = 0
        spokenLocation = 0
        isLoading = true
        loadFailure = nil
        onChapterChange(index)
        let token = loadToken
        Task { @MainActor in
            let loaded = await textProvider(index)
            guard token == loadToken, isActive else { return }
            isLoading = false
            guard let text = loaded else {
                // 加载失败：不连跳后续章节（离线 / 书源故障时会一路跳到书尾），暂停在本章等用户重试
                loadFailure = "「\(chapterTitle(index))」加载失败，点播放重试"
                wantsPlaying = false
                isPlaying = false
                pauseSleepCountdown()
                updateNowPlaying()
                return
            }
            let split = Self.splitParagraphsWithOffsets(text)
            let parts = split.map { $0.text }
            // 空章节 / 抓取失败：跳到下一章，避免卡住
            if parts.isEmpty || text.hasPrefix("加载失败") {
                pendingStartOffset = nil
                if index + 1 < chapterCount {
                    loadChapter(index + 1, paragraph: 0)
                } else {
                    stop()
                }
                return
            }
            let title = chapterTitle(index).trimmingCharacters(in: .whitespacesAndNewlines)
            let inject = !(title.isEmpty || parts.first == title)
            titleInjected = inject
            let offsets = split.map({ $0.offset })
            paragraphOffsets = inject ? [0] + offsets : offsets
            paragraphs = inject ? [title] + parts : parts
            paragraphIndex = min(paragraph, paragraphs.count - 1)
            onChapterReady(index)

            // 从阅读位置开始：找「范围包含该偏移」的段（最后一个起点 ≤ 偏移的正文段），段内从该字开始
            var startBase = 0
            if let startOffset = pendingStartOffset {
                pendingStartOffset = nil
                // 纯逻辑见 ScrollListeningPosition.startParagraph（tools/listening_follow_harness 覆盖：
                // 段首缩进、空行、段尾之后、注入标题等）
                if let start = ScrollListeningPosition.startParagraph(
                    offsets: paragraphOffsets,
                    lengths: paragraphs.map { ($0 as NSString).length },
                    firstBody: inject ? 1 : 0,
                    startOffset: startOffset) {
                    paragraphIndex = start.index
                    startBase = start.intra
                }
            }

            if wantsPlaying {
                speakCurrent(from: startBase)
            } else {
                // 加载期间用户按了暂停：停在这里，恢复时从该段读（#11）
                utteranceBase = startBase
                spokenLocation = 0
                isPlaying = false
                updateNowPlaying()
            }
        }
    }

    /// 朗读当前段；from 为段内起读位置（UTF-16）
    private func speakCurrent(from base: Int = 0) {
        guard isActive, paragraphs.indices.contains(paragraphIndex) else { return }
        let paragraph = paragraphs[paragraphIndex] as NSString
        let safeBase = (base > 0 && base < paragraph.length) ? base : 0
        // 段内起点对齐到完整字符（避免切开代理对）
        let aligned = safeBase > 0 ? paragraph.rangeOfComposedCharacterSequence(at: safeBase).location : 0
        let text = aligned > 0 ? paragraph.substring(from: aligned) : paragraphs[paragraphIndex]

        wantsPlaying = true
        resumeAtNextChapter = false
        currentUtterance = nil
        synthesizer.stopSpeaking(at: .immediate)
        let utterance = AVSpeechUtterance(string: text)
        let rate = AVSpeechUtteranceDefaultSpeechRate * Float(rateMultiplier)
        utterance.rate = min(max(rate, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
        if let id = voiceIdentifier, let voice = AVSpeechSynthesisVoice(identifier: id) {
            utterance.voice = voice
        } else {
            utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        }
        utterance.postUtteranceDelay = 0.05
        // 定时快到点：新起的每段逐步调低音量（渐弱入睡）
        utterance.volume = ListeningSleepPolicy.volume(remaining: sleepDeadline?.timeIntervalSinceNow)
        utteranceBase = aligned
        spokenLocation = 0
        lastPublishedOffset = speakingOffset
        currentUtterance = utterance
        synthesizer.speak(utterance)
        isPlaying = true
        // 暂停中点上一段 / 下一段会直接开读：倒计时必须随之恢复，否则停在暂停时的剩余值不再走（冻结）
        resumeSleepCountdown()
        updateNowPlaying()
    }

    private func restartCurrentParagraphIfPlaying() {
        guard isActive, isPlaying, !isLoading else { return }
        // 改语速 / 音色：从已读到处接着读，而不是回到段首
        speakCurrent(from: utteranceBase + spokenLocation)
    }

    fileprivate func utteranceFinished(_ ref: UtteranceRef) {
        guard let current = currentUtterance, current === ref.utterance else { return }
        currentUtterance = nil
        guard isActive else { return }
        if wantsPlaying, sleepWindingDown || (sleepAtChapterEnd && paragraphIndex + 1 >= paragraphs.count) {
            // 定时到点后本段读完 / 本章最后一段读完：停在下一段段首（恢复时从下一段读）
            if paragraphIndex + 1 < paragraphs.count {
                paragraphIndex += 1
                utteranceBase = 0
                spokenLocation = 0
            } else {
                resumeAtNextChapter = chapterIndex + 1 < chapterCount
            }
            wantsPlaying = false
            isPlaying = false
            cancelSleepTimer()
            updateNowPlaying()
            return
        }
        if wantsPlaying {
            nextParagraph()
        } else if paragraphIndex + 1 < paragraphs.count {
            // 段尾间隙里按了暂停：本段已读完，恢复时从下一段读
            paragraphIndex += 1
            utteranceBase = 0
            spokenLocation = 0
        }
    }

    fileprivate func willSpeak(_ ref: UtteranceRef, location: Int) {
        guard let current = currentUtterance, current === ref.utterance else { return }
        if sleepWindingDown,
           ListeningSleepPolicy.crossedSentenceEnd(text: current.speechString, from: windDownFromLocation, to: location) {
            spokenLocation = location
            finishSleep(atSentenceStart: true)
            return
        }
        spokenLocation = location
        let offset = speakingOffset
        if abs(offset - lastPublishedOffset) >= Self.followStride {
            lastPublishedOffset = offset
            speakingOffsetSubject.send(offset)
        }
    }

    /// 按行切段并记录每段起始 UTF-16 偏移；纯标点 / 空白段不朗读
    static func splitParagraphsWithOffsets(_ text: String) -> [(text: String, offset: Int)] {
        let ns = text as NSString
        var result: [(text: String, offset: Int)] = []
        let trimSet = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\u{3000}"))
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: .byLines) { sub, range, _, _ in
            guard let sub else { return }
            let line = sub.trimmingCharacters(in: trimSet)
            guard line.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else { return }
            // 跳过行首缩进，偏移落在正文第一个字上
            var lead = 0
            for scalar in sub.unicodeScalars {
                if trimSet.contains(scalar) { lead += String(scalar).utf16.count } else { break }
            }
            result.append((line, range.location + lead))
        }
        return result
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [])
        try? session.setActive(true)
    }

    @objc private func handleInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
        let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionsRaw).contains(.shouldResume)
        Task { @MainActor in
            switch type {
            case .began:
                self.wasPlayingBeforeInterruption = self.isActive && self.wantsPlaying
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

    // MARK: - 锁屏 / 线控

    private static func installRemoteCommandsIfNeeded() {
        guard remoteTargets.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()
        func add(_ command: MPRemoteCommand, _ action: @escaping @MainActor (SpeechController) -> Void) {
            command.isEnabled = true
            let target = command.addTarget { _ in
                Task { @MainActor in
                    if let controller = SpeechController.activeController { action(controller) }
                }
                return .success
            }
            remoteTargets.append((command, target))
        }
        add(center.playCommand) { $0.resume() }
        add(center.pauseCommand) { $0.pause() }
        add(center.togglePlayPauseCommand) { $0.togglePlayPause() }
        add(center.nextTrackCommand) { $0.nextChapter() }
        add(center.previousTrackCommand) { $0.previousChapter() }
    }

    private static func removeRemoteCommands() {
        for (command, target) in remoteTargets {
            command.removeTarget(target)
        }
        remoteTargets.removeAll()
    }

    private func updateNowPlaying() {
        guard isActive else { return }
        // 锁屏 / 控制中心：书名后附定时状态（剩余时间 / 本章结束停止）
        var artistLine = bookTitle
        if let note = ListeningSleepPolicy.lockScreenNote(
            deadlineRemaining: sleepDeadline?.timeIntervalSinceNow,
            pausedRemaining: sleepPausedRemaining,
            atChapterEnd: sleepAtChapterEnd) {
            artistLine = bookTitle.isEmpty ? "⏾ \(note)" : "\(bookTitle) · ⏾ \(note)"
        }
        // 不再把「段数」冒充秒数填进时长 / 已播放时间；用章节序号表示进度
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: chapterTitle(chapterIndex),
            MPMediaItemPropertyArtist: artistLine,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]
        if chapterCount > 0 {
            info[MPNowPlayingInfoPropertyChapterNumber] = chapterIndex
            info[MPNowPlayingInfoPropertyChapterCount] = chapterCount
        }
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }
}

/// 把 utterance 引用带回主线程做身份比对（=== 当前 utterance）
private struct UtteranceRef: @unchecked Sendable {
    let utterance: AVSpeechUtterance
}

extension SpeechController: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let ref = UtteranceRef(utterance: utterance)
        Task { @MainActor in self.utteranceFinished(ref) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       willSpeakRangeOfSpeechString characterRange: NSRange,
                                       utterance: AVSpeechUtterance) {
        let ref = UtteranceRef(utterance: utterance)
        let location = characterRange.location
        Task { @MainActor in self.willSpeak(ref, location: location) }
    }
}
