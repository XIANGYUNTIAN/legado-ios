import Foundation

var failures = 0
func check(_ cond: Bool, _ name: String) {
    if cond { print("PASS \(name)") } else { print("FAIL \(name)"); failures += 1 }
}

var t = ListeningFollowTracker()
check(t.isFollowing, "starts following")

// 用户翻到含朗读位置的页：仍跟读
t.userTurnedPage(chapter: 3, pageRange: NSRange(location: 100, length: 400), spokenChapter: 3, spokenOffset: 250)
check(t.isFollowing, "page containing speech keeps following")

// 翻到下一页：自由浏览
t.userTurnedPage(chapter: 3, pageRange: NSRange(location: 500, length: 400), spokenChapter: 3, spokenOffset: 250)
check(!t.isFollowing, "page after speech -> browsing")

// 页边界：offset == NSMaxRange 不算在页内
check(!ListeningFollowTracker.pageContains(chapter: 1, pageRange: NSRange(location: 0, length: 10), spokenChapter: 1, spokenOffset: 10), "range end exclusive")
check(ListeningFollowTracker.pageContains(chapter: 1, pageRange: NSRange(location: 0, length: 10), spokenChapter: 1, spokenOffset: 0), "range start inclusive")
check(!ListeningFollowTracker.pageContains(chapter: 1, pageRange: nil, spokenChapter: 1, spokenOffset: 0), "nil range not contained")
check(!ListeningFollowTracker.pageContains(chapter: 1, pageRange: NSRange(location: 0, length: 0), spokenChapter: 1, spokenOffset: 0), "empty range not contained")

// 朗读追上用户所在页：自动恢复跟读
t.speechAdvanced(viewChapter: 3, visibleRange: NSRange(location: 500, length: 400), spokenChapter: 3, spokenOffset: 480)
check(!t.isFollowing, "speech not yet on viewed page")
t.speechAdvanced(viewChapter: 3, visibleRange: NSRange(location: 500, length: 400), spokenChapter: 3, spokenOffset: 520)
check(t.isFollowing, "speech reaches viewed page -> follow again")

// 跨章翻页：自由浏览
t.userTurnedPage(chapter: 4, pageRange: NSRange(location: 0, length: 400), spokenChapter: 3, spokenOffset: 520)
check(!t.isFollowing, "different chapter -> browsing")
t.snapBack()
check(t.isFollowing, "snapBack restores following")

// 跳章
t.userJumped(toChapter: 3, spokenChapter: 3)
check(t.isFollowing, "jump to spoken chapter keeps following")
t.userJumped(toChapter: 9, spokenChapter: 3)
check(!t.isFollowing, "jump elsewhere -> browsing")
t.resumeHere()
check(t.isFollowing, "resumeHere restores following")
t.userScrolled()
check(!t.isFollowing, "user scroll -> browsing")

check(ListeningFollowTracker.direction(viewChapter: 5, viewOffset: 0, spokenChapter: 3, spokenOffset: 0) == .behind, "earlier chapter is behind")
check(ListeningFollowTracker.direction(viewChapter: 3, viewOffset: 100, spokenChapter: 3, spokenOffset: 900) == .ahead, "later offset is ahead")


// MARK: 滚动模式：自由浏览静置 5 秒自动回到朗读处
do {
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    var s = ListeningFollowTracker()
    check(!s.shouldAutoResume(now: t0), "following never auto-resumes")
    s.userScrolled(at: t0)
    check(!s.isFollowing && s.browseReason == .scroll, "scroll -> browse(scroll)")
    check(!s.shouldAutoResume(now: t0.addingTimeInterval(4.9)), "not before 5 s")
    check(s.shouldAutoResume(now: t0.addingTimeInterval(5.0)), "auto-resume at 5 s")
    check(abs((s.autoResumeRemaining(now: t0.addingTimeInterval(2)) ?? -1) - 3) < 0.001, "remaining 3 s")
    // 继续拖动 / 减速：顺延
    s.userScrolled(at: t0.addingTimeInterval(4))
    check(!s.shouldAutoResume(now: t0.addingTimeInterval(5.5)), "new drag postpones")
    s.userInteracted(at: t0.addingTimeInterval(8))
    check(!s.shouldAutoResume(now: t0.addingTimeInterval(12.9)), "interaction postpones")
    check(s.shouldAutoResume(now: t0.addingTimeInterval(13)), "resume 5 s after last interaction")
    // 点「回到朗读处」立即恢复，清掉计时
    s.snapBack()
    check(s.isFollowing && s.browseReason == nil && s.lastInteraction == nil, "snapBack clears browse state")
    check(s.autoResumeRemaining(now: t0) == nil, "no timer while following")
    // 跳章引起的浏览不自动恢复；跳章后再拖动仍不自动恢复
    s.userJumped(toChapter: 8, spokenChapter: 3)
    check(s.browseReason == .jump, "jump reason")
    s.userScrolled(at: t0)
    check(s.browseReason == .jump && !s.shouldAutoResume(now: t0.addingTimeInterval(60)), "jump then scroll: no auto-resume")
    // 分页模式翻页不自动恢复
    s.resumeHere()
    s.userTurnedPage(chapter: 3, pageRange: NSRange(location: 0, length: 10), spokenChapter: 3, spokenOffset: 50)
    check(s.browseReason == .pageTurn && !s.shouldAutoResume(now: t0.addingTimeInterval(60)), "page turn: no auto-resume")
    // 朗读追上来 -> 跟读，状态清空
    s.speechAdvanced(viewChapter: 3, visibleRange: NSRange(location: 0, length: 100), spokenChapter: 3, spokenOffset: 50)
    check(s.isFollowing && s.browseReason == nil, "speech catch-up clears reason")
    // userInteracted 在跟读时无效
    s.userInteracted(at: t0)
    check(s.lastInteraction == nil, "interaction ignored while following")
}

// MARK: 滚动模式：视口顶部第一段
do {
    func f(_ ch: Int, _ off: Int, _ y: Double, _ h: Double, _ text: String) -> ScrollParagraphFrame {
        ScrollParagraphFrame(chapter: ch, offset: off, minY: y, maxY: y + h, text: text)
    }
    let p0 = "第一段内容。"
    let p1 = "第二段。很长的句子在这里继续！然后又是一句？最后一句。"
    let frames = [
        f(2, 0, 0, 40, p0),
        f(2, 7, 50, 20, " "),              // 空白行
        f(2, 9, 80, 200, p1),
        f(2, 40, 290, 40, "第三段。"),
        f(3, 0, 400, 40, "下一章第一段。"),
    ]
    var r = ScrollListeningPosition.topVisible(frames, viewportTop: 0, viewportHeight: 600)
    check(r?.chapter == 2 && r?.offset == 0, "top at 0 -> first paragraph")
    r = ScrollListeningPosition.topVisible(frames, viewportTop: 45, viewportHeight: 600)
    check(r?.chapter == 2 && r?.offset == 9, "blank line skipped -> second paragraph head")
    r = ScrollListeningPosition.topVisible(frames, viewportTop: 34, viewportHeight: 600)
    check(r?.offset == 9, "paragraph showing only bottom 6pt is skipped")
    r = ScrollListeningPosition.topVisible(frames, viewportTop: 90, viewportHeight: 600)
    check(r?.offset == 9, "<=15% hidden -> paragraph head")
    // 被裁 40%：估算段内位置后回退到句首
    r = ScrollListeningPosition.topVisible(frames, viewportTop: 160, viewportHeight: 600)
    let p1ns = p1 as NSString
    let expectedIntra = ScrollListeningPosition.sentenceStart(in: p1, at: Int(0.4 * Double(p1ns.length)))
    check(r?.offset == 9 + expectedIntra && expectedIntra > 0, "40% hidden -> sentence start inside paragraph (\(r?.offset ?? -1))")
    // 被裁 ≥60% 且下一段可见 -> 下一段
    r = ScrollListeningPosition.topVisible(frames, viewportTop: 220, viewportHeight: 600)
    check(r?.offset == 40, ">=60% hidden -> next paragraph")
    // 跨章：顶部落在下一章
    r = ScrollListeningPosition.topVisible(frames, viewportTop: 395, viewportHeight: 600)
    check(r?.chapter == 3 && r?.offset == 0, "next chapter paragraph")
    check(ScrollListeningPosition.topVisible([], viewportTop: 0, viewportHeight: 600) == nil, "no frames -> nil")
    check(ScrollListeningPosition.topVisible(frames, viewportTop: 2000, viewportHeight: 600) == nil, "past content -> nil")
    // 乱序输入也按 minY 排
    r = ScrollListeningPosition.topVisible(frames.reversed(), viewportTop: 0, viewportHeight: 600)
    check(r?.offset == 0 && r?.chapter == 2, "unsorted input")

    // 句首回退
    let s1 = "甲乙。“丙丁！”戊己庚"
    check(ScrollListeningPosition.sentenceStart(in: s1, at: 1) == 0, "sentence start: first sentence")
    check(ScrollListeningPosition.sentenceStart(in: s1, at: 5) == 3, "sentence start: after 。")
    check(ScrollListeningPosition.sentenceStart(in: s1, at: 9) == 8, "sentence start: closing quote stays with previous")
    check(ScrollListeningPosition.sentenceStart(in: "无标点的一段", at: 4) == 0, "no punctuation -> 0")
    check(ScrollListeningPosition.sentenceStart(in: "句子。", at: 3) == 0, "ender at end -> 0")
    check(ScrollListeningPosition.sentenceStart(in: "a. b", at: 99) == 0, "ASCII period is not a sentence end (decimals)")
}

// MARK: 跟读滚动：朗读段保持在视口上三分之一
do {
    check(ScrollListeningPosition.needsFollowScroll(paragraphMinY: nil, viewportTop: 0, viewportHeight: 900), "unknown frame -> scroll")
    check(!ScrollListeningPosition.needsFollowScroll(paragraphMinY: 1000, viewportTop: 1000, viewportHeight: 900), "at top edge -> stay")
    check(!ScrollListeningPosition.needsFollowScroll(paragraphMinY: 1299, viewportTop: 1000, viewportHeight: 900), "inside upper third -> stay")
    check(ScrollListeningPosition.needsFollowScroll(paragraphMinY: 1301, viewportTop: 1000, viewportHeight: 900), "below upper third -> scroll")
    check(ScrollListeningPosition.needsFollowScroll(paragraphMinY: 990, viewportTop: 1000, viewportHeight: 900), "above viewport -> scroll")
    check(ScrollListeningPosition.followAnchorY > 0 && ScrollListeningPosition.followAnchorY < 1.0 / 3, "anchor inside upper third")
}


// MARK: 从某偏移开始朗读（长按段落「从这里朗读」/「从此处续播」）
do {
    // 正文 "　　甲乙丙。\n\n　　丁戊！\n……\n　　己。"：
    // 行起点 0 / 7 / 8 / 15 / 18；朗读段（跳过缩进、空行、纯标点行）起点 2 / 10 / 20，长度 4 / 3 / 2
    let offsets = [2, 10, 20], lengths = [4, 3, 2]
    func start(_ o: Int, inject: Bool = false) -> (Int, Int)? {
        let offs = inject ? [0] + offsets : offsets
        let lens = inject ? [3] + lengths : lengths
        return ScrollListeningPosition.startParagraph(offsets: offs, lengths: lens,
                                                     firstBody: inject ? 1 : 0, startOffset: o).map { ($0.index, $0.intra) }
    }
    check(start(0)! == (0, 0), "line start before indent of first paragraph -> paragraph 0 head")
    check(start(8)! == (1, 0), "long-press 2nd line start (before indent) -> paragraph 1 head")
    check(start(7)! == (1, 0), "blank line offset -> next paragraph")
    check(start(15)! == (2, 0), "punctuation-only line -> next paragraph")
    check(start(18)! == (2, 0), "3rd line start -> paragraph 2 head")
    check(start(11)! == (1, 1), "intra-paragraph offset kept")
    check(start(10)! == (1, 0), "exact paragraph start")
    check(start(99)! == (2, 0), "past end -> last paragraph head")
    check(start(0, inject: true)! == (1, 0), "injected title skipped")
    check(start(8, inject: true)! == (2, 0), "with injected title: 2nd line -> index 2")
    check(ScrollListeningPosition.startParagraph(offsets: [], lengths: [], firstBody: 0, startOffset: 5) == nil, "no paragraphs -> nil")
}

// MARK: 长段（高于视口）按朗读句跟随
do {
    typealias S = ScrollListeningPosition
    check(!S.isTallParagraph(height: 800, viewportHeight: 900), "short paragraph not tall")
    check(S.isTallParagraph(height: 2700, viewportHeight: 900), "3x viewport is tall")
    check(S.tallParagraphAnchor(minY: 0, height: 800, viewportTop: 0, viewportHeight: 900, ratio: 0.9) == nil,
          "non-tall -> nil (caller keeps paragraph-head logic)")
    // 段 0...2700，视口 0...900：读到 10%（y=270 在 [135, 630]）不滚
    check(S.tallParagraphAnchor(minY: 0, height: 2700, viewportTop: 0, viewportHeight: 900, ratio: 0.1) == nil,
          "speaking line inside band -> stay")
    // 读到 50%（y=1350 已出屏）→ 滚，使 y 落在新视口 30%
    if let a = S.tallParagraphAnchor(minY: 0, height: 2700, viewportTop: 0, viewportHeight: 900, ratio: 0.5) {
        let newTop = 0 + a * (2700 - 900)
        let y = S.speakingY(minY: 0, height: 2700, ratio: 0.5)
        check(abs((y - newTop) / 900 - 0.3) < 0.0001, "after scroll speaking line sits at 30% of viewport")
    } else { check(false, "ratio 0.5 should scroll") }
    // 段首（ratio 0）且段首在视口上方：anchor 夹到 0（段首贴顶）
    check(S.tallParagraphAnchor(minY: 1000, height: 2700, viewportTop: 1500, viewportHeight: 900, ratio: 0) == 0,
          "paragraph head above viewport -> anchor 0")
    // 段尾（ratio 1）：anchor 夹到 1（段尾贴底）
    check(S.tallParagraphAnchor(minY: 0, height: 2700, viewportTop: 0, viewportHeight: 900, ratio: 1) == 1,
          "paragraph tail -> anchor 1")
    check(S.speakingY(minY: 100, height: 1000, ratio: 2) == 1100, "ratio clamped")
}

// MARK: 定时停止
do {
    typealias L = ListeningSleepPolicy
    check(L.presets == [15, 30, 60, 90], "sleep presets")
    check(L.parseCustomMinutes("45") == 45, "custom 45")
    check(L.parseCustomMinutes(" 20分钟 ") == 20, "custom 20分钟")
    check(L.parseCustomMinutes("1.5小时") == 90, "custom 1.5小时")
    check(L.parseCustomMinutes("1小时30分") == 90, "custom 1小时30分")
    check(L.parseCustomMinutes("2h") == 120, "custom 2h")
    check(L.parseCustomMinutes("1hr") == 60, "custom 1hr")
    check(L.parseCustomMinutes("0") == nil, "custom 0 rejected")
    check(L.parseCustomMinutes("601") == nil, "custom > 600 rejected")
    check(L.parseCustomMinutes("abc") == nil, "custom garbage rejected")
    check(L.parseCustomMinutes("三十") == nil, "chinese numerals not parsed")
    check(L.volume(remaining: nil) == 1, "no timer full volume")
    check(L.volume(remaining: 120) == 1, "far from deadline full volume")
    check(abs(L.volume(remaining: 22.5) - 0.5) < 0.001, "half window half volume")
    check(L.volume(remaining: 1) == L.minVolume, "floor volume")
    check(L.crossedSentenceEnd(text: "他说。然后走了", from: 0, to: 3), "sentence end crossed")
    check(!L.crossedSentenceEnd(text: "他说。然后走了", from: 3, to: 6), "no sentence end in range")
    check(!L.crossedSentenceEnd(text: "短", from: 5, to: 9), "out of range safe")
    check(L.shortRemaining(61) == "2 分钟", "remaining rounds up minutes")
    check(L.shortRemaining(59.2) == "60 秒", "remaining seconds")
    check(L.lockScreenNote(deadlineRemaining: nil, pausedRemaining: nil, atChapterEnd: true) == "本章结束停止", "lock note chapter end")
    check(L.lockScreenNote(deadlineRemaining: 600, pausedRemaining: nil, atChapterEnd: false) == "10 分钟后停止", "lock note deadline")
    check(L.lockScreenNote(deadlineRemaining: nil, pausedRemaining: 90, atChapterEnd: false) == "定时剩 2 分钟（已暂停）", "lock note paused")
    check(L.lockScreenNote(deadlineRemaining: nil, pausedRemaining: nil, atChapterEnd: false) == nil, "lock note none")
    // 到点 / 本章结束：退出听书（不是暂停），位置记在下一段段首或章尾
    check(L.stopPointAfterParagraph(index: 3, count: 10) == .nextParagraph(4), "stop point next paragraph")
    check(L.stopPointAfterParagraph(index: 9, count: 10) == .chapterEnd, "stop point chapter end")
    check(L.stopPointAfterParagraph(index: 0, count: 1) == .chapterEnd, "stop point single paragraph")
    check(L.shouldExitDuringWindDown(text: "他走了。她留下", from: 0, to: 4, waited: 1), "wind-down exits at sentence end")
    check(!L.shouldExitDuringWindDown(text: "他走了。她留下", from: 4, to: 6, waited: 1), "wind-down keeps reading mid-sentence")
    check(L.shouldExitDuringWindDown(text: "没有句号的长句", from: 0, to: 3, waited: L.windDownLimit), "wind-down exits after limit")
    check(L.exitsImmediatelyAtTimeUp(isPlaying: false, hasUtterance: true), "time-up while paused exits at once")
    check(L.exitsImmediatelyAtTimeUp(isPlaying: true, hasUtterance: false), "time-up while loading exits at once")
    check(!L.exitsImmediatelyAtTimeUp(isPlaying: true, hasUtterance: true), "time-up while speaking waits for sentence end")
    check(L.lockScreenNote(deadlineRemaining: 30, pausedRemaining: nil, atChapterEnd: false) == "30 秒后停止", "lock note seconds")
}

if failures > 0 { print("\(failures) failure(s)"); exit(1) }
print("all listening follow checks passed")
