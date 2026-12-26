import Foundation

// 外部导入链接解析（ExternalImportLinkParser）、打开文件路由（ExternalFileRoute）、
// 书架更新判定（ShelfUpdateRule）逻辑测试。
// 运行：bash tools/url_scheme_harness/run.sh（macOS，需 swiftc；CI 在构建前执行）

var failures = 0
var passed = 0
func check(_ cond: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
    if cond { passed += 1 } else { failures += 1; print("FAIL: \(name) \(detail())") }
}
func eq<T: Equatable>(_ a: T, _ b: T, _ name: String) { check(a == b, name, "got \(a), want \(b)") }

func parse(_ s: String) -> Result<ExternalImportLink, ExternalImportLinkError> {
    guard let url = URL(string: s) else { return .failure(.invalidSource) }
    do { return .success(try ExternalImportLinkParser.parse(url)) }
    catch let e as ExternalImportLinkError { return .failure(e) }
    catch { return .failure(.invalidSource) }
}
func link(_ kind: ExternalImportKind, _ remote: String) -> Result<ExternalImportLink, ExternalImportLinkError> {
    .success(ExternalImportLink(kind: kind, payload: .remote(URL(string: remote)!)))
}

// legado://import/<type>?src=
eq(parse("legado://import/bookSource?src=https://example.com/s.json"),
   link(.bookSource, "https://example.com/s.json"), "legado bookSource")
eq(parse("legado://import/rssSource?src=https://example.com/r.json"),
   link(.rssSource, "https://example.com/r.json"), "legado rssSource")
eq(parse("legado://import/replaceRule?src=https://example.com/p.json"),
   link(.replaceRule, "https://example.com/p.json"), "legado replaceRule")
eq(parse("legado://import/auto?src=https://example.com/a.json"),
   link(.auto, "https://example.com/a.json"), "legado auto")
eq(parse("LEGADO://import/BookSource?src=https://example.com/s.json"),
   link(.bookSource, "https://example.com/s.json"), "scheme/type 大小写不敏感")
eq(parse("yuedu://import/bookSource?src=https://example.com/s.json"),
   link(.bookSource, "https://example.com/s.json"), "yuedu 同 legado")

// 旧版 importonline
eq(parse("yuedu://booksource/importonline?src=https://example.com/s.json"),
   link(.bookSource, "https://example.com/s.json"), "yuedu booksource importonline")
eq(parse("yuedu://rsssource/importonline?src=https://example.com/r.json"),
   link(.rssSource, "https://example.com/r.json"), "yuedu rsssource importonline")
eq(parse("yuedu://replace/importonline?src=https://example.com/p.json"),
   link(.replaceRule, "https://example.com/p.json"), "yuedu replace importonline")
eq(parse("legado://booksource/importonline?src=https://example.com/s.json"),
   link(.bookSource, "https://example.com/s.json"), "legado booksource importonline")

// src 未编码且自身带 query（& 不应截断）
eq(parse("legado://import/bookSource?src=https://example.com/s.json?v=1&t=2"),
   link(.bookSource, "https://example.com/s.json?v=1&t=2"), "src 未编码带 &")
// src 在其他参数之后
eq(parse("legado://import/bookSource?from=qr&src=https://example.com/s.json"),
   link(.bookSource, "https://example.com/s.json"), "src 不是第一个参数")
// src 百分号编码
eq(parse("legado://import/rssSource?src=https%3A%2F%2Fexample.com%2Fr.json%3Fa%3D1%26b%3D2"),
   link(.rssSource, "https://example.com/r.json?a=1&b=2"), "src 整段编码")
// #requestWithoutUA 标记
eq(parse("legado://import/bookSource?src=https://example.com/s.json%23requestWithoutUA"),
   parse("legado://import/bookSource?src=https://example.com/s.json"), "requestWithoutUA 标记去掉")

// src 是编码过的 JSON
let jsonSrc = #"{"bookSourceUrl":"https://a.com","bookSourceName":"A"}"#
let encodedJSON = jsonSrc.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
eq(parse("legado://import/bookSource?src=\(encodedJSON)"),
   .success(ExternalImportLink(kind: .bookSource, payload: .json(jsonSrc))), "src 内嵌 JSON")

// 错误
eq(parse("legado://import/bookSource"), .failure(.missingSource), "缺 src")
eq(parse("legado://import/bookSource?src="), .failure(.missingSource), "src 空")
eq(parse("legado://import/httpTTS?src=https://example.com/t.json"), .failure(.unsupportedKind("httpTTS")), "httpTTS 不支持")
eq(parse("legado://import/theme?src=https://example.com/t.json"), .failure(.unsupportedKind("theme")), "theme 不支持")
eq(parse("yuedu://booksource/other?src=https://example.com/s.json"), .failure(.unsupportedKind("booksource/other")), "旧格式非 importonline")
eq(parse("https://example.com/import/bookSource?src=https://x.com/a.json"), .failure(.notImportLink), "http 不是导入链接")
eq(parse("legado://import/bookSource?src=ftp://example.com/s.json"), .failure(.invalidSource), "ftp 拒绝")
eq(parse("legado://import/bookSource?src=legado://import/bookSource?src=https://x.com/a.json"), .failure(.invalidSource), "嵌套 legado 链接拒绝")
eq(parse("legado://import/bookSource?src=not-a-url"), .failure(.invalidSource), "非链接非 JSON")
check(ExternalImportLinkParser.isImportScheme(URL(string: "yuedu://x")!), "isImportScheme yuedu")
check(!ExternalImportLinkParser.isImportScheme(URL(fileURLWithPath: "/tmp/a.json")), "isImportScheme file")

// 显示来源只给主机名
if case .success(let l) = parse("legado://import/bookSource?src=https://example.com/s.json?token=SECRET") {
    eq(l.payload.displaySource, "example.com", "displaySource 只显示主机")
} else { check(false, "displaySource parse") }

// JSON 嗅探
eq(ImportContentSniffer.detect(json: #"[{"bookSourceUrl":"https://a.com","bookSourceName":"A"}]"#), .bookSource, "sniff 书源数组")
eq(ImportContentSniffer.detect(json: "\u{feff}" + #"{"bookSourceUrl":"https://a.com"}"#), .bookSource, "sniff BOM")
eq(ImportContentSniffer.detect(json: #"{"sourceUrls":["https://a.com/1.json"]}"#), .bookSource, "sniff sourceUrls 包装")
eq(ImportContentSniffer.detect(json: #"[{"sourceName":"R","sourceUrl":"https://r.com","ruleArticles":"$.x"}]"#), .rssSource, "sniff 订阅源")
eq(ImportContentSniffer.detect(json: #"[{"name":"去广告","pattern":"广告","replacement":"","isRegex":false}]"#), .replaceRule, "sniff 替换规则")
eq(ImportContentSniffer.detect(json: #"{"foo":1}"#), nil, "sniff 未知对象")
eq(ImportContentSniffer.detect(json: "第一章 风起\n正文"), nil, "sniff 非 JSON")
check(ImportContentSniffer.isAppBackup(json: #"{"format":"legado-ios-backup","version":1}"#), "sniff 备份")

// 打开文件路由
eq(ExternalFileRoute.classify(ext: "cbz", head: nil), .comicArchive, "route cbz")
eq(ExternalFileRoute.classify(ext: "ZIP", head: nil), .comicArchive, "route zip")
eq(ExternalFileRoute.classify(ext: "epub", head: nil), .book, "route epub")
eq(ExternalFileRoute.classify(ext: "txt", head: "第一章 风起\n正文……"), .book, "route txt 书")
eq(ExternalFileRoute.classify(ext: "txt", head: #"[{"bookSourceUrl":"https://a.com"}]"#), .rules(.bookSource), "route txt 书源")
eq(ExternalFileRoute.classify(ext: "json", head: #"[{"pattern":"a","replacement":"b"}]"#), .rules(.replaceRule), "route json 替换")
eq(ExternalFileRoute.classify(ext: "json", head: #"{"sourceName":"R","sourceUrl":"https://r.com"}"#), .rules(.rssSource), "route json 订阅")
eq(ExternalFileRoute.classify(ext: "json", head: #"{"format":"legado-ios-backup","version":1}"#), .backup, "route json 备份")
eq(ExternalFileRoute.classify(ext: "json", head: #"{"x":1}"#), .unknownJSON, "route json 未知")
eq(ExternalFileRoute.classify(ext: "json", head: nil), .unknownJSON, "route json 读不到")

// 书架更新判定
eq(ShelfUpdateRule.newChapters(oldTotal: nil, oldLatest: nil, newTotal: 100, newLatest: "第100章"), 0, "update 首次只记基线")
eq(ShelfUpdateRule.newChapters(oldTotal: 100, oldLatest: "第100章", newTotal: 103, newLatest: "第103章"), 3, "update 新增 3 章")
eq(ShelfUpdateRule.newChapters(oldTotal: 100, oldLatest: "第100章 a", newTotal: 100, newLatest: "第100章 a "), 0, "update 无变化（空白）")
eq(ShelfUpdateRule.newChapters(oldTotal: 100, oldLatest: "第100章 a", newTotal: 100, newLatest: "第101章 b"), 0, "update 同数换标题不算（防误报）")
eq(ShelfUpdateRule.newChapters(oldTotal: 100, oldLatest: "x", newTotal: 98, newLatest: "y"), 0, "update 章节减少不算")
eq(ShelfUpdateRule.newChapters(oldTotal: 100, oldLatest: "x", newTotal: 0, newLatest: nil), 0, "update 空目录不算")

print("url-scheme harness: \(passed) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
