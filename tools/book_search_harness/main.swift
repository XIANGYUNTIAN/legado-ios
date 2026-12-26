import Foundation

// 书内全文搜索（BookTextSearch）逻辑测试。
// 运行：bash tools/book_search_harness/run.sh（macOS，需 swiftc；CI 在构建前执行）

var failures = 0
var passed = 0
func check(_ cond: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
    if cond { passed += 1 } else { failures += 1; print("FAIL: \(name) \(detail())") }
}
func eq<T: Equatable>(_ a: T, _ b: T, _ name: String) { check(a == b, name, "got \(a), want \(b)") }

typealias S = BookTextSearch

/// 命中偏移必须能在原文里切回命中串（UTF-16 坐标）
func slice(_ text: String, _ hit: BookTextSearchHit) -> String {
    (text as NSString).substring(with: NSRange(location: hit.offset, length: hit.length))
}

// 关键词规范化
eq(S.normalizedQuery("  风起 \n"), "风起", "query trim")
check(S.normalizedQuery("   ") == nil, "query 空白")
check(S.find("", in: "abc", chapter: 0).isEmpty, "空关键词不搜")
check(S.find("a", in: "", chapter: 0).isEmpty, "空正文")

// 基本命中 + 偏移
let t1 = "张三说：风起了。\n李四说：风起云涌。"
let h1 = S.find("风起", in: t1, chapter: 3, context: 6)
eq(h1.count, 2, "两处命中")
eq(h1.map(\.chapter), [3, 3], "章下标")
eq(h1.first?.offset, 4, "第一处偏移")
eq(h1.map { slice(t1, $0) }, ["风起", "风起"], "偏移切回原文")
eq(h1[1].before, "…。 李四说：", "上下文换行折叠为空格")
eq(h1[0].before, "张三说：", "前文到开头无省略号")
eq(h1[1].after, "云涌。", "命中后上下文到结尾无省略号")

// 不区分大小写 / 全半角
let t2 = "Hello WORLD，ＡＢＣ与１２３。"
eq(S.find("world", in: t2, chapter: 0).count, 1, "大小写不敏感")
let h2 = S.find("abc", in: t2, chapter: 0)
eq(h2.count, 1, "全角字母匹配半角关键词")
eq(h2.first.map { slice(t2, $0) }, "ＡＢＣ", "全角命中保留原文")
eq(S.find("123", in: t2, chapter: 0).count, 1, "全角数字匹配")
eq(S.find("café", in: "Cafe au lait", chapter: 0).count, 1, "变音符不敏感")

// 不重叠
eq(S.find("aa", in: "aaaa", chapter: 0).map { $0.offset }, [0, 2], "不重叠扫描")

// 上限
let many = String(repeating: "的", count: 500)
eq(S.find("的", in: many, chapter: 0, limit: 50).count, 50, "单章上限")

// emoji / 组合字符不被切半
let t3 = "😀😀😀😀关键😀😀😀😀"
let h3 = S.find("关键", in: t3, chapter: 0, context: 2)
eq(h3.first?.before, "…😀😀", "前文按字截取 emoji")
eq(h3.first?.after, "😀😀…", "后文按字截取 emoji")
eq(h3.first?.offset, 8, "emoji 后 UTF-16 偏移")
eq(h3.first.map { slice(t3, $0) }, "关键", "emoji 后切回原文")

// contains
check(S.contains("云涌", in: t1), "contains 命中")
check(!S.contains("雷动", in: t1), "contains 未命中")

// 段落起点
let t4 = "第一段\n第二段文字\n第三段"
eq(S.paragraphStart(in: t4, at: 0), 0, "段首 0")
eq(S.paragraphStart(in: t4, at: 6), 4, "第二段中间 → 段首")
eq(S.paragraphStart(in: t4, at: 4), 4, "正好段首")
eq(S.paragraphStart(in: t4, at: 999), 10, "越界钳到末段")

// 摘录：跳过开头空白、折叠换行
eq(S.excerpt(of: "  \n　　他抬起头。\n她笑了", at: 0, count: 8), "他抬起头。 她笑…", "excerpt 跳空白")
eq(S.flatten("a\n\n  b\tc"), "a b c", "flatten")

// 切段：起点与 paragraphStart 一致
let l4 = S.lines(t4)
eq(l4.map { $0.offset }, [0, 4, 10], "lines 段起点")
eq(l4.map { $0.text }, ["第一段", "第二段文字", "第三段"], "lines 段文本")
check(l4.allSatisfy { S.paragraphStart(in: t4, at: $0.offset) == $0.offset }, "lines 与 paragraphStart 一致")
eq(S.lines("a\n\nb\n").map { $0.offset }, [0, 2, 3, 5], "lines 保留空行与末尾空行")
eq(S.lines("a\r\nb").map { $0.text }, ["a", "b"], "lines 去掉 \\r")
eq(S.lines("").count, 1, "lines 空文本一段")

print("book_search_harness: \(passed) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
