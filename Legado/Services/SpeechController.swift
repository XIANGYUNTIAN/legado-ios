import Foundation
import AVFoundation
import MediaPlayer

/// 听书控制器（P2：系统朗读）
///
/// - 正文按段落切分，逐段朗读，读完自动衔接下一章（参考小浣熊 / 六阅的听书流程）；
/// - 后台播放 + 锁屏 / 耳机线控（播放、暂停、上一章、下一章）+ 正在播放信息；
/// - 语速（0.5×–2.0×）、音色、定时停止，设置持久化到 UserDefaults；
/// - 来电等音频中断自动暂停。
@MainActor
final class SpeechController: NSObject, ObservableObject {
    // MARK: 状态
    @Published private(set) var isActive = false
    @Published private(set) var isPlaying = false
    @Published private(set) var isLoading = false
    @Published private(set) var chapterIndex = 0
    @Published private(set) var paragraphIndex = 0
    @Published private(set) var paragraphs: [String] = []
    /// 各段在章节正文中的起始位置（UTF-16 偏移，与分页 NSRange 同坐标）；注入的标题段为 0
    private(set) var paragraphOffsets: [Int] = []
    /// paragraphs[0] 是否为额外注入的章节标题（正文本身不含）
    @Published private(set) var titleInjected = false
    @Published private(set) var sleepRemaining: TimeInterval?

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

    // MARK: 数据源（由阅读器注入）
    var bookTitle = ""
    var chapterCount = 0
    var chapterTitle: (Int) -> String = { _ in "" }
    var textProvider: (Int) async -> String = { _ in "" }
    var onChapterChange: (Int) -> Void = { _ in }

    private let synthesizer = AVSpeechSynthesizer()
    private var sleepDeadline: Date?
    private var sleepTimer: Timer?
    /// 主动 stop / 切段时会收到 didCancel，用代号过滤掉过期回调
    private var utteranceToken = 0
    private var remoteCommandsInstalled = false

    private enum Keys {
        static let rate = "tts.rateMultiplier"
        static let voice = "tts.voiceIdentifier"
    }

    var currentParagraph: String { paragraphs[safe: paragraphIndex] ?? "" }
    /// 当前段在章节正文中的 UTF-16 偏移（阅读器跟页用）
    var currentOffset: Int { paragraphOffsets[safe: paragraphIndex] ?? 0 }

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
        isActive = true
        configureAudioSession()
        installRemoteCommandsIfNeeded()
        loadChapter(chapter, paragraph: 0)
    }

    func togglePlayPause() {
        if isPlaying { pause() } else { resume() }
    }

    func pause() {
        guard isPlaying else { return }
        if synthesizer.isSpeaking {
            synthesizer.pauseSpeaking(at: .word)
        }
        isPlaying = false
        updateNowPlaying()
    }

    func resume() {
        guard isActive else { return }
        configureAudioSession()
        if synthesizer.isPaused {
            synthesizer.continueSpeaking()
            isPlaying = true
        } else {
            speakCurrent()
        }
        updateNowPlaying()
    }

    func stop() {
        utteranceToken += 1
        synthesizer.stopSpeaking(at: .immediate)
        isPlaying = false
        isActive = false
        isLoading = false
        cancelSleepTimer()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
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

    /// 定时停止：minutes 为 nil 取消
    func setSleepTimer(minutes: Int?) {
        cancelSleepTimer()
        guard let minutes, minutes > 0 else { return }
        sleepDeadline = Date().addingTimeInterval(TimeInterval(minutes * 60))
        sleepRemaining = TimeInterval(minutes * 60)
        sleepTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tickSleepTimer() }
        }
    }

    // MARK: - 内部

    private func tickSleepTimer() {
        guard let deadline = sleepDeadline else { return }
        let remaining = deadline.timeIntervalSinceNow
        if remaining <= 0 {
            stop()
        } else {
            sleepRemaining = remaining
        }
    }

    private func cancelSleepTimer() {
        sleepTimer?.invalidate()
        sleepTimer = nil
        sleepDeadline = nil
        sleepRemaining = nil
    }

    private func loadChapter(_ index: Int, paragraph: Int) {
        utteranceToken += 1
        synthesizer.stopSpeaking(at: .immediate)
        chapterIndex = index
        paragraphIndex = paragraph
        paragraphs = []
        paragraphOffsets = []
        titleInjected = false
        isLoading = true
        onChapterChange(index)
        let token = utteranceToken
        Task { @MainActor in
            let text = await textProvider(index)
            guard token == utteranceToken, isActive else { return }
            isLoading = false
            let split = Self.splitParagraphsWithOffsets(text)
            let parts = split.map { $0.text }
            // 空章节 / 抓取失败：跳到下一章，避免卡住
            if parts.isEmpty || text.hasPrefix("加载失败") {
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
            speakCurrent()
        }
    }

    private func speakCurrent() {
        guard isActive, paragraphs.indices.contains(paragraphIndex) else { return }
        utteranceToken += 1
        synthesizer.stopSpeaking(at: .immediate)
        let utterance = AVSpeechUtterance(string: paragraphs[paragraphIndex])
        let base = AVSpeechUtteranceDefaultSpeechRate
        let scaled = base * Float(rateMultiplier)
        utterance.rate = min(max(scaled, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
        if let id = voiceIdentifier, let voice = AVSpeechSynthesisVoice(identifier: id) {
            utterance.voice = voice
        } else {
            utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        }
        utterance.postUtteranceDelay = 0.05
        currentToken = utteranceToken
        synthesizer.speak(utterance)
        isPlaying = true
        updateNowPlaying()
    }

    /// 当前正在朗读的段落代号（didFinish 回调比对用）
    private var currentToken = 0

    private func restartCurrentParagraphIfPlaying() {
        guard isActive, isPlaying else { return }
        speakCurrent()
    }

    fileprivate func utteranceFinished() {
        guard isActive, isPlaying, currentToken == utteranceToken else { return }
        nextParagraph()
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
        Task { @MainActor in
            if type == .began { self.pause() }
        }
    }

    private func installRemoteCommandsIfNeeded() {
        guard !remoteCommandsInstalled else { return }
        remoteCommandsInstalled = true
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resume() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.nextChapter() }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.previousChapter() }
            return .success
        }
    }

    private func updateNowPlaying() {
        guard isActive else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: chapterTitle(chapterIndex),
            MPMediaItemPropertyArtist: bookTitle,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]
        if !paragraphs.isEmpty {
            info[MPMediaItemPropertyPlaybackDuration] = Double(paragraphs.count)
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = Double(paragraphIndex)
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }
}

extension SpeechController: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.utteranceFinished() }
    }
}
