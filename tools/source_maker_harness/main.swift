import Foundation

// 制作书源启发式逻辑测试：三套典型站点静态夹具（PC 笔趣阁 / 手机版 / 表格搜索 + 倒序目录），
// 用假抓取器跑完整管线，断言生成的 searchUrl 与各阶段规则，并用规则回放核对抽取结果。
// usage: bash tools/source_maker_harness/run.sh

let fixtureDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "fixtures"
var failures = 0
var checks = 0

func expect(_ cond: Bool, _ msg: @autoclosure () -> String) {
    checks += 1
    if !cond { failures += 1; print("  ✗ " + msg()) }
}
func expectEq(_ a: String?, _ b: String, _ what: String) {
    expect(a == b, "\(what): got \(a.map { "「\($0)」" } ?? "nil")，期望「\(b)」")
}

/// 假抓取器：按 URL 路径映射到夹具文件；解析 legado 地址规则里的 `,{选项}`
struct FixtureFetcher: SMFetcher {
    let dir: String
    let routes: [String: String]
    func fetch(_ r: SMPageRequest) async -> SMPage {
        var rule = r.rule
        if let i = rule.range(of: ",{") { rule = String(rule[..<i.lowerBound]) }
        rule = rule.replacingOccurrences(of: "{{key}}", with: (r.key ?? "").addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")
        let abs = SourceMakerCore.resolve(rule, base: r.baseUrl)
        guard let u = URL(string: abs) else { return SMPage(error: "bad url \(abs)") }
        let path = u.path.isEmpty ? "/" : u.path
        guard let file = routes[path] ?? routes[path + "/"], let html = try? String(contentsOfFile: "\(dir)/\(file)", encoding: .utf8) else {
            return SMPage(url: abs, error: "HTTP 404")
        }
        return SMPage(html: html, url: abs)
    }
}

func run(_ name: String, routes: [String: String], keyword: String = "斗罗大陆") async -> SMGeneratedSource {
    let f = FixtureFetcher(dir: "\(fixtureDir)/\(name)", routes: routes)
    let p = SourceMakerPipeline(fetcher: f)
    let g = await p.run(siteURL: "https://\(name).example.com/", keyword: keyword)
    print("[\(name)] \(g.siteName) 置信度 \(String(format: "%.2f", g.confidence))")
    print("  searchUrl: \(g.searchUrl)")
    for (k, v) in [("ruleSearch", g.ruleSearch), ("ruleBookInfo", g.ruleBookInfo), ("ruleToc", g.ruleToc), ("ruleContent", g.ruleContent)] {
        print("  \(k): " + v.keys.sorted().map { "\($0)=\(v[$0]!)" }.joined(separator: " | "))
    }
    for s in g.stages { print("  [\(s.ok ? "OK" : "FAIL")] \(s.kind.title) \(String(format: "%.2f", s.score)) \(s.message) :: \(s.samples.prefix(3).joined(separator: " / ").prefix(120))") }
    for n in g.notes { print("  note: \(n)") }
    return g
}

// ---------- A ----------
do {
    let g = await run("a", routes: ["/": "home.html", "/modules/article/search.php": "search.html", "/0_1/": "book.html", "/0_1/1.html": "chapter.html"])
    expectEq(g.searchUrl, "/modules/article/search.php,{\"method\":\"POST\",\"body\":\"searchtype=articlename&searchkey={{key}}\",\"charset\":\"gbk\"}", "A searchUrl")
    expectEq(g.ruleSearch["bookList"], "class.novelslist2@tag.li!0", "A bookList")
    expectEq(g.ruleSearch["name"], "tag.a.0@text", "A name")
    expectEq(g.ruleSearch["bookUrl"], "tag.a.0@href", "A bookUrl")
    expectEq(g.ruleSearch["author"], "class.s4@text", "A author")
    expectEq(g.ruleSearch["lastChapter"], "tag.a.1@text", "A lastChapter")
    expectEq(g.ruleBookInfo["author"], "[property=\"og:novel:author\"]@content", "A info author")
    expectEq(g.ruleToc["chapterList"], "id.list@tag.a[12:]", "A chapterList")
    expectEq(g.ruleContent["content"], "id.content@html", "A content")
    expect(g.ruleContent["replaceRegex"]?.contains("请记住本书首发域名") == true, "A 广告清洗未命中")
    expect(g.ruleContent["nextContentUrl"] == nil, "A 不应有章内分页（只有下一章）")
    expect(g.stage(.toc)?.message.hasPrefix("1100 章") == true, "A 目录应 1100 章：\(g.stage(.toc)?.message ?? "")")
    expect(g.stage(.toc)?.samples.first == "第1章 章节标题1", "A 首章应为第1章")
    expect(g.failedStages.isEmpty, "A 全部阶段应通过：\(g.failedStages)")
}

// ---------- B ----------
do {
    let g = await run("b", routes: ["/": "home.html", "/s.php": "search.html", "/book/1/": "book.html", "/book/1/list/": "toc1.html",
                                    "/book/1/list/2/": "toc2.html", "/book/1/list/3/": "toc3.html", "/book/1/1.html": "chapter.html"])
    expectEq(g.searchUrl, "/s.php?q={{key}}", "B searchUrl")
    expectEq(g.ruleSearch["bookList"], "class.hot_sale", "B bookList")
    expectEq(g.ruleSearch["name"], "class.title@text", "B name")
    expectEq(g.ruleSearch["bookUrl"], "tag.a.0@href", "B bookUrl")
    expectEq(g.ruleSearch["author"], "class.author@text##^.*?者[：:]\\s*", "B author")
    expectEq(g.ruleBookInfo["name"], "class.name@text", "B info name")
    expectEq(g.ruleSearch["intro"], "class.review@text", "B intro")
    expectEq(g.ruleSearch["coverUrl"], "tag.img.0@src", "B coverUrl")
    expectEq(g.ruleBookInfo["tocUrl"], "text.查看完整目录@href", "B tocUrl")
    expectEq(g.ruleToc["chapterList"], "class.chapter@tag.a", "B chapterList")
    expectEq(g.ruleToc["nextTocUrl"], "text.下一页@href", "B nextTocUrl")
    expectEq(g.ruleContent["content"], "id.chaptercontent@html", "B content")
    expectEq(g.ruleContent["nextContentUrl"], "id.pb_next@href", "B nextContentUrl")
    expect(g.ruleContent["replaceRegex"]?.contains("天才一秒记住") == true, "B 广告清洗未命中")
    // 回放：作者清洗
    if let html = g.pages["search"]?.html {
        let doc = SMHTML.parse(html)
        let first = SMRuleEval.elements(g.ruleSearch["bookList"] ?? "", root: doc).first
        expectEq(first.map { SMRuleEval.string(g.ruleSearch["author"] ?? "", root: $0) }, "唐家三少", "B 回放作者")
    }
    expect(g.failedStages.isEmpty, "B 全部阶段应通过：\(g.failedStages)")
}

// ---------- C ----------
do {
    let g = await run("c", routes: ["/": "home.html", "/search.html": "search.html", "/book/1.html": "book.html", "/read/1/1.html": "chapter.html"])
    expectEq(g.searchUrl, "/search.html?t=1&searchkey={{key}}", "C searchUrl")
    expectEq(g.ruleSearch["bookList"], "class.grid@tag.tr!0", "C bookList")
    expectEq(g.ruleSearch["author"], "tag.td.2@text", "C author")
    expectEq(g.ruleSearch["wordCount"], "tag.td.3@text", "C wordCount")
    expectEq(g.ruleBookInfo["author"], "[name=\"og:novel:author\"]@content", "C info author (name=)")
    expectEq(g.ruleToc["chapterList"], "-class.clist@tag.a", "C 倒序目录")
    expect(g.stage(.toc)?.samples.first == "序章 唐三", "C 倒序后首章应为序章：\(g.stage(.toc)?.samples.first ?? "")")
    expectEq(g.ruleContent["content"], "id.booktxt@html", "C content")
    expect(g.failedStages.isEmpty, "C 全部阶段应通过：\(g.failedStages)")
}

// ---------- 单元：拦截识别 / 解析器 ----------
expect(SourceMakerCore.detectBlock("<html><head><title>Just a moment...</title></head><body><div id=\"cf-browser-verification\"></div></body></html>")?.contains("Cloudflare") == true, "Cloudflare 识别")
expect(SourceMakerCore.detectBlock("<html><body><form><input name=u><input type=password name=p></form>请先登录</body></html>")?.contains("登录") == true, "登录识别")
let parsed = SMHTML.parse("<ul><li>a<li>b &amp; c<li><a href=x>d</a></ul><p>x<div>y</div>")
expectEq(String(parsed.descendants(tag: "li").count), "3", "隐式闭合 li")
expectEq(parsed.descendants(tag: "li")[1].textContent, "b & c", "实体解码")
expectEq(SourceMakerPipeline.addWebViewOption("/s?q={{key}},{\"charset\":\"gbk\"}"), "/s?q={{key}},{\"webView\":true,\"charset\":\"gbk\"}", "webView 选项")
expectEq(SourceMakerCore.cleanupRegex(text: "作者：唐家三少 | 连载", value: "唐家三少"), "##^.*[：:]\\s*|\\s*[|｜/／\\s·].*$", "清洗正则")

// ---------- 单元：AI 建议校验 / 解析 ----------
do {
    let dir = "\(fixtureDir)/b"
    let search = (try? String(contentsOfFile: "\(dir)/search.html", encoding: .utf8)) ?? ""
    let good = SourceMakerCore.searchWithRules(html: search, pageURL: "https://b.example.com/s.php", keyword: "斗罗大陆",
                                               rules: ["bookList": "class.hot_sale", "name": "class.title@text", "bookUrl": "tag.a@href"])
    expectEq(good.map { String($0.items.count) }, "3", "AI 建议（正确）校验通过")
    let bad = SourceMakerCore.searchWithRules(html: search, pageURL: "https://b.example.com/s.php", keyword: "斗罗大陆",
                                              rules: ["bookList": "class.nope", "name": "text", "bookUrl": "href"])
    expect(bad == nil, "AI 建议（错误）应被拒绝")
    let toc = (try? String(contentsOfFile: "\(dir)/toc1.html", encoding: .utf8)) ?? ""
    expectEq(SourceMakerCore.tocWithRules(html: toc, pageURL: "https://b.example.com/book/1/list/", rules: ["chapterList": "class.chapter@tag.li@tag.a"]).map { String($0.chapters.count) }, "100", "AI 目录规则校验")
    let ch = (try? String(contentsOfFile: "\(dir)/chapter.html", encoding: .utf8)) ?? ""
    expect(SourceMakerCore.contentWithRules(html: ch, rules: ["content": "id.chaptercontent@html"]) != nil, "AI 正文规则校验")
    let parsed = SMAIPrompt.parse("好的：\n```json\n{\"bookList\": \"class.hot_sale\", \"name\": \"class.title@text\", \"n\": 1}\n```")
    expectEq(parsed["bookList"], "class.hot_sale", "AI 回复解析")
    expect(parsed["n"] == nil, "AI 回复非字符串值应忽略")
    let sk = SourceMakerCore.skeleton(ch)
    expect(!sk.contains("<script") && sk.contains("chaptercontent"), "骨架去脚本且保留 id")
}

print(failures == 0 ? "source_maker_harness: \(checks) checks passed" : "source_maker_harness: \(failures)/\(checks) FAILED")
exit(failures == 0 ? 0 : 1)
