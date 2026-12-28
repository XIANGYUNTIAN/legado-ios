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

func run(_ name: String, routes: [String: String], keyword: String = "斗罗大陆", kind: SMContentKind = .text, dir: String? = nil) async -> SMGeneratedSource {
    let f = FixtureFetcher(dir: "\(fixtureDir)/\(dir ?? name)", routes: routes)
    var p = SourceMakerPipeline(fetcher: f)
    p.kind = kind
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

// ---------- 视频：苹果CMS（多线路 + encrypt=2）----------
let vRoutes = ["/": "home.html", "/index.php/vod/search.html": "search.html", "/voddetail/1.html": "detail.html", "/vodplay/1-1-1.html": "play.html"]
do {
    let g = await run("v", routes: vRoutes, keyword: "庆余年", kind: .video)
    expectEq(g.searchUrl, "/index.php/vod/search.html?wd={{key}}", "V searchUrl")
    expect(g.kind.legadoType == 4, "V 类型应为 4")
    expectEq(g.ruleToc["chapterList"], "class.stui-content__playlist.0@tag.a", "V 选集取第一条线路")
    expect(g.stage(.toc)?.message.hasPrefix("12 集") == true, "V 应 12 集：\(g.stage(.toc)?.message ?? "")")
    expect(g.notes.contains { $0.contains("2 组播放列表") && $0.contains("线路一") && $0.contains("8 集") }, "V 多线路说明：\(g.notes)")
    expectEq(g.ruleContent["content"], SMMedia.macCMSRule, "V 正文规则=苹果CMS 解码")
    expect(g.ruleContent["sourceRegex"] == nil, "V 静态可解时不写 sourceRegex")
    expectEq(g.stage(.content)?.samples.first, "https://vod.cdn-example.com/20240101/abc/index.m3u8", "V encrypt=2 解码")
    expect(g.stage(.content)?.message.hasPrefix("静态解析") == true, "V 静态解析：\(g.stage(.content)?.message ?? "")")
    expect(g.failedStages.isEmpty, "V 全部阶段应通过：\(g.failedStages)")
    expectEq(SMStageKind.content.title(for: .video), "媒体", "媒体阶段名")
}
do {
    var r = vRoutes
    r["/vodplay/1-1-1.html"] = "play_sniff.html"
    let g = await run("vs", routes: r, keyword: "庆余年", kind: .video, dir: "v")
    expectEq(g.ruleContent["content"], "@js:baseUrl", "VS 嗅探兜底正文规则")
    expectEq(g.ruleContent["sourceRegex"], SMMedia.sourceRegex(.video), "VS sourceRegex")
    expect(g.stage(.content)?.message.hasPrefix("需嗅探") == true, "VS 需嗅探：\(g.stage(.content)?.message ?? "")")
    expect(g.notes.contains { $0.contains("内部 ID") && $0.contains("xxyun") }, "VS 线路 ID 说明")
    expect(g.notes.contains { $0.contains("p,a,c,k,e,d") }, "VS 混淆脚本说明")
}

do {
    // 点击才播放的 DPlayer：嗅探兜底 + 写 webJs 自动点播放
    var r = vRoutes
    r["/vodplay/1-1-1.html"] = "play_tap.html"
    let g = await run("vt", routes: r, keyword: "庆余年", kind: .video, dir: "v")
    expectEq(g.ruleContent["content"], "@js:baseUrl", "VT 嗅探兜底正文规则")
    expectEq(g.ruleContent["webJs"], SMMedia.tapToPlayWebJs, "VT 点击播放 webJs")
    expect(g.notes.contains { $0.contains("需点击") }, "VT 点击播放说明：\(g.notes)")
}
do {
    // 普通嗅探页不写 webJs
    var r = vRoutes
    r["/vodplay/1-1-1.html"] = "play_sniff.html"
    let g = await run("vs2", routes: r, keyword: "庆余年", kind: .video, dir: "v")
    expect(g.ruleContent["webJs"] == nil, "VS 无播放按钮不写 webJs")
}

// ---------- 单元：无扩展名 HLS / Content-Type / 自动点击 ----------
do {
    func fullMatch(_ pattern: String, _ s: String) -> Bool {
        guard let rx = try? NSRegularExpression(pattern: "^(?:" + pattern + ")$") else { return false }
        return rx.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }
    func partial(_ pattern: String, _ s: String) -> Bool {
        guard let rx = try? NSRegularExpression(pattern: pattern) else { return false }
        return rx.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }
    let vr = SMMedia.sourceRegex(.video)
    let ar = SMMedia.sourceRegex(.audio)
    expect(NSRegularExpression.escapedPattern(for: "x").isEmpty == false && (try? NSRegularExpression(pattern: vr)) != nil, "sourceRegex 可编译")
    // 应命中（legado 整串 matches + 本 App 部分匹配都成立）
    for u in ["https://a.com/v/1/index.m3u8", "https://a.com/v/1.mp4?t=9", "https://cdn.a.com/hls/abc123",
              "https://cdn.a.com/hls/2024/abc/index?sign=1", "https://a.com/m3u8/xyz", "https://a.com/play/index?type=m3u8&id=3",
              "https://a.com/api/live?format=hls", "https://a.com/vod/88/playlist", "https://a.com/v/master?token=1",
              "https://a.com/x/chunklist.m3u8"] {
        expect(fullMatch(vr, u) && partial(vr, u), "视频 sourceRegex 应命中 \(u)")
    }
    // 不应命中：网页、脚本、解析器页、图片
    for u in ["https://a.com/vodplay/1-1-1.html", "https://a.com/static/hls/hls.min.js", "https://jx.a.com/?url=https://c.com/5.m3u8",
              "https://a.com/upload/poster.jpg", "https://a.com/playlist.html", "https://a.com/hls/style.css"] {
        expect(!fullMatch(vr, u), "视频 sourceRegex 不应整串命中 \(u)")
    }
    expect(fullMatch(ar, "https://a.com/mp3/7/001.mp3") && fullMatch(ar, "https://a.com/hls/ep1") && !fullMatch(ar, "https://a.com/v/1.mp4"), "音频 sourceRegex")
    // 分级
    let cls: [(String, Bool, SMMedia.SniffClass)] = [
        ("https://a.com/1.m3u8", false, .strong), ("https://a.com/hls/abc", false, .strong),
        ("https://a.com/play/index?type=m3u8", false, .strong), ("https://a.com/vod/playlist", false, .strong),
        ("https://a.com/hls/seg-001.ts", false, .reject), ("https://a.com/x/init.m4s", false, .reject),
        ("https://a.com/k/enc.key", false, .reject), ("https://a.com/static/hls.min.js", false, .reject),
        ("https://a.com/api/getStream?id=9", false, .weak), ("https://a.com/a/1.mp3", false, .weak),
        ("https://a.com/a/1.mp3", true, .strong), ("https://jx.a.com/?url=https://c.com/5.m3u8", false, .weak),
        ("/relative/hls/abc", false, .strong), ("https://a.com/hls/index.html", false, .weak),
    ]
    for (u, au, want) in cls {
        let got = SMMedia.classifySniffURL(u, includeAudio: au)
        expect(got == want, "classifySniffURL(\(u), audio=\(au)) = \(got.rawValue)，期望 \(want.rawValue)")
    }
    // Content-Type
    let ct: [(String, Bool, Bool)] = [
        ("application/vnd.apple.mpegurl", false, true), ("application/x-mpegURL; charset=utf-8", false, true),
        ("audio/mpegurl", false, true), ("audio/x-mpegurl", false, true), ("video/mp4", false, true),
        ("application/dash+xml", false, true), ("video/MP2T", false, false), ("audio/mpeg", false, false),
        ("audio/mpeg", true, true), ("audio/mp4", true, true), ("text/html", true, false),
        ("application/octet-stream", true, false), ("", true, false), ("application/json", false, false),
    ]
    for (t, au, want) in ct {
        expect(SMMedia.isMediaContentType(t, includeAudio: au) == want, "isMediaContentType(\(t), audio=\(au)) 应为 \(want)")
    }
    // 点击播放识别
    expect(SMMedia.needsTapToPlay(#"<div class="vjs-big-play-button"></div>"#), "tap: video.js 大按钮")
    expect(SMMedia.needsTapToPlay(#"<video poster="a.jpg" playsinline></video>"#), "tap: 无 src 的 video")
    expect(!SMMedia.needsTapToPlay(#"<video src="https://a.com/1.mp4" controls></video>"#), "tap: 有 src 的 video 不算")
    expect(!SMMedia.needsTapToPlay(#"<video autoplay muted></video>"#), "tap: autoplay 不算")
    expect(!SMMedia.needsTapToPlay("<div id=\"player\"></div>"), "tap: 普通容器不算")
    // 无扩展名 HLS 也算静态媒体地址
    expect(SMMedia.isMediaURL("/hls/abc123", kind: .video) && SMMedia.isMediaURL("https://a.com/p/index?type=m3u8", kind: .video), "isMediaURL 无扩展名 HLS")
    var a = SMMedia.analyzeMedia(html: #"<video id="v"><source src="/hls/2024/abc" type="application/x-mpegURL"></video>"#, pageURL: "https://x.example.com/play/1.html", kind: .video)
    expect(a.method == .tag && a.mediaURL == "https://x.example.com/hls/2024/abc", "无扩展名 HLS <source>：\(a)")
    a = SMMedia.analyzeMedia(html: "<div id=\"player\"></div>", pageURL: "https://x.example.com/play/1.html", kind: .video)
    expect(a.rules["sourceRegex"] == vr, "嗅探兜底 sourceRegex 为新正则")
    // webJs / 自动点击脚本基本形态（JS 在 App 内执行，这里只查结构）
    let js = SMMedia.tapToPlayWebJs
    expect(js.contains("__lgAutoPlay") && js.contains(".vjs-big-play-button") && js.contains(".dplayer-mobile-play")
           && js.contains(".art-control-play") && js.contains(".prism-big-play-btn") && js.contains("[class*=\"play\"]")
           && js.contains("muted = true") && js.hasSuffix("''"), "tapToPlayWebJs 结构")
    var depth = 0, minDepth = 0
    for ch in SMMedia.autoPlayCoreJS { if ch == "{" { depth += 1 } else if ch == "}" { depth -= 1; minDepth = min(minDepth, depth) } }
    expect(depth == 0 && minDepth == 0, "autoPlayCoreJS 花括号配平")
}

// ---------- 有声 ----------
let aRoutes = ["/": "home.html", "/search.php": "search.html", "/book/7.html": "book.html", "/play/7_1.html": "play.html"]
do {
    let g = await run("au", routes: aRoutes, keyword: "鬼吹灯", kind: .audio)
    expectEq(g.searchUrl, "/search.php?searchword={{key}}", "AU searchUrl")
    expect(g.kind.legadoType == 1, "AU 类型应为 1")
    expectEq(g.ruleToc["chapterList"], "id.playlist@tag.a", "AU 选集")
    expectEq(g.ruleToc["nextTocUrl"], "text.下一页@href", "AU 选集翻页")
    expect(g.stage(.toc)?.samples.first == "鬼吹灯 第001集", "AU 首集")
    expectEq(g.ruleContent["content"], "id.jp_audio@src", "AU <audio src>")
    expectEq(g.stage(.content)?.samples.first, "https://au.example.com/mp3/7/001.mp3", "AU 绝对地址")
    expect(g.failedStages.isEmpty, "AU 全部阶段应通过：\(g.failedStages)")
    expectEq(g.stage(.toc).map { _ in SMStageKind.toc.title(for: .audio) }, "选集", "选集阶段名")
}
do {
    var r = aRoutes
    r["/play/7_1.html"] = "play_js.html"
    let g = await run("aj", routes: r, keyword: "鬼吹灯", kind: .audio, dir: "au")
    expectEq(g.ruleContent["content"], SMMedia.jsVarRule("playUrl"), "AJ 脚本变量规则")
    expectEq(g.stage(.content)?.samples.first, "https://audio.cdn-example.com/7/001.m4a?sign=abc", "AJ 反转义")
}

// ---------- 单元：媒体 ----------
do {
    let k = SMContentKind.video
    func a(_ html: String, _ kind: SMContentKind = k) -> SMMediaAnalysis { SMMedia.analyzeMedia(html: html, pageURL: "https://x.example.com/play/1.html", kind: kind) }
    var r = a(#"<video id="v" src="//cdn.x.com/a.mp4"></video>"#)
    expect(r.method == .tag && r.mediaURL == "https://cdn.x.com/a.mp4" && r.rules["content"] == "id.v@src", "video src：\(r)")
    r = a(#"<video class="vjs"><source src="/hls/1/index.m3u8" type="application/x-mpegURL"></video>"#)
    expect(r.method == .tag && r.mediaURL == "https://x.example.com/hls/1/index.m3u8" && r.rules["content"] == "class.vjs@tag.source.0@src", "source src：\(r)")
    r = a(#"<script>var player_data={"url":"https%3A%2F%2Fa.com%2F1.m3u8","encrypt":1,"from":"lz"};</script>"#)
    expect(r.method == .maccms && r.mediaURL == "https://a.com/1.m3u8", "苹果CMS encrypt=1：\(r)")
    r = a(#"<script>var player_aaaa={"url":"https:\/\/a.com\/2.mp4","encrypt":0}</script>"#)
    expect(r.method == .maccms && r.mediaURL == "https://a.com/2.mp4", "苹果CMS encrypt=0：\(r)")
    r = a(#"<script>var player_aaaa={"url":"zzzz","encrypt":3}</script>"#)
    expect(r.method == .sniff && r.notes.contains { $0.contains("encrypt=3") } && r.rules["sourceRegex"] != nil, "苹果CMS 自定义加密 → 嗅探：\(r)")
    r = a(#"<script>player.setup({file: "https://a.com/v/3.m3u8?t=1"});</script>"#)
    expect(r.method == .jsVar && r.mediaURL == "https://a.com/v/3.m3u8?t=1" && r.rules["content"] == SMMedia.jsVarRule("file"), "JS 变量 file：\(r)")
    r = a(#"<script>load("https:\/\/b.com\/x\/4.mp4");</script>"#)
    expect(r.method == .regex && r.mediaURL == "https://b.com/x/4.mp4", "扩展名正则：\(r)")
    r = a(#"<iframe src="https://jx.example.com/?url=https%3A%2F%2Fc.com%2F5.m3u8&amp;next=1"></iframe>"#)
    expect(r.method == .iframeParam && r.mediaURL == "https://c.com/5.m3u8" && r.rules["content"] == SMMedia.iframeParamRule("url"), "iframe ?url=：\(r)")
    r = a(#"<div id="p"><iframe id="pf" src="/player/9.html"></iframe></div>"#)
    expect(r.method == .iframe && r.iframeURL == "https://x.example.com/player/9.html" && r.rules["content"] == "id.pf@src", "iframe：\(r)")
    r = a(#"<script>var cfg={drm:{widevine:{url:"https://lic"}}}</script><div id="p"></div>"#)
    expect(r.blocked?.contains("DRM") == true, "DRM 识别")
    r = a("<div>本集为VIP会员专享，请开通VIP后收听</div>", .audio)
    expect(r.method == .sniff && r.notes.contains { $0.contains("付费") }, "付费提示：\(r.notes)")
    r = a(#"<audio src="https://a.com/1.mp4"></audio><script>var url="https://a.com/2.mp3"</script>"#, .audio)
    expect(r.mediaURL == "https://a.com/1.mp4" || r.mediaURL == "https://a.com/2.mp3", "audio 标签兜底")
    expect(SMMedia.isMediaURL("/a/b.M3U8?x=1", kind: .video) && !SMMedia.isMediaURL("/a/b.html", kind: .video) && SMMedia.isMediaURL("x.m4a", kind: .audio), "isMediaURL")
    expectEq(SMMedia.jsUnescape("%u5E86%u4F59%u5E74%3A%2F"), "庆余年:/", "jsUnescape")
    for (t, want) in [("第01集", true), ("EP12", true), ("01", true), ("正片", true), ("第一期", true), ("鬼吹灯 第001集", true),
                      ("更新至第10集", false), ("首页", false), ("电视剧", false), ("HD中字", true)] {
        expect(SMMedia.isEpisodeLike(t) == want, "isEpisodeLike(\(t)) 应为 \(want)")
    }
    // 资源站：每集 <li><input><a title=集名>集名$地址</a><a javascript>报错</a></li>，分享页线路在前、m3u8 线路在后
    func zyLine(_ cls: String, _ path: (Int) -> String) -> String {
        "<div class=\"playlist \(cls)\">" + (1...6).map { i in
            "<li><input type=checkbox value=\"x\"><a title=\"第0\(i)集\" href=\"\(path(i))\">第0\(i)集$\(path(i))</a><a href=\"javascript:;\">我要报错</a></li><hr>"
        }.joined() + "<li><a href=\"/copy/all\">全选</a></li></div>"
    }
    let zy = "<h4>分享线路</h4>" + zyLine("share", { "https://v.cdn.example.com/share/\($0)abc" }) + "<h4>m3u8 线路</h4>" + zyLine("zym3u8", { "https://v.cdn.example.com/2025/\($0)/index.m3u8" })
    let ze = SMMedia.analyzeEpisodes(html: zy, pageURL: "https://zy.example.com/detail/1.html")
    expectEq(ze?.toc.rules["chapterList"], "class.zym3u8@tag.li!-1@tag.a.0", "资源站：取直链线路、去报错链接与尾行")
    expectEq(ze?.toc.rules["chapterName"], "title", "资源站：集名用 title")
    expectEq(ze.map { "\($0.toc.chapters.count) \($0.toc.chapters[0].title) \($0.toc.chapters[0].url)" }, "6 第01集 https://v.cdn.example.com/2025/1/index.m3u8", "资源站选集")
    expect(ze?.toc.note?.contains("直链") == true, "资源站线路说明：\(ze?.toc.note ?? "nil") \(ze?.lineCounts ?? [])")
    // 单集电影：只有「正片」一个播放链接
    let movie = #"<div class="info"><a href="/">首页</a></div><ul class="playlist"><li><a href="/vodplay/9-1-1.html">正片</a></li></ul>"#
    let e = SMMedia.analyzeEpisodes(html: movie, pageURL: "https://x.example.com/voddetail/9.html")
    expectEq(e?.toc.chapters.first?.title, "正片", "单集电影")
}

print(failures == 0 ? "source_maker_harness: \(checks) checks passed" : "source_maker_harness: \(failures)/\(checks) FAILED")
exit(failures == 0 ? 0 : 1)
