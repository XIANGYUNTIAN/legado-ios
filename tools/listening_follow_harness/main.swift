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

if failures > 0 { print("\(failures) failure(s)"); exit(1) }
print("all listening follow checks passed")
