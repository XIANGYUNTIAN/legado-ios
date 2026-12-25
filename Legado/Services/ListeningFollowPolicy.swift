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

    /// 开始 / 重新开始朗读：恢复跟读
    mutating func begin() { isFollowing = true }

    /// 「回到朗读处」：恢复跟读
    mutating func snapBack() { isFollowing = true }

    /// 「从此处续播」：朗读从可见位置重新开始，自然恢复跟读
    mutating func resumeHere() { isFollowing = true }

    /// 滚动模式：用户拖动了正文（程序 scrollTo 不算）→ 自由浏览
    mutating func userScrolled() { isFollowing = false }

    /// 用户主动跳章（目录 / 上一章 / 下一章按钮）：跳到的不是朗读章 → 自由浏览
    mutating func userJumped(toChapter chapter: Int, spokenChapter: Int) {
        if chapter != spokenChapter { isFollowing = false }
    }

    /// 分页模式：用户翻页完成。可见页包含朗读位置 → 跟读，否则 → 自由浏览。
    /// - Returns: 是否处于自由浏览
    @discardableResult
    mutating func userTurnedPage(chapter: Int, pageRange: NSRange?,
                                 spokenChapter: Int, spokenOffset: Int) -> Bool {
        isFollowing = Self.pageContains(chapter: chapter, pageRange: pageRange,
                                        spokenChapter: spokenChapter, spokenOffset: spokenOffset)
        return !isFollowing
    }

    /// 自由浏览中朗读推进到了用户正在看的那页（用户往后翻、朗读追上来）→ 自动恢复跟读
    @discardableResult
    mutating func speechAdvanced(viewChapter: Int, visibleRange: NSRange?,
                                 spokenChapter: Int, spokenOffset: Int) -> Bool {
        if !isFollowing, Self.pageContains(chapter: viewChapter, pageRange: visibleRange,
                                           spokenChapter: spokenChapter, spokenOffset: spokenOffset) {
            isFollowing = true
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
