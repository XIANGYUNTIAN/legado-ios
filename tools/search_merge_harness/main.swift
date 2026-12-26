import Foundation

// 搜索同书合并（SearchResultMerger）/ 搜索历史 / 书源分组 逻辑测试。
// 运行：bash tools/search_merge_harness/run.sh（CI 在构建前执行）

var failures = 0
var passed = 0
func check(_ cond: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
    if cond { passed += 1 } else { failures += 1; print("FAIL: \(name) \(detail())") }
}
func eq<T: Equatable>(_ a: T, _ b: T, _ name: String) { check(a == b, name, "got \(a), want \(b)") }

typealias M = SearchResultMerger

// 书名规范化
eq(M.normalizeTitle("诛仙"), "诛仙", "title plain")
eq(M.normalizeTitle(" 《诛仙》 "), "诛仙", "title 书名号")
eq(M.normalizeTitle("诛仙（全本）"), "诛仙", "title 全角括号装饰")
eq(M.normalizeTitle("诛仙【完结】"), "诛仙", "title 方括号装饰")
eq(M.normalizeTitle("诛仙[精校版]"), "诛仙", "title 精校版")
eq(M.normalizeTitle("诛仙(全本精校)"), "诛仙", "title 组合装饰")
eq(M.normalizeTitle("诛仙 全本"), "诛仙", "title 末尾裸装饰")
eq(M.normalizeTitle("诛仙（第二部）"), "诛仙第二部", "title 非装饰括号保留内容")
eq(M.normalizeTitle("ＡＢＣ　Ｄｅｆ"), "abcdef", "title 全角+大小写+全角空格")
eq(M.normalizeTitle("<b>诛仙</b>"), "诛仙", "title HTML")
eq(M.normalizeTitle("斗破苍穹！"), "斗破苍穹", "title 标点")
check(M.normalizeTitle("诛仙") != M.normalizeTitle("诛仙前传"), "title 前传不同书")
eq(M.normalizeTitle("全本"), "全本", "title 仅装饰词不被删空")

// 作者规范化
eq(M.normalizeAuthor("萧鼎"), "萧鼎", "author plain")
eq(M.normalizeAuthor("作者：萧鼎"), "萧鼎", "author 作者：前缀")
eq(M.normalizeAuthor("作者:萧鼎 "), "萧鼎", "author 作者:前缀")
eq(M.normalizeAuthor("萧鼎 著"), "萧鼎", "author 著 后缀")
eq(M.normalizeAuthor("文/萧鼎"), "萧鼎", "author 文/")
eq(M.normalizeAuthor("未知"), "", "author 未知")
eq(M.normalizeAuthor("佚名"), "", "author 佚名")
eq(M.normalizeAuthor("  "), "", "author 空白")
eq(M.normalizeAuthor("Ｊ．Ｋ．Rowling"), "jkrowling", "author 全角")

// 合并
struct B { let n: String; let a: String; let s: String }
let items: [B] = [
    B(n: "诛仙", a: "萧鼎", s: "s1"),
    B(n: "诛仙（全本）", a: "作者：萧鼎", s: "s2"),
    B(n: "《诛仙》", a: "萧鼎", s: "s3"),
    B(n: "诛仙", a: "萧鼎", s: "s3"),          // 同源重复：来源数不变
    B(n: "诛仙", a: "", s: "s4"),              // 作者空 + 只有一个有作者组 → 并入
    B(n: "诛仙前传", a: "萧鼎", s: "s1"),
    B(n: "", a: "", s: "s6"),                  // 空书名各自独立
    B(n: "", a: "", s: "s7"),
]
let g = M.merge(items, name: { $0.n }, author: { $0.a }, source: { $0.s })
func group(_ key: String) -> M.Group<B>? { g.first { $0.key == key } }
eq(g.count, 4, "merge 组数（诛仙|萧鼎、诛仙前传|萧鼎、空×2）")
eq(group("诛仙|萧鼎")?.items.count ?? -1, 5, "merge 诛仙|萧鼎 条数（含作者空并入）")
eq(group("诛仙|萧鼎")?.sourceCount ?? -1, 4, "merge 诛仙|萧鼎 来源去重 s1 s2 s3 s4")
eq(group("诛仙前传|萧鼎")?.items.count ?? -1, 1, "merge 前传独立")
eq(g.first?.key ?? "", "诛仙|萧鼎", "merge 按首次到达排序")

// 作者空：同名有两个不同作者组时不并入，单独「同名无作者」组
let amb = M.merge([B(n: "凡人", a: "甲", s: "1"), B(n: "凡人", a: "乙", s: "2"),
                   B(n: "凡人", a: "", s: "3"), B(n: "凡人", a: "未知", s: "4")],
                  name: { $0.n }, author: { $0.a }, source: { $0.s })
eq(amb.count, 3, "ambiguous 组数")
eq(amb.first { $0.key == "凡人|" }?.sourceCount ?? -1, 2, "ambiguous 无作者组合并 2 源")

// 全无作者：同名合并
let noAuthor = M.merge([B(n: "灵笼", a: "", s: "v1"), B(n: "灵笼 ", a: "", s: "v2")],
                       name: { $0.n }, author: { $0.a }, source: { $0.s })
eq(noAuthor.count, 1, "无作者同名合并")
eq(noAuthor.first?.sourceCount ?? -1, 2, "无作者同名 2 源")

// 排序：全等档 > 包含档 > 其余；档内来源数降序；同数保持到达顺序
let rItems: [B] = [
    B(n: "诛仙前传", a: "x", s: "1"), B(n: "诛仙前传", a: "x", s: "2"), B(n: "诛仙前传", a: "x", s: "3"),
    B(n: "遮天", a: "辰东", s: "1"),
    B(n: "诛仙", a: "萧鼎", s: "1"),
    B(n: "诛仙", a: "别人", s: "1"), B(n: "诛仙", a: "别人", s: "2"),
    B(n: "诛仙后传", a: "y", s: "1"),
]
let ranked = M.ranked(M.merge(rItems, name: { $0.n }, author: { $0.a }, source: { $0.s }), keyword: "诛仙")
eq(ranked.map { $0.key }, ["诛仙|别人", "诛仙|萧鼎", "诛仙前传|x", "诛仙后传|y", "遮天|辰东"], "ranked 顺序")
eq(M.tier(title: "遮天", author: "辰东", keyword: "辰东"), 0, "tier 作者全等")
eq(M.tier(title: M.normalizeTitle("诛仙（全本）"), author: "", keyword: "诛仙"), 0, "tier 装饰书名全等")
eq(M.tier(title: "x", author: "", keyword: "  "), 2, "tier 空关键词")

// 搜索历史
var h: [String] = []
h = SearchHistoryLogic.adding(" 诛仙 ", to: h)
h = SearchHistoryLogic.adding("遮天", to: h)
h = SearchHistoryLogic.adding("诛仙", to: h)
eq(h, ["诛仙", "遮天"], "history 去重移前")
h = SearchHistoryLogic.adding("   ", to: h)
eq(h.count, 2, "history 空串忽略")
h = SearchHistoryLogic.adding("ABC", to: h)
h = SearchHistoryLogic.adding("ａｂｃ", to: h)
eq(h, ["ａｂｃ", "诛仙", "遮天"], "history 全半角大小写视为同词")
var big: [String] = []
for i in 0..<40 { big = SearchHistoryLogic.adding("k\(i)", to: big) }
eq(big.count, SearchHistoryLogic.limit, "history 上限")
eq(big.first ?? "", "k39", "history 最新在前")

// 书源分组
eq(SourceGroupLogic.split("小说,精品；漫画、 小说 "), ["小说", "精品", "漫画"], "group split 多分隔符去重")
eq(SourceGroupLogic.split(nil), [], "group split nil")
eq(SourceGroupLogic.allGroups(["a,b", nil, "b;c", ""]), ["a", "b", "c"], "group allGroups")
check(SourceGroupLogic.contains("小说,精品", group: "精品"), "group contains")
check(!SourceGroupLogic.contains("小说精品", group: "精品"), "group contains 不做子串")
check(SourceGroupLogic.matches(query: "ＢＱＧ", fields: ["笔趣阁", "https://www.bqg.com"]), "query 全角匹配网址")
check(SourceGroupLogic.matches(query: "", fields: []), "query 空")
check(!SourceGroupLogic.matches(query: "起点", fields: ["笔趣阁"]), "query 不匹配")

print("search_merge_harness: \(passed) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
