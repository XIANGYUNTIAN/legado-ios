import Foundation
setvbuf(stdout, nil, _IONBF, 0)
let text = try! String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
let sources = try! BookSource.decode(from: text)
print("decoded \(sources.count)")
let hg = sources[0]
let fixture = """
<html><body><main>
<article class="card"><a href="/video/abc-1"><img src="/uploads/x1.jpg"><p>标题一</p></a><a href="/user/u1">UP一</a></article>
<article class="card"><a href="/series/def-2"><img src="/uploads/x2.jpg"><p>连续剧二</p></a></article>
<article class="card"><a href="/photo/ghi-3"><img src="/uploads/x3.jpg"><p>图集三</p></a></article>
</main></body></html>
"""
// 1. exploreUrl kinds（复刻 ExploreService.evaluateExploreJS 的包装）
do {
  let e = RuleEngine(); e.setSource(hg); e.setBaseUrl(hg.bookSourceUrl)
  let raw = hg.exploreUrl ?? ""
  let script = String(raw.dropFirst(4))
  let lit = String(data: try JSONEncoder().encode(RuleEngine.rewriteJavaIdioms(script)), encoding: .utf8)!
  let wrapper = "(function(){ var __c = \(lit); var v; try { v = eval(__c); } catch (x) { if (x instanceof SyntaxError) { v = (new Function(__c))(); } else { throw x; } } if (v !== null && typeof v === 'object') { return JSON.stringify(v); } return (v === undefined || v === null) ? '' : String(v); })()"
  let out = try e.evalUrlJS(wrapper, result: "", key: nil, page: 1)
  print("KINDS prefix: \(out.prefix(160))")
} catch { print("KINDS error \(error)") }
// 2. bookList @js with Packages.org.jsoup
do {
  let e = RuleEngine(); e.setSource(hg); e.setBaseUrl("https://huangguo.video/videos?page=1")
  let rules = hg.ruleExplore!
  var err: String?
  let items = BookListAnalyzer.items(rule: rules.bookList ?? "", html: fixture, engine: e, ruleError: &err)
  print("BOOKLIST items=\(items.count) err=\(err ?? "nil")")
  for it in items {
    print("  name=\(BookListAnalyzer.field(rules.name, item: it, engine: e)) url=\(BookListAnalyzer.field(rules.bookUrl, item: it, engine: e)) cover=\(BookListAnalyzer.field(rules.coverUrl, item: it, engine: e)) kind=\(BookListAnalyzer.field(rules.kind, item: it, engine: e))")
  }
  // toc
  let toc = hg.ruleToc!
  e.setBaseUrl("https://huangguo.video/series/def-2")
  let tocHtml = "<html><body><h1>连续剧二</h1><div data-episode-list><a href=\"/video/e1\"><p>第1集</p></a><a href=\"/video/e2\"><p>第2集</p></a></div></body></html>"
  var err2: String?
  let t = BookListAnalyzer.items(rule: toc.chapterList ?? "", html: tocHtml, engine: e, ruleError: &err2)
  print("TOC items=\(t.count) err=\(err2 ?? "nil") first=\(t.first.map { BookListAnalyzer.field(toc.chapterName, item: $0, engine: e) + " " + BookListAnalyzer.field(toc.chapterUrl, item: $0, engine: e) } ?? "-")")
}
// 3. 异常不再被吞
do {
  let e = RuleEngine()
  _ = try e.getString("@js:notDefinedFn(1)", content: "x")
  print("EXC: no error?!")
} catch { print("EXC message: \(error.localizedDescription)") }
do {
  let e = RuleEngine()
  let v = try e.getString("@js:var d=org.jsoup.Jsoup.parse('<div class=a><span>x</span><span>y</span></div>'); d.select('div.a span').size()+':'+d.select('span').text()+':'+d.selectFirst('span').outerHtml()", content: "x")
  print("JSOUP misc: \(v)")
} catch { print("JSOUP misc err \(error)") }
// 4. 茶杯狐狸 content 两次求值（cache 标记）
do {
  let cf = sources[1]
  let e = RuleEngine(); e.setSource(cf)
  let book = Book(id: "x", title: "测试剧", author: "", format: .txt, fileRelativePath: nil, remoteURL: nil, addedAt: Date(), fileSize: nil, sourceId: cf.bookSourceUrl, bookUrl: "https://www.cupfox7.com/detail/1.html")
  e.setBook(book); e.setBaseUrl("https://www.cupfox7.com/play/1-1-1.html"); e.setChapter(title: "第\(Int.random(in: 1...99999))集", nextUrl: nil)
  let page = "<script>var player_aaaa={\"flag\":\"play\",\"encrypt\":0,\"link\":\"/play/1-1-1.html\",\"link_next\":\"/play/1-1-2.html\",\"url\":\"https:\\/\\/cdn.example.com\\/a\\/index.m3u8\",\"url_next\":\"https:\\/\\/cdn.example.com\\/b\\/index.m3u8\",\"from\":\"ffm3u8\"}</script>"
  let r1 = (try? e.getString(cf.ruleContent?.content ?? "", content: page)) ?? "ERR"
  print("CF first=\(r1) intent=\(VideoIntentStore.shared.peek(page: "https://www.cupfox7.com/play/1-1-1.html") ?? "nil")")
  let r2 = (try? e.getString(cf.ruleContent?.content ?? "", content: page)) ?? "ERR"
  print("CF second=\(r2) intent=\(VideoIntentStore.shared.peek(page: "https://www.cupfox7.com/play/1-1-1.html") ?? "nil")")
}
// 5. live probes
func probe(_ s: String) async {
  do { let t = try await NetworkService.shared.fetchText(from: URL(string: s)!, headers: [:]); print("LIVE \(s) len=\(t.count) maccms=\(t.contains("player_aaaa")) head=\(t.prefix(120).replacingOccurrences(of: "\n", with: " "))") }
  catch { print("LIVE \(s) error \(error.localizedDescription)") }
}
let sem = DispatchSemaphore(value: 0)
Task {
  await probe("https://huangguo.video/videos?page=1")
  await probe("https://www.cupfox7.com/vodshow/guochandongman/page/1.html")
  sem.signal()
}
sem.wait()
