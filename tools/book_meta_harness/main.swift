import Foundation

// 本地书籍元数据（BookMetadataParser）逻辑测试。
// 运行：bash tools/book_meta_harness/run.sh（CI 在构建前执行；Linux 上跳过 GBK 用例）

var failures = 0
var passed = 0
func check(_ cond: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
    if cond { passed += 1 } else { failures += 1; print("FAIL: \(name) \(detail())") }
}
func eq<T: Equatable>(_ a: T, _ b: T, _ name: String) { check(a == b, name, "got \(a), want \(b)") }

typealias P = BookMetadataParser

func fn(_ raw: String, _ title: String?, _ author: String?, _ name: String? = nil) {
    let m = P.parseFileName(raw)
    eq(m.title, title, "文件名书名 \(name ?? raw)")
    eq(m.author, author, "文件名作者 \(name ?? raw)")
}

// MARK: 文件名：各种命名
fn("《斗破苍穹》作者：天蚕土豆.txt", "斗破苍穹", "天蚕土豆")
fn("斗破苍穹 作者:天蚕土豆", "斗破苍穹", "天蚕土豆")
fn("斗破苍穹 作者：天蚕土豆.txt", "斗破苍穹", "天蚕土豆")
fn("斗破苍穹_天蚕土豆.txt", "斗破苍穹", "天蚕土豆")
fn("斗破苍穹-天蚕土豆.txt", "斗破苍穹", "天蚕土豆")
fn("斗破苍穹 - 天蚕土豆.epub", "斗破苍穹", "天蚕土豆")
fn("[天蚕土豆]斗破苍穹.txt", "斗破苍穹", "天蚕土豆")
fn("【天蚕土豆】斗破苍穹.txt", "斗破苍穹", "天蚕土豆")
fn("斗破苍穹(天蚕土豆).txt", "斗破苍穹", "天蚕土豆")
fn("斗破苍穹（天蚕土豆）.txt", "斗破苍穹", "天蚕土豆")
fn("斗破苍穹 by 天蚕土豆.txt", "斗破苍穹", "天蚕土豆")
fn("《诡秘之主》（精校版全本）作者：爱潜水的乌贼.txt", "诡秘之主", "爱潜水的乌贼")
fn("《诡秘之主》[爱潜水的乌贼].txt", "诡秘之主", "爱潜水的乌贼")
fn("《大奉打更人》卖报小郎君.txt", "大奉打更人", "卖报小郎君")
fn("会说话的肘子_第一序列.txt", "第一序列", "会说话的肘子", "（作者_书名：右侧像书名、左侧像笔名 → 对调）")
fn("天蚕土豆_斗破苍穹.txt", "斗破苍穹", "天蚕土豆", "（作者_书名：天蚕前缀 + 土豆后缀）")
fn("爱潜水的乌贼-诡秘之主.txt", "诡秘之主", "爱潜水的乌贼")
fn("诡秘之主-爱潜水的乌贼.txt", "诡秘之主", "爱潜水的乌贼", "（书名-作者不误调）")
fn("第一序列_会说话的肘子.txt", "第一序列", "会说话的肘子")
fn("唐家三少_斗罗大陆.txt", "斗罗大陆", "唐家三少")
fn("大奉打更人_卖报小郎君.txt", "大奉打更人", "卖报小郎君")
fn("我吃西红柿_吞噬星空.txt", "吞噬星空", "我吃西红柿", "（作者前缀 我吃 + 后缀 西红柿）")
fn("张三_李四.txt", "张三", "李四", "（无信号：保持书名_作者）")

// MARK: 书名 / 作者顺序：歧义标记 + 书源交叉核对
check(P.parseFileName("张三_李四.txt").orderAmbiguous, "张三_李四 标记待核对")
check(P.parseFileName("会说话的肘子_第一序列.txt").orderAmbiguous, "对调后仍标记待核对")
check(!P.parseFileName("《斗破苍穹》作者：天蚕土豆.txt").orderAmbiguous, "明确标记不待核对")
check(!P.parseFileName("斗破苍穹(天蚕土豆).txt").orderAmbiguous, "括号作者不待核对")
check(!P.parseFileName("Harry Potter.txt").orderAmbiguous, "无分隔符不待核对")
check(P.titleLikeness("第一序列") > 0, "第一序列像书名")
check(P.titleLikeness("会说话的肘子") < 0, "会说话的肘子像笔名")
check(P.titleLikeness("我的1979") > 0, "我的X 像书名（不算 X的Y 笔名）")
eq(P.matchKey(" 《第一 序列》 "), "第一序列", "matchKey 去书名号空白")
typealias R = (name: String, author: String)
eq(P.orderVerdict(title: "会说话的肘子", author: "第一序列",
                  results: [R("第一序列", "会说话的肘子"), R("第一序列", "会说话的肘子"), R("会说话的肘子", "")]), .swap, "核对：对调")
eq(P.orderVerdict(title: "第一序列", author: "会说话的肘子",
                  results: [R("第一序列", "会说话的肘子")]), .keep, "核对：保持")
eq(P.orderVerdict(title: "张三", author: "李四", results: []), .unknown, "核对：无结果不动")
eq(P.orderVerdict(title: "第一序列", author: "会说话的肘子",
                  results: [R("第一序列", "别人")]), .unknown, "核对：同名书别的作者不算")
eq(P.orderVerdict(title: "A书", author: "B人",
                  results: [R("A书", ""), R("B人", "")]), .unknown, "核对：两边都只有书名 → 不动")
eq(P.orderVerdict(title: "A书", author: "B人",
                  results: [R("B人", ""), R("B人", ""), R("B人", "A书")]), .swap, "核对：多源只书名 + 一源全对 → 对调")
eq(P.orderVerdict(title: "同", author: "同", results: [R("同", "同")]), .unknown, "核对：两边相同不判")

// MARK: 文件名：注记清洗
fn("斗破苍穹（1-500章）.txt", "斗破苍穹", nil)
fn("斗破苍穹(1-500章).txt", "斗破苍穹", nil)
fn("斗破苍穹【完结】.txt", "斗破苍穹", nil)
fn("斗破苍穹[全本].txt", "斗破苍穹", nil)
fn("斗破苍穹 精校版.txt", "斗破苍穹", nil)
fn("斗破苍穹精校版.txt", "斗破苍穹", nil)
fn("斗破苍穹 txt", "斗破苍穹", nil)
fn("斗破苍穹txt全集下载.txt", "斗破苍穹", nil)
fn("【完结】斗破苍穹.txt", "斗破苍穹", nil)
fn("[精校]斗破苍穹.txt", "斗破苍穹", nil)
fn("斗破苍穹（全）.txt", "斗破苍穹", nil)
fn("斗破苍穹（第一卷）.txt", "斗破苍穹", nil)
fn("斗破苍穹（1-500章）作者：天蚕土豆【完结】.txt", "斗破苍穹", "天蚕土豆")
fn("斗破苍穹_天蚕土豆_精校版.txt", "斗破苍穹", "天蚕土豆")
fn("斗破苍穹(天蚕土豆)(1-1648章)【完结】.txt", "斗破苍穹", "天蚕土豆")

// MARK: 文件名：异常（「txt」书名 bug）
fn("txt", nil, nil)
fn(".txt", nil, nil)
fn("txt.txt", nil, nil)
fn("斗破苍穹.txt.txt", "斗破苍穹", nil)
fn("斗破苍穹.TXT", "斗破苍穹", nil)
fn("  ", nil, nil)
fn("", nil, nil)
fn("___.txt", nil, nil)
fn("\u{200B}\u{FEFF}.txt", nil, nil, "零宽字符")
fn("\u{200B}斗破\u{200D}苍穹\u{FEFF}.txt", "斗破苍穹", nil, "夹零宽字符")
fn("斗破苍穹\u{3000}作者：天蚕土豆.txt", "斗破苍穹", "天蚕土豆", "全角空格")
fn("/var/mobile/Inbox/斗破苍穹.txt", "斗破苍穹", nil, "路径")
fn("Harry Potter - J.K. Rowling.epub", "Harry Potter", "J.K. Rowling")
fn("Re-Zero.txt", "Re-Zero", nil, "纯 ASCII 连字符不切")
check(P.parseFileName("12345.txt").weak, "纯数字是弱书名")
check(P.parseFileName("download.txt").weak, "download 是弱书名")
check(P.parseFileName("新建文本文档 (2).txt").weak, "新建文本文档 是弱书名")
check(!P.parseFileName("斗破苍穹.txt").weak, "正常书名不弱")
check(P.parseFileName("斗破苍穹-12.txt").author == nil, "数字不当作者")
check(P.parseFileName("斗破苍穹-完结.txt").author == nil, "注记不当作者")
check(P.parseFileName("斗破苍穹_未知.txt").author == nil, "未知不当作者")

// MARK: cleanTitle
eq(P.cleanTitle("《斗破苍穹》"), "斗破苍穹", "clean 书名号")
eq(P.cleanTitle("斗破苍穹（1-500章）"), "斗破苍穹", "clean 章范围")
eq(P.cleanTitle("斗破苍穹 【完结】 [全本]"), "斗破苍穹", "clean 多注记")
eq(P.cleanTitle("（1-500章）"), "（1-500章）", "clean 全是注记时保留")
eq(P.stripExtensions("a.txt.txt.epub"), "a", "去多重扩展名")
eq(P.stripExtensions("v1.2"), "v1.2", "非扩展名点保留")

// MARK: 正文开头
let head1 = """
\u{FEFF}
书名：斗破苍穹
作者：天蚕土豆
内容简介：……

第一章 陨落的天才
"""
let h1 = P.scanTextHead(head1)
eq(h1.title, "斗破苍穹", "正文 书名：")
eq(h1.author, "天蚕土豆", "正文 作者：")
let h2 = P.scanTextHead("\n\n《凡人修仙传》\n作者:忘语\n\n第一章 山边小村\n")
eq(h2.title, "凡人修仙传", "正文 书名号行")
eq(h2.author, "忘语", "正文 作者:半角")
let h3 = P.scanTextHead("《雪中悍刀行》 作者：烽火戏诸侯\n正文")
eq(h3.title, "雪中悍刀行", "正文 同行书名号")
eq(h3.author, "烽火戏诸侯", "正文 同行作者")
let h4 = P.scanTextHead("本书由 www.xxx.com 整理\n\n剑来\n\n第一章 惊蛰\n")
eq(h4.firstLine, "剑来", "正文 第一行跳过广告")
eq(h4.title, nil, "正文 无书名行")
let h5 = P.scanTextHead("第一章 开始\n正文……")
eq(h5.firstLine, nil, "正文 章节标题不当书名")
let h6 = P.scanTextHead("【书名】：遮天\r\n【作者】：辰东\r\n")
eq(h6.title, "遮天", "正文 【书名】：")
eq(h6.author, "辰东", "正文 【作者】：")

// MARK: 解码
let utf8 = Data("书名：斗破苍穹\n作者：天蚕土豆".utf8)
eq(P.decodeHead(utf8).map { P.scanTextHead($0).title } ?? nil, "斗破苍穹", "解码 UTF-8")
var cut = Data("书名：斗破苍穹".utf8); cut.removeLast()   // 截断最后一个汉字
check(P.decodeHead(cut)?.hasPrefix("书名：斗破苍") == true, "解码 UTF-8 截断尾字节")
let bomUTF8 = Data([0xEF, 0xBB, 0xBF]) + Data("作者：辰东".utf8)
eq(P.decodeHead(bomUTF8).map { P.scanTextHead($0).author } ?? nil, "辰东", "解码 UTF-8 BOM")
func utf16(_ s: String, le: Bool, bom: Bool) -> Data {
    var d = Data()
    if bom { d.append(contentsOf: le ? [0xFF, 0xFE] : [0xFE, 0xFF]) }
    for u in s.utf16 { let a = UInt8(u & 0xFF), b = UInt8(u >> 8); d.append(contentsOf: le ? [a, b] : [b, a]) }
    return d
}
let sample16 = "Title test\n书名：遮天\n作者：辰东\nabcdefg hijk"
eq(P.decodeHead(utf16(sample16, le: true, bom: true)).map { P.scanTextHead($0).title } ?? nil, "遮天", "解码 UTF-16LE BOM")
eq(P.decodeHead(utf16(sample16, le: false, bom: true)).map { P.scanTextHead($0).author } ?? nil, "辰东", "解码 UTF-16BE BOM")
eq(P.decodeHead(utf16(sample16, le: true, bom: false)).map { P.scanTextHead($0).title } ?? nil, "遮天", "解码 UTF-16LE 无 BOM")
var odd = utf16(sample16, le: true, bom: true); odd.removeLast()
check(P.decodeHead(odd)?.contains("遮天") == true, "解码 UTF-16 奇数字节截断")
#if canImport(Darwin)
// GBK：「书名：斗破苍穹」
let gbk = Data([0xCA, 0xE9, 0xC3, 0xFB, 0xA3, 0xBA, 0xB6, 0xB7, 0xC6, 0xC6, 0xB2, 0xD4, 0xF1, 0xB7])
eq(P.decodeHead(gbk).map { P.scanTextHead($0).title } ?? nil, "斗破苍穹", "解码 GBK")
var gbkCut = gbk; gbkCut.removeLast()
check(P.decodeHead(gbkCut)?.contains("斗破苍") == true, "解码 GBK 截断")
#else
print("skip: GBK 用例（非 Darwin）")
#endif

// MARK: EPUB OPF
let opf = """
<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="2.0">
<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
<dc:title id="t1">诡秘之主（精校版）</dc:title>
<dc:creator opf:role="aut">爱潜水的乌贼</dc:creator>
<dc:language>zh</dc:language>
</metadata></package>
"""
let em = P.epubMetadata(opfXML: opf)
eq(em.title, "诡秘之主", "OPF dc:title 去注记")
eq(em.author, "爱潜水的乌贼", "OPF dc:creator")
let opf2 = "<metadata><title><![CDATA[Tom &amp; Jerry]]></title><creator>&#x5F20;&#19977;</creator></metadata>"
let em2 = P.epubMetadata(opfXML: opf2)
eq(em2.title, "Tom & Jerry", "OPF 无前缀 + CDATA + 实体")
eq(em2.author, "张三", "OPF 数字实体")
let em3 = P.epubMetadata(opfXML: "<metadata><dc:title>  </dc:title><dc:title>第二标题</dc:title><dc:creator>Unknown</dc:creator></metadata>")
eq(em3.title, "第二标题", "OPF 跳过空 title")
eq(em3.author, nil, "OPF Unknown 不当作者")

// MARK: 合并优先级
eq(P.resolve(fileName: "txt", textHead: "\n书名：斗破苍穹\n作者：天蚕土豆\n"), P.Meta(title: "斗破苍穹", author: "天蚕土豆"), "txt 文件名 → 正文书名")
eq(P.resolve(fileName: ".txt", textHead: "\n\n大奉打更人\n第一章\n"), P.Meta(title: "大奉打更人", author: nil), "空文件名 → 第一行")
eq(P.resolve(fileName: "txt.txt", textHead: "第一章 开始\n"), P.Meta(title: "未命名", author: nil), "什么都没有 → 未命名")
eq(P.resolve(fileName: "12345.txt", textHead: "书名：遮天\n"), P.Meta(title: "遮天", author: nil), "弱文件名让给正文书名")
eq(P.resolve(fileName: "12345.txt", textHead: "正文第一行很长很长很长很长很长很长很长很长很长很长很长很长很长很长很长很长"), P.Meta(title: "12345", author: nil), "弱文件名仍优于长正文")
eq(P.resolve(fileName: "斗破苍穹.txt", textHead: "书名：别的书\n作者：天蚕土豆"), P.Meta(title: "斗破苍穹", author: "天蚕土豆"), "文件名书名优先 + 正文作者")
eq(P.resolve(fileName: "斗破苍穹_某人.txt", textHead: "作者：天蚕土豆"), P.Meta(title: "斗破苍穹", author: "某人"), "文件名作者优先于正文")
eq(P.resolve(fileName: "book.epub", embeddedTitle: "诡秘之主", embeddedAuthor: "爱潜水的乌贼"), P.Meta(title: "诡秘之主", author: "爱潜水的乌贼"), "EPUB 元数据优先")
eq(P.resolve(fileName: "诡秘之主_乌贼.epub", embeddedTitle: "", embeddedAuthor: "未知"), P.Meta(title: "诡秘之主", author: "乌贼"), "EPUB 元数据为空回落文件名")
eq(P.resolve(fileName: "download.pdf", weakEmbeddedTitle: "Microsoft Word - 报告", weakEmbeddedAuthor: "李四"), P.Meta(title: "Microsoft Word - 报告", author: "李四"), "PDF 属性仅弱优先")
eq(P.resolve(fileName: "我的报告.pdf", weakEmbeddedTitle: "Untitled", weakEmbeddedAuthor: "李四"), P.Meta(title: "我的报告", author: "李四"), "PDF 文件名优先")

// MARK: 迁移判定
check(P.needsMigration(title: "txt", author: "天蚕土豆"), "迁移：书名 txt")
check(P.needsMigration(title: "斗破苍穹", author: "未知"), "迁移：作者未知")
check(P.needsMigration(title: "斗破苍穹", author: " "), "迁移：作者空")
check(!P.needsMigration(title: "斗破苍穹", author: "天蚕土豆"), "迁移：正常不动")
eq(P.storedFileStem("斗破苍穹作者：天蚕土豆_1A2B3C4D.txt"), "斗破苍穹作者：天蚕土豆", "落盘名去 UUID")
eq(P.storedFileStem("book_DEADBEEF.epub"), "book", "落盘名去 UUID 2")

print("book_meta_harness: \(passed) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
