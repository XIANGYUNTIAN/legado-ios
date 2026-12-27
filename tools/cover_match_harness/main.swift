import Foundation

// 自动封面（CoverMatcher）逻辑测试。
// 运行：bash tools/cover_match_harness/run.sh（macOS，需 swiftc；CI 在构建前执行）

var failures = 0
var passed = 0
func check(_ cond: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
    if cond { passed += 1 } else { failures += 1; print("FAIL: \(name) \(detail())") }
}
func eq<T: Equatable>(_ a: T, _ b: T, _ name: String) { check(a == b, name, "got \(a), want \(b)") }

typealias M = CoverMatcher

// MARK: 规范化
eq(M.normalizeTitle(" 斗破 苍穹！"), "斗破苍穹", "normalize 空白标点")
eq(M.normalizeTitle("ＡＢＣ"), "abc", "normalize 全角小写")
eq(M.coreTitle("《斗破苍穹》"), "斗破苍穹", "core 书名号")
eq(M.coreTitle("斗破苍穹（精校版全本）"), "斗破苍穹", "core 括号注记")
eq(M.coreTitle("斗破苍穹 全本"), "斗破苍穹", "core 装饰词")
eq(M.coreTitle("斗破苍穹 作者：天蚕土豆"), "斗破苍穹", "core 去作者")
eq(M.coreTitle("【完结】诡秘之主"), "诡秘之主", "core 方括号")
eq(M.normalizeAuthor("作者：天蚕土豆"), "天蚕土豆", "author 前缀")
eq(M.normalizeAuthor("天蚕土豆 著"), "天蚕土豆", "author 著")
eq(M.normalizeAuthor("天蚕土豆/连载中"), "天蚕土豆", "author 斜杠")
check(M.normalizeAuthor("未知") == nil, "author 未知")
check(M.normalizeAuthor("  ") == nil, "author 空")
check(M.normalizeAuthor("佚名") == nil, "author 佚名")

// MARK: 分级
eq(M.grade(bookName: "斗破苍穹", bookAuthor: "天蚕土豆", candidateName: "斗破苍穹", candidateAuthor: "天蚕土豆"), .exact, "grade exact")
eq(M.grade(bookName: "斗破苍穹", bookAuthor: "天蚕土豆", candidateName: "斗破苍穹（全本）", candidateAuthor: "作者：天蚕土豆"), .coreNameAuthor, "grade core+author")
eq(M.grade(bookName: "斗破苍穹", bookAuthor: "未知", candidateName: "斗破苍穹", candidateAuthor: "天蚕土豆"), .exactName, "grade 作者未知")
eq(M.grade(bookName: "斗破苍穹", bookAuthor: "未知", candidateName: "斗破苍穹精校版", candidateAuthor: ""), .coreName, "grade core 作者未知")
eq(M.grade(bookName: "斗破苍穹", bookAuthor: "天蚕土豆", candidateName: "斗破苍穹", candidateAuthor: "张三"), .reject, "grade 同名不同作者")
eq(M.grade(bookName: "诛仙", bookAuthor: "萧鼎", candidateName: "诛仙诀", candidateAuthor: "萧鼎"), .reject, "grade 前缀不同书")
eq(M.grade(bookName: "诛仙", bookAuthor: "", candidateName: "开局签到诛仙剑", candidateAuthor: ""), .reject, "grade 包含不同书")
eq(M.grade(bookName: "", bookAuthor: "", candidateName: "诛仙", candidateAuthor: ""), .reject, "grade 空书名")
check(M.Grade.exact > M.Grade.coreNameAuthor && M.Grade.coreNameAuthor > M.Grade.exactName && M.Grade.exactName > M.Grade.coreName, "grade 顺序")
check(M.isDecisive(.exact) && !M.isDecisive(.exactName), "decisive")

// MARK: 排序
let cands: [M.Candidate] = [
    .init(sourceName: "A", sourceOrder: 0, name: "斗破苍穹", author: "", coverUrl: "https://a.com/1.jpg"),
    .init(sourceName: "B", sourceOrder: 1, name: "斗破苍穹", author: "天蚕土豆", coverUrl: "https://b.com/2.jpg"),
    .init(sourceName: "C", sourceOrder: 2, name: "斗破苍穹", author: "天蚕土豆", coverUrl: "https://c.com/nocover.jpg"),
    .init(sourceName: "D", sourceOrder: 3, name: "斗破苍穹之无上之境", author: "天蚕土豆", coverUrl: "https://d.com/3.jpg"),
    .init(sourceName: "E", sourceOrder: 4, name: "斗破苍穹", author: "天蚕土豆", coverUrl: "https://b.com/2.jpg"),
    .init(sourceName: "F", sourceOrder: 5, name: "斗破苍穹", author: "别人", coverUrl: "https://f.com/4.jpg"),
    .init(sourceName: "G", sourceOrder: 6, name: "斗破苍穹（全本）", author: "天蚕土豆", coverUrl: "//g.com/5.jpg"),
]
let ranked = M.rank(cands, bookName: "斗破苍穹", bookAuthor: "天蚕土豆")
eq(ranked.map { $0.candidate.sourceName }, ["B", "G", "A"], "rank 顺序/去重/过滤")
eq(ranked.first?.grade, M.Grade.exact, "rank 首个 exact")
let rankedUnknown = M.rank(cands, bookName: "斗破苍穹", bookAuthor: "未知")
eq(rankedUnknown.first?.candidate.sourceName, "A", "rank 作者未知按书源顺序")
check(!rankedUnknown.contains { $0.candidate.sourceName == "D" }, "rank 作者未知也拒绝不同书名")

// MARK: 封面地址
check(M.isUsableCoverUrl("https://x.com/c/123.jpg"), "url 正常")
check(M.isUsableCoverUrl("//x.com/c/123.jpg"), "url 协议相对")
check(M.isUsableCoverUrl("https://x.com/c.jpg,{\"headers\":{\"Referer\":\"https://x.com\"}}"), "url 带选项")
check(!M.isUsableCoverUrl(""), "url 空")
check(!M.isUsableCoverUrl("data:image/png;base64,xxx"), "url data")
check(!M.isUsableCoverUrl("/images/1.jpg"), "url 相对未补全")
check(!M.isUsableCoverUrl("https://x.com/static/nocover.jpg"), "url 占位 nocover")
check(!M.isUsableCoverUrl("https://x.com/img/default_cover.png"), "url 占位 default_cover")
check(!M.isUsableCoverUrl("https://x.com/loading.gif"), "url loading")
check(!M.isUsableCoverUrl("https://x.com/a.svg"), "url svg")
let opt = M.stripOptions("https://x.com/a.jpg,{\"headers\":{\"Referer\":\"https://x.com/\",\"X-N\":1}}")
eq(opt.url, "https://x.com/a.jpg", "options url")
eq(opt.headers["Referer"], "https://x.com/", "options referer")
eq(opt.headers["X-N"], "1", "options 数字头")
eq(M.stripOptions("https://x.com/a.jpg").headers, [:], "options 无")
eq(M.absoluteCoverUrl("//img.x.com/a.jpg", base: nil), "https://img.x.com/a.jpg", "abs 协议相对")
eq(M.absoluteCoverUrl("/img/a.jpg", base: "https://www.x.com/book/1.html"), "https://www.x.com/img/a.jpg", "abs 相对")
eq(M.absoluteCoverUrl("a.jpg,{\"headers\":{}}", base: "https://www.x.com/book/1.html"), "https://www.x.com/book/a.jpg", "abs 相对+选项")

// MARK: 图片魔数 / 尺寸
eq(M.imageKind(Data([0xFF, 0xD8, 0xFF, 0xE0] + [UInt8](repeating: 0, count: 12))), "jpeg", "magic jpeg")
eq(M.imageKind(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + [UInt8](repeating: 0, count: 8))), "png", "magic png")
eq(M.imageKind(Data("RIFF\u{0}\u{0}\u{0}\u{0}WEBPVP8 ".utf8)), "webp", "magic webp")
check(M.imageKind(Data("<!DOCTYPE html><html>".utf8)) == nil, "magic html")
check(M.imageKind(Data([0xFF, 0xD8])) == nil, "magic 太短")
check(M.isPlausibleCoverSize(width: 300, height: 420), "size 正常")
check(!M.isPlausibleCoverSize(width: 1, height: 1), "size 1x1")
check(!M.isPlausibleCoverSize(width: 800, height: 120), "size 横幅")
check(M.looksLikeLegacyGeneratedCover(width: 900, height: 1260), "legacy gen 3x")
check(M.looksLikeLegacyGeneratedCover(width: 600, height: 840), "legacy gen 2x")
check(!M.looksLikeLegacyGeneratedCover(width: 600, height: 800), "legacy real")

// MARK: 重试
let now = Date(timeIntervalSince1970: 1_000_000)
check(M.retryDue(lastFailure: nil, now: now), "retry 从未失败")
check(!M.retryDue(lastFailure: now.addingTimeInterval(-3600), now: now), "retry 1 小时内不重试")
check(!M.retryDue(lastFailure: now.addingTimeInterval(-2 * 86400), now: now), "retry 2 天内不重试")
check(M.retryDue(lastFailure: now.addingTimeInterval(-3 * 86400 - 1), now: now), "retry 3 天后重试")

// MARK: 文件名
let f1 = M.parseFileName("《斗破苍穹》作者：天蚕土豆.txt")
eq(f1.title, "斗破苍穹", "file 书名号"); eq(f1.author, "天蚕土豆", "file 书名号作者")
let f2 = M.parseFileName("斗破苍穹 作者:天蚕土豆（精校版）")
eq(f2.title, "斗破苍穹", "file 空格作者"); eq(f2.author, "天蚕土豆", "file 作者去括号")
let f3 = M.parseFileName("[天蚕土豆]斗破苍穹")
eq(f3.title, "斗破苍穹", "file [作者]书名"); eq(f3.author, "天蚕土豆", "file [作者]")
let f4 = M.parseFileName("斗破苍穹（全本）")
eq(f4.title, "斗破苍穹", "file 尾括号"); check(f4.author == nil, "file 无作者")
let f5 = M.parseFileName("【精校】诡秘之主")
eq(f5.title, "诡秘之主", "file 注记方括号"); check(f5.author == nil, "file 注记不当作者")
eq(M.parseFileName("三体").title, "三体", "file 纯书名")

// MARK: EPUB 封面
typealias MI = M.ManifestItem
let man3 = [MI(id: "c1", href: "Text/ch1.xhtml", mediaType: "application/xhtml+xml", properties: ""),
            MI(id: "img1", href: "Images/a.jpg", mediaType: "image/jpeg", properties: ""),
            MI(id: "cov", href: "Images/front.jpg", mediaType: "image/jpeg", properties: "cover-image")]
eq(M.epubCoverHref(manifest: man3, metaCoverId: nil, guideCoverHref: nil), "Images/front.jpg", "epub3 cover-image")
let man2 = [MI(id: "img1", href: "a.png", mediaType: "image/png", properties: ""),
            MI(id: "coverimg", href: "b.jpg", mediaType: "image/jpeg", properties: "")]
eq(M.epubCoverHref(manifest: man2, metaCoverId: "coverimg", guideCoverHref: nil), "b.jpg", "epub2 meta cover")
eq(M.epubCoverHref(manifest: man2, metaCoverId: nil, guideCoverHref: nil), "b.jpg", "epub id 含 cover")
let man1 = [MI(id: "x", href: "p1.jpeg", mediaType: "", properties: ""), MI(id: "y", href: "p2.jpeg", mediaType: "", properties: "")]
eq(M.epubCoverHref(manifest: man1, metaCoverId: "missing", guideCoverHref: nil), "p1.jpeg", "epub 首图兜底")
eq(M.epubCoverHref(manifest: man1, metaCoverId: nil, guideCoverHref: "cover.jpg"), "cover.jpg", "epub guide 图片")
check(M.epubCoverHref(manifest: [MI(id: "t", href: "a.xhtml", mediaType: "application/xhtml+xml", properties: "")], metaCoverId: nil, guideCoverHref: nil) == nil, "epub 无图")
eq(M.resolveZipPath(baseDir: "OEBPS", href: "Images/a%20b.jpg"), "OEBPS/Images/a b.jpg", "zip 路径解码")
eq(M.resolveZipPath(baseDir: "OEBPS/Text", href: "../Images/a.jpg#x"), "OEBPS/Images/a.jpg", "zip 路径 ..")
eq(M.resolveZipPath(baseDir: "", href: "./cover.jpg"), "cover.jpg", "zip 路径根")

print("cover-match harness: \(passed) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
