import Foundation

/// 听书定时停止的纯逻辑（tools/listening_follow_harness 覆盖）：预设、自定义输入、渐弱音量、
/// 到点后等句末再停、剩余时间文案（听书面板 / 锁屏）。
enum ListeningSleepPolicy {
    /// 菜单预设（分钟）
    static let presets = [15, 30, 60, 90]
    /// 自定义分钟上限（10 小时）
    static let maxCustomMinutes = 600
    /// 到点前多少秒开始渐弱（新起的每一段音量按剩余比例降低）
    static let fadeWindow: TimeInterval = 45
    /// 渐弱最低音量
    static let minVolume: Float = 0.35
    /// 到点后最多再读多久等句末（秒），超过直接在词边界退出听书
    static let windDownLimit: TimeInterval = 12

    /// 自定义输入：「45」「45分钟」「1.5小时」「1小时30分」→ 分钟；不合法返回 nil
    static func parseCustomMinutes(_ raw: String) -> Int? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "")
            .lowercased()
        guard !s.isEmpty else { return nil }
        var total: Double = 0
        var matched = false
        if let r = s.range(of: #"^([0-9]+(?:\.[0-9]+)?)(小时|hr|h|时)"#, options: .regularExpression) {
            let num = s[r].prefix { "0123456789.".contains($0) }
            total += (Double(num) ?? 0) * 60
            matched = true
            let rest = String(s[r.upperBound...])
            if !rest.isEmpty {
                guard let m = rest.range(of: #"^([0-9]+)(分钟|分|min|m)?$"#, options: .regularExpression) else { return nil }
                let n = rest[m].prefix { "0123456789".contains($0) }
                total += Double(n) ?? 0
            }
        } else if let r = s.range(of: #"^([0-9]+)(分钟|分|min|m)?$"#, options: .regularExpression) {
            let n = s[r].prefix { "0123456789".contains($0) }
            total = Double(n) ?? 0
            matched = true
        }
        guard matched else { return nil }
        let minutes = Int(total.rounded())
        guard minutes >= 1, minutes <= maxCustomMinutes else { return nil }
        return minutes
    }

    /// 新起一段时的朗读音量：距到点 > fadeWindow 为 1，之后线性降到 minVolume
    static func volume(remaining: TimeInterval?) -> Float {
        guard let remaining, remaining < fadeWindow else { return 1 }
        let ratio = max(0, remaining) / fadeWindow
        return max(minVolume, Float(ratio))
    }

    /// 到点后等句末：utterance 文本里 [from, to) 是否含句末标点（。！？…；!?;\n）
    static func crossedSentenceEnd(text: String, from: Int, to: Int) -> Bool {
        let ns = text as NSString
        let lo = max(0, min(from, ns.length)), hi = max(lo, min(to, ns.length))
        guard hi > lo else { return false }
        let enders = Set("。！？!?；;…\n".utf16)
        for i in lo..<hi where enders.contains(ns.character(at: i)) { return true }
        return false
    }

    /// 定时到点（或「本章结束停止」）后的收尾：始终是退出听书（停止朗读、收起听书条与锁屏），
    /// 不是暂停。保存的朗读位置由这里给出。
    enum StopPoint: Equatable {
        /// 本段读完：位置记在下一段段首
        case nextParagraph(Int)
        /// 本章最后一段读完：位置记在章尾
        case chapterEnd
    }

    /// 到点后等句末期间读完了一段（或本章结束停止时读完最后一段）
    static func stopPointAfterParagraph(index: Int, count: Int) -> StopPoint {
        index + 1 < count ? .nextParagraph(index + 1) : .chapterEnd
    }

    /// 到点后等句末期间每收到一次 willSpeak：跨过句末，或已等满 windDownLimit，就退出听书
    static func shouldExitDuringWindDown(text: String, from: Int, to: Int, waited: TimeInterval) -> Bool {
        waited >= windDownLimit || crossedSentenceEnd(text: text, from: from, to: to)
    }

    /// 定时剩余到点时的动作：只有正在朗读才等句末，其余（已暂停 / 加载中）直接退出
    static func exitsImmediatelyAtTimeUp(isPlaying: Bool, hasUtterance: Bool) -> Bool {
        !(isPlaying && hasUtterance)
    }

    /// 剩余时间短文案：≥ 1 分钟按分钟（向上取整），否则按秒
    static func shortRemaining(_ seconds: TimeInterval) -> String {
        let s = max(0, seconds)
        if s >= 60 { return "\(Int((s / 60).rounded(.up))) 分钟" }
        return "\(Int(s.rounded(.up))) 秒"
    }

    /// 锁屏 / 控制中心副标题后缀；没有定时返回 nil
    static func lockScreenNote(deadlineRemaining: TimeInterval?, pausedRemaining: TimeInterval?,
                               atChapterEnd: Bool) -> String? {
        if atChapterEnd { return "本章结束停止" }
        if let r = deadlineRemaining { return "\(shortRemaining(r))后停止" }
        if let r = pausedRemaining { return "定时剩 \(shortRemaining(r))（已暂停）" }
        return nil
    }
}
