import Foundation

setvbuf(stdout, nil, _IONBF, 0)
let label = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "?"
let srcPath = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "sources.json"
let keyword = CommandLine.arguments.count > 3 ? CommandLine.arguments[3] : "凡人修仙传"
let text = try! String(contentsOfFile: srcPath, encoding: .utf8)
let sources = try! BookSource.decode(from: text)
print("[\(label)] decoded \(sources.count) sources")

func resolve(_ rel: String, _ base: URL?) -> URL? {
    if let u = URLSanitizer.sanitize(rel) { return u }
    guard let base else { return nil }
    return URL(string: rel, relativeTo: base)?.absoluteURL
}

func run() async {
  for source in sources {
    print("\n========== [\(label)] \(source.bookSourceName) isVideoLike=\(source.isVideoLike)")
    let enc = keyword.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!
    let su = (source.searchUrl ?? "").replacingOccurrences(of: "{{key}}", with: enc).replacingOccurrences(of: "{{page}}", with: "1")
    guard let searchURL = resolve(su, source.bookSourceURL) else { print("bad search url"); continue }
    print("searchURL=\(searchURL)")
    var html = ""
    do { html = try await NetworkService.shared.fetchText(from: searchURL, headers: [:]) } catch { print("search fetch error \(error)"); continue }
    print("search body len=\(html.count) head=\(html.prefix(80))")
    let engine = RuleEngine()
    engine.setSource(source)
    engine.setBaseUrl(searchURL.absoluteString)
    var err: String?
    let rs = source.ruleSearch!
    let items = BookListAnalyzer.items(rule: rs.bookList ?? "", html: html, engine: engine, ruleError: &err)
    print("search items=\(items.count) err=\(err ?? "nil")")
    var firstBookUrl: URL?
    var firstName = ""
    for (i, item) in items.prefix(3).enumerated() {
        let name = BookListAnalyzer.field(rs.name, item: item, engine: engine)
        let bu = BookListAnalyzer.field(rs.bookUrl, item: item, engine: engine)
        let author = BookListAnalyzer.field(rs.author, item: item, engine: engine)
        let kind = BookListAnalyzer.field(rs.kind, item: item, engine: engine)
        let intro = BookListAnalyzer.field(rs.intro, item: item, engine: engine)
        print("  #\(i) name=\(name) bookUrl=\(bu) author=\(author.prefix(30)) kind=\(kind.prefix(60)) intro=\(intro.prefix(40))")
        if firstBookUrl == nil { firstBookUrl = resolve(bu, searchURL); firstName = name }
    }
    guard let bookURL = firstBookUrl else { print("no bookUrl"); continue }
    print("bookURL=\(bookURL)")
    var detail = ""
    do { detail = try await NetworkService.shared.fetchText(from: bookURL, headers: ["Referer": bookURL.absoluteString]) } catch { print("detail fetch error \(error)"); continue }
    print("detail len=\(detail.count)")
    let eps = VodPlaylistParser.episodes(from: detail, base: bookURL)
    print("VodPlaylistParser episodes=\(eps.count) first=\(eps.first.map { "\($0.name) \($0.url)" } ?? "-")")
    // VideoReaderView.extractToc
    let book = Book(id: "x", title: firstName, author: "", format: .txt, fileRelativePath: nil, remoteURL: bookURL.absoluteString, addedAt: Date(), fileSize: nil, sourceId: source.bookSourceUrl, bookUrl: bookURL.absoluteString)
    let e2 = RuleEngine()
    e2.setSource(source); e2.setBook(book); e2.setBaseUrl(bookURL.absoluteString)
    let toc = source.ruleToc!
    var err2: String?
    let titems = BookListAnalyzer.items(rule: toc.chapterList ?? "", html: detail, engine: e2, ruleError: &err2)
    print("toc items=\(titems.count) err=\(err2 ?? "nil")")
    var firstCh: String?
    for (i, item) in titems.prefix(3).enumerated() {
        let n = BookListAnalyzer.field(toc.chapterName, item: item, engine: e2)
        let u = BookListAnalyzer.field(toc.chapterUrl, item: item, engine: e2)
        print("  ch#\(i) name=\(n) url=\(u)")
        if firstCh == nil { firstCh = u }
    }
    if let ch = firstCh, let cu = resolve(ch, bookURL) {
        let asset = VideoPlayAsset.parse(cu.absoluteString, base: cu)
        #if PLAYTEST
        if asset.isExplicitMediaURL { await playTest(cu) }
        #endif
        print("chapter asset explicitMedia=\(asset.isExplicitMediaURL) direct=\(asset.isDirectMedia) type=\(asset.type)")
        let e3 = RuleEngine(); e3.setSource(source); e3.setBook(book); e3.setBaseUrl(cu.absoluteString)
        do {
            let raw = try e3.getString(source.ruleContent?.content ?? "", content: "<html></html>")
            print("content raw=\(raw.prefix(120)) intent=\(VideoIntentStore.shared.consume(page: cu.absoluteString) ?? "nil")")
        } catch { print("content error \(error)") }
    }
  }
}
final class Flag: @unchecked Sendable { var done = false }
let flag = Flag()
Task.detached { await run(); flag.done = true }
// 主线程必须跑 RunLoop：AVFoundation 的加载 / KVO 依赖主 RunLoop（信号量阻塞会让 AVPlayer 永远 status=unknown）
while !flag.done { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
print("[\(label)] DONE")
