import Foundation

/// 听书「跟读 / 自由浏览」判定（纯逻辑，无 UI 依赖，可在 tools/listening_follow_harness 下单独测试）。
///
/// 思路改编自小浣熊阅读（Aminark/legado-ios，GPL-3.0）
/// `App/Features/Reader/ListeningFollowPolicy.swift`（commit 5939d6a）的 `ListeningFollowTracker`：
/// 阅读页正在跟读时，朗读推进自动翻页；用户手动翻页 / 滚动离开朗读位置后进入「自由浏览」，
/// 朗读继续但不再把阅读页拽回去，由「回到朗读处」「从此处续播」两个按钮让用户决定。
///
/// 与原实现的差异：本仓库分页器能区分「用户翻页」（UIPageViewController 手势完成回调）
/// 与「跟读翻页」（程序 setViewControllers），因此不需要原实现里 0.75s 的程序跳转时间窗，
/// 只按「当前可见页是否包含朗读位置」判定；滚动模式没有可靠的可见字符范围，按用户拖动判定。
struct ListeningFollowTracker: Equatable {
    /// 是否正在跟读（false = 自由浏览，显示「回到朗读处 / 从此处续播」）
    private(set) var isFollowing = true

    /// 进入自由浏览的原因：只有「滚动模式手动拖动」会在静置后自动回到朗读处；
    /// 主动跳章（目录 / 书签 / 搜索）与分页模式翻页是用户明确的去向，不自动拽回。
    enum BrowseReason: Equatable { case scroll, jump, pageTurn }
    private(set) var browseReason: BrowseReason? = nil

    /// 最近一次用户与正文的交互时刻（拖动 / 减速 / 松手），自动恢复从这里起算
    private(set) var lastInteraction: Date? = nil

    /// 滚动模式自由浏览静置多久后自动回到朗读处（秒）
    static let autoResumeDelay: TimeInterval = 5

    /// 开始 / 重新开始朗读：恢复跟读
    mutating func begin() { follow() }

    /// 「回到朗读处」：恢复跟读
    mutating func snapBack() { follow() }

    /// 「从此处续播」：朗读从可见位置重新开始，自然恢复跟读
    mutating func resumeHere() { follow() }

    private mutating func follow() {
        isFollowing = true
        browseReason = nil
        lastInteraction = nil
    }

    private mutating func browse(_ reason: BrowseReason) {
        // 已因跳章进入浏览时再拖动：保持「跳章」（用户是去别处看的，不自动拽回）
        if isFollowing || browseReason == nil || reason == .jump || reason == .pageTurn {
            browseReason = reason
        }
        isFollowing = false
    }

    /// 滚动模式：用户拖动了正文（程序 scrollTo 不算）→ 自由浏览，并记交互时刻
    mutating func userScrolled(at now: Date = Date()) {
        browse(.scroll)
        lastInteraction = now
    }

    /// 自由浏览中用户仍在操作（减速、松手、点菜单等）：顺延自动恢复
    mutating func userInteracted(at now: Date = Date()) {
        guard !isFollowing else { return }
        lastInteraction = now
    }

    /// 自由浏览是否已静置够久、应自动回到朗读处（仅滚动拖动引起的浏览）
    func shouldAutoResume(now: Date = Date(), delay: TimeInterval = ListeningFollowTracker.autoResumeDelay) -> Bool {
        guard !isFollowing, browseReason == .scroll, let last = lastInteraction else { return false }
        return now.timeIntervalSince(last) >= delay
    }

    /// 距自动恢复还剩多少秒（nil = 不会自动恢复），供计时器安排下一次检查
    func autoResumeRemaining(now: Date = Date(), delay: TimeInterval = ListeningFollowTracker.autoResumeDelay) -> TimeInterval? {
        guard !isFollowing, browseReason == .scroll, let last = lastInteraction else { return nil }
        return max(0, delay - now.timeIntervalSince(last))
    }

    /// 用户主动跳章（目录 / 上一章 / 下一章按钮）：跳到的不是朗读章 → 自由浏览
    mutating func userJumped(toChapter chapter: Int, spokenChapter: Int) {
        if chapter != spokenChapter { browse(.jump) }
    }

    /// 分页模式：用户翻页完成。可见页包含朗读位置 → 跟读，否则 → 自由浏览。
    /// - Returns: 是否处于自由浏览
    @discardableResult
    mutating func userTurnedPage(chapter: Int, pageRange: NSRange?,
                                 spokenChapter: Int, spokenOffset: Int) -> Bool {
        if Self.pageContains(chapter: chapter, pageRange: pageRange,
                             spokenChapter: spokenChapter, spokenOffset: spokenOffset) {
            follow()
        } else {
            browse(.pageTurn)
        }
        return !isFollowing
    }

    /// 自由浏览中朗读推进到了用户正在看的那页（用户往后翻、朗读追上来）→ 自动恢复跟读
    @discardableResult
    mutating func speechAdvanced(viewChapter: Int, visibleRange: NSRange?,
                                 spokenChapter: Int, spokenOffset: Int) -> Bool {
        if !isFollowing, Self.pageContains(chapter: viewChapter, pageRange: visibleRange,
                                           spokenChapter: spokenChapter, spokenOffset: spokenOffset) {
            follow()
        }
        return isFollowing
    }

    /// 可见页（chapter + 页字符范围，页文本坐标）是否包含朗读位置（同一坐标）
    static func pageContains(chapter: Int, pageRange: NSRange?,
                             spokenChapter: Int, spokenOffset: Int) -> Bool {
        guard chapter == spokenChapter, let range = pageRange, range.length > 0 else { return false }
        return spokenOffset >= range.location && spokenOffset < NSMaxRange(range)
    }

    /// 朗读位置相对可见位置的方向（按钮图标用：朗读在前 / 在后）
    enum Direction: Equatable { case behind, ahead }

    static func direction(viewChapter: Int, viewOffset: Int,
                          spokenChapter: Int, spokenOffset: Int) -> Direction {
        if viewChapter != spokenChapter { return spokenChapter < viewChapter ? .behind : .ahead }
        return spokenOffset <= viewOffset ? .behind : .ahead
    }
}

// MARK: - 滚动模式：可见段落 ↔ 朗读位置

/// 滚动模式一段正文在内容坐标系（readerContent）中的位置。
/// offset 为章内正文 UTF-16 偏移（不含阅读器注入的章节标题头），与 SpeechController.start(fromOffset:) 同一坐标。
struct ScrollParagraphFrame: Equatable {
    let chapter: Int
    let offset: Int
    let minY: Double
    let maxY: Double
    /// 段落文本（UTF-16 长度与句首回退用；空白行为空串或全空白）
    let text: String

    var height: Double { max(0, maxY - minY) }
    var isBlank: Bool {
        !text.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }
}

/// 滚动模式听书的定位逻辑（纯函数，tools/listening_follow_harness 覆盖）
enum ScrollListeningPosition {
    /// 视口顶部可见的第一段 → (章, 正文偏移)。
    /// - 段落顶端在视口内（或只被裁掉 ≤15% 高度）：从段首开始；
    /// - 段落大半在视口上方（≥60%）且下一段已在视口内：从下一段开始；
    /// - 其余（长段被裁掉一部分）：按被裁比例估算段内位置，回退到该处所在句的句首。
    /// 空白段跳过；没有可用段时返回 nil（调用方回退到按滚动比例估算的旧算法）。
    static func topVisible(_ frames: [ScrollParagraphFrame], viewportTop: Double,
                           viewportHeight: Double) -> (chapter: Int, offset: Int)? {
        let bottom = viewportTop + max(viewportHeight, 1)
        let ordered = frames
            .filter { !$0.isBlank && $0.height > 0 }
            .sorted { ($0.minY, $0.chapter, $0.offset) < ($1.minY, $1.chapter, $1.offset) }
        // 第一段底边在视口顶部之下（留 8pt，避免只露出一条下边的段）
        guard let index = ordered.firstIndex(where: { $0.maxY > viewportTop + 8 && $0.minY < bottom }) else {
            return nil
        }
        let para = ordered[index]
        let hidden = (viewportTop - para.minY) / max(para.height, 1)
        if hidden <= 0.15 { return (para.chapter, para.offset) }
        if hidden >= 0.6, index + 1 < ordered.count, ordered[index + 1].minY < bottom {
            let next = ordered[index + 1]
            return (next.chapter, next.offset)
        }
        let length = (para.text as NSString).length
        let estimate = Int((hidden * Double(length)).rounded(.down))
        let intra = sentenceStart(in: para.text, at: estimate)
        return (para.chapter, para.offset + intra)
    }

    /// 段内偏移回退到所在句的句首（上一个句末标点之后、跳过空白）；找不到句末标点返回 0（段首）
    static func sentenceStart(in text: String, at offset: Int) -> Int {
        let ns = text as NSString
        let clamped = min(max(offset, 0), ns.length)
        guard clamped > 0 else { return 0 }
        let enders = Set("。！？!?；;…\n".utf16)
        let closers = Set("”’」』）)】\"'".utf16)
        var i = clamped - 1
        while i >= 0 {
            if enders.contains(ns.character(at: i)) { break }
            i -= 1
        }
        guard i >= 0 else { return 0 }
        var start = i + 1
        // 句末标点后的右引号 / 括号归上一句
        while start < ns.length, closers.contains(ns.character(at: start)) || enders.contains(ns.character(at: start)) {
            start += 1
        }
        while start < ns.length, let scalar = Unicode.Scalar(ns.character(at: start)),
              CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{3000}")).contains(scalar) {
            start += 1
        }
        return start >= ns.length ? 0 : start
    }

    /// 从章内正文偏移开始朗读：选「范围包含该偏移」的段（最后一个起点 ≤ 偏移的正文段），段内从该字开始。
    /// - 偏移落在段尾之后（段间空行 / 下一段的行首缩进）：从下一段段首；
    /// - 偏移在第一段正文之前：从第一段正文（跳过注入的标题段）；
    /// 返回 nil 表示不改动（没有段落）。intra 为段内起读点（0 = 段首）。
    static func startParagraph(offsets: [Int], lengths: [Int], firstBody: Int,
                               startOffset: Int) -> (index: Int, intra: Int)? {
        let count = min(offsets.count, lengths.count)
        guard count > 0 else { return nil }
        let first = min(max(firstBody, 0), count - 1)
        var hit: Int?
        for i in first..<count where offsets[i] <= startOffset { hit = i }
        guard let hit else { return (first, 0) }
        let intra = startOffset - offsets[hit]
        if intra >= lengths[hit] {
            return hit + 1 < count ? (hit + 1, 0) : (hit, 0)
        }
        return (hit, max(0, intra))
    }

    /// 跟读时朗读段的目标位置：段首处在视口上三分之一以内（含刚好贴顶）就不滚，避免每段都抖动；
    /// 否则滚到「段的 1/4 点对齐视口 1/4 处」（UnitPoint y = followAnchorY）。frame 未知（刚换章、还没布局）时总是滚。
    static let followAnchorY: Double = 0.25

    static func needsFollowScroll(paragraphMinY: Double?, viewportTop: Double, viewportHeight: Double) -> Bool {
        guard let minY = paragraphMinY, viewportHeight > 0 else { return true }
        let upperThird = viewportTop + viewportHeight / 3
        return !(minY >= viewportTop - 2 && minY <= upperThird)
    }

    /// 比视口还高的段：段首对齐不够用（读到后半段时会滚出屏幕），改按朗读句跟随
    static func isTallParagraph(height: Double, viewportHeight: Double) -> Bool {
        viewportHeight > 0 && height > viewportHeight
    }

    /// 长段内朗读句的 y（内容坐标）：按段内已读字符比例估算（ratio 0...1）
    static func speakingY(minY: Double, height: Double, ratio: Double) -> Double {
        minY + max(0, min(1, ratio)) * max(0, height)
    }

    /// 长段跟读：朗读句落在视口 [15%, 70%] 以内不滚（返回 nil）；否则返回 scrollTo(段, anchor:) 的 anchor y，
    /// 使朗读句落到视口 targetY（默认 30%）处。
    /// 推导：anchor = a 时，段内 a 处与视口 a 处对齐 → 新视口顶 = minY + a·(H − Vh)；
    /// 要让 minY + r·H = 顶 + t·Vh ⇒ a = (r·H − t·Vh) / (H − Vh)，夹到 0...1（段首 / 段尾贴边）。
    static func tallParagraphAnchor(minY: Double, height: Double, viewportTop: Double,
                                    viewportHeight: Double, ratio: Double,
                                    targetY: Double = 0.3) -> Double? {
        guard isTallParagraph(height: height, viewportHeight: viewportHeight) else { return nil }
        let y = speakingY(minY: minY, height: height, ratio: ratio)
        let lo = viewportTop + viewportHeight * 0.15
        let hi = viewportTop + viewportHeight * 0.7
        if y >= lo && y <= hi { return nil }
        let r = max(0, min(1, ratio))
        let a = (r * height - targetY * viewportHeight) / (height - viewportHeight)
        return max(0, min(1, a))
    }
}
