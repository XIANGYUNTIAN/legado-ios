import Foundation

// 换源进度对齐（ChapterTitleMatcher）逻辑测试。
// 运行：bash tools/title_align_harness/run.sh（macOS，需 swiftc；CI 在构建前执行）

var failures = 0
var passed = 0
func check(_ cond: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
    if cond { passed += 1 } else { failures += 1; print("FAIL: \(name) \(detail())") }
}
func eq<T: Equatable>(_ a: T, _ b: T, _ name: String) { check(a == b, name, "got \(a), want \(b)") }

typealias M = ChapterTitleMatcher

// 中文数字
eq(M.parseNumber("一百零五"), 105, "num 一百零五")
eq(M.parseNumber("十五"), 15, "num 十五")
eq(M.parseNumber("二十"), 20, "num 二十")
eq(M.parseNumber("一千零二十三"), 1023, "num 一千零二十三")
eq(M.parseNumber("两万三千"), 23000, "num 两万三千")
eq(M.parseNumber("壹佰贰拾"), 120, "num 壹佰贰拾")
eq(M.parseNumber("105"), 105, "num 105")
eq(M.chapterNumber("第一百零五章 重逢"), 105, "chapterNumber 中文")
eq(M.chapterNumber("第105章重逢"), 105, "chapterNumber 阿拉伯")
eq(M.chapterNumber("105.重逢"), 105, "chapterNumber 前缀")
eq(M.chapterNumber("第１０５章 重逢"), 105, "chapterNumber 全角")
check(M.chapterNumber("重逢") == nil, "chapterNumber 无序号")

// 规范化
eq(M.normalized(" 第一章：风起！ "), "第一章风起", "normalized 标点空白")
eq(M.pureName("第一百零五章 重逢"), "重逢", "pureName 第x章")
eq(M.pureName("105、重逢"), "重逢", "pureName 数字前缀")
eq(M.pureName("第一卷 风起 第三章 重逢"), "重逢", "pureName 卷+章")
eq(M.pureName("第三章 我的第一部电影"), "我的第一部电影", "pureName 不误删章名里的第x部")
eq(M.pureName("第12章 重逢（求月票）"), "重逢", "pureName 尾部括号")

// 对齐：全等
let a = ["序章", "第一章 风起", "第二章 云涌", "第三章 重逢", "第四章 离别"]
eq(M.align(oldTitle: "第三章 重逢", oldIndex: 3, oldTotal: 5, newTitles: a).index, 3, "align exact")
eq(M.align(oldTitle: "第三章  重逢！", oldIndex: 9, oldTotal: 50, newTitles: a).method, .exact, "align exact 标点")

// 对齐：不同写法（中文序号 vs 阿拉伯）→ 纯章节名
let b = ["作品相关", "请假条", "1.风起", "2.云涌", "3.重逢", "4.离别"]
let r1 = M.align(oldTitle: "第三章 重逢", oldIndex: 3, oldTotal: 5, newTitles: b)
eq(r1.index, 4, "align pureName index")
eq(r1.method, .pureName, "align pureName method")

// 对齐：只有序号相同（章名改了）
let c = ["第1章 开端", "第2章 云涌", "第3章 重逢了", "第4章 告别"]
let r2 = M.align(oldTitle: "第三章 再会", oldIndex: 2, oldTotal: 4, newTitles: c)
eq(r2.index, 2, "align number index")
eq(r2.method, .number, "align number method")

// 对齐：相似章名
let d = ["第1章 开端", "第2章 云涌", "第3章 重逢于长安城下", "第4章 告别"]
let r3 = M.align(oldTitle: "第3章 重逢于长安城", oldIndex: 2, oldTotal: 4, newTitles: d)
eq(r3.index, 2, "align fuzzy index")
check(r3.confirmed, "align fuzzy confirmed")

// 对齐：重名「番外」取离预期位置最近的
let e = ["番外", "第1章", "第2章", "第3章", "番外", "第4章"]
eq(M.align(oldTitle: "番外", oldIndex: 4, oldTotal: 6, newTitles: e).index, 4, "align 重名取最近")

// 对齐：比例回退
let f = (0..<200).map { "无标题\($0 % 7 == 0 ? "A" : "B")" }
let r4 = M.align(oldTitle: nil, oldIndex: 50, oldTotal: 101, newTitles: f)
eq(r4.method, .ratio, "align ratio method")
eq(r4.index, 100, "align ratio index")
eq(M.align(oldTitle: "完全对不上", oldIndex: 10, oldTotal: nil, newTitles: Array(repeating: "x", count: 5)).index, 4, "align 下标夹紧")
eq(M.align(oldTitle: "a", oldIndex: 3, oldTotal: 4, newTitles: []).method, .empty, "align 空目录")

// 对齐：卷标题不作为落点
let g = ["第一卷", "第1章 a", "第2章 b", "第二卷", "第3章 c"]
let vol = [true, false, false, true, false]
let r5 = M.align(oldTitle: nil, oldIndex: 3, oldTotal: 5, newTitles: g, isVolume: vol)
eq(r5.index, 4, "align 卷标题顺延")

// 序号相同但章名不同时，相似度不跨序号
let h = ["第9章 重逢前夜", "第10章 重逢", "第11章 远行"]
eq(M.align(oldTitle: "第十章 重逢", oldIndex: 1, oldTotal: 3, newTitles: h).index, 1, "align 不跨序号")

print("title-align harness: \(passed) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
