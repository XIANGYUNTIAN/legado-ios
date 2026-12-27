import Foundation

// MARK: - 制作书源：有声（bookSourceType 1）/ 视频（bookSourceType 4）专用启发式
//
// 纯 Foundation，与 SourceMakerCore 一起进 tools/source_maker_harness 逻辑测试。
// - 选集：集 / 话 / 期 / EP / 第N集 识别；多线路（多组播放列表）取第一组并记下其余；
// - 媒体：<audio>/<video>/<source> src → 苹果CMS player_aaaa / player_data（encrypt 0/1/2 解码）
//   → 页面脚本变量（url/src/playUrl/now…）→ 扩展名正则 → iframe ?url= 参数 → iframe 页；
// - 静态解不出时：正文规则退为 `@js:baseUrl`（交给播放器嗅探本页）+ ruleContent.sourceRegex，
//   并如实说明 DRM / 加密播放器 / 需登录付费。
//
// 生成的规则只用 JSoup 默认语法或整段 `@js:`（result = 页面 HTML），本 App 与 Android legado 都能执行。
// 注意：不输出 legado 的 `,{"webView":true}` 章节地址（本 App 视频链路只认 `##$##` 形式）。

struct SMMediaAnalysis: Sendable {
    enum Method: String, Sendable {
        /// 目录里直接是媒体直链
        case direct
        /// <audio>/<video>/<source> 标签属性
        case tag
        /// 苹果CMS player_aaaa / player_data
        case maccms
        /// 页面脚本变量
        case jsVar
        /// 扩展名正则兜底
        case regex
        /// iframe 地址参数里带直链（解析器 ?url=）
        case iframeParam
        /// 播放器在 iframe 页里（播放时嗅探 iframe 页）
        case iframe
        /// 静态解不出，播放时 WebView 嗅探本页
        case sniff
    }

    var method: Method
    /// 静态解出的媒体直链（已解码、绝对地址）；嗅探类为 nil
    var mediaURL: String?
    /// ruleContent 字段（content / sourceRegex）
    var rules: [String: String]
    /// 播放器 iframe 地址（method == .iframe 时供管线再抓一层）
    var iframeURL: String?
    /// 说明（线路 / 加密 / 登录 …）
    var notes: [String] = []
    /// 明确无法播放的原因（DRM 等）
    var blocked: String?
    /// 阶段消息用的简短描述
    var label: String

    /// 生成的规则是否能在抓取时直接拿到地址（否则依赖播放时嗅探）
    var isStatic: Bool { mediaURL != nil && method != .iframe && method != .sniff }
}

enum SMMedia {

    // MARK: 扩展名 / 判定

    static let videoExts = ["m3u8", "mp4", "flv", "m4v", "webm", "mpd", "mov"]
    static let audioExts = ["mp3", "m4a", "aac", "m3u8", "ogg", "flac", "wav", "opus"]

    static func exts(_ kind: SMContentKind) -> [String] { kind == .audio ? audioExts : videoExts }

    /// legado sourceRegex（legado 整串 matches，本 App 部分匹配，两边都成立）
    static func sourceRegex(_ kind: SMContentKind) -> String {
        ".*\\.(" + exts(kind).joined(separator: "|") + ")(\\?.*)?"
    }

    /// 绝对或相对地址，路径以媒体扩展名结尾（m3u8 出现在路径任意处也算）
    static func isMediaURL(_ raw: String, kind: SMContentKind) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !s.contains("<"), !s.contains(" "), !s.lowercased().hasPrefix("blob:"),
              !s.lowercased().hasPrefix("data:"), !s.lowercased().hasPrefix("javascript") else { return false }
        let pathPart = s.split(separator: "?", maxSplits: 1).first.map(String.init) ?? s
        let path = (pathPart.split(separator: "#", maxSplits: 1).first.map(String.init) ?? pathPart).lowercased()
        if exts(kind).contains(where: { path.hasSuffix("." + $0) }) { return true }
        return path.contains(".m3u8")
    }

    static func absolute(_ raw: String, base: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\/", with: "/")
        s = s.replacingOccurrences(of: "&amp;", with: "&")
        if s.hasPrefix("//") { return "https:" + s }
        if s.lowercased().hasPrefix("http") { return s }
        return SourceMakerCore.resolve(s, base: base)
    }

    // MARK: 解码

    /// JS `unescape`：%XX 与 %uXXXX（UTF-8 多字节 %XX 序列按字节拼回）
    static func jsUnescape(_ s: String) -> String {
        var out = ""
        var bytes: [UInt8] = []
        func flush() {
            if !bytes.isEmpty { out += String(decoding: bytes, as: UTF8.self); bytes.removeAll() }
        }
        let chars = Array(s)
        var i = 0
        while i < chars.count {
            if chars[i] == "%", i + 5 < chars.count, chars[i + 1] == "u" || chars[i + 1] == "U",
               let code = UInt32(String(chars[(i + 2)...(i + 5)]), radix: 16), let scalar = Unicode.Scalar(code) {
                flush(); out.unicodeScalars.append(scalar); i += 6; continue
            }
            if chars[i] == "%", i + 2 < chars.count, let b = UInt8(String(chars[(i + 1)...(i + 2)]), radix: 16) {
                if b < 0x80 { flush(); out.unicodeScalars.append(Unicode.Scalar(b)) } else { bytes.append(b) }
                i += 3; continue
            }
            flush(); out.append(chars[i]); i += 1
        }
        flush()
        return out
    }

    static func base64Decode(_ s: String) -> String? {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        guard let d = Data(base64Encoded: t) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// JSON 字符串字面量内容（不含引号）→ 实际字符串（\/、\uXXXX、\" …）
    static func decodeJSONString(_ inner: String) -> String {
        if let d = "\"\(inner)\"".data(using: .utf8),
           let v = try? JSONSerialization.jsonObject(with: d, options: [.fragmentsAllowed]) as? String {
            return v
        }
        return inner.replacingOccurrences(of: "\\/", with: "/")
    }

    // MARK: 苹果CMS

    struct MacCMSPlayer: Sendable, Equatable {
        var rawURL: String
        var encrypt: Int
        var from: String
        /// 按 encrypt 解码后的地址（不一定是直链）
        var decoded: String?
    }

    static func firstMatch(_ pattern: String, in text: String, group: Int = 1, options: NSRegularExpression.Options = [.caseInsensitive]) -> String? {
        guard let rx = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
        let ns = text as NSString
        guard let m = rx.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges > group, m.range(at: group).location != NSNotFound else { return nil }
        return ns.substring(with: m.range(at: group))
    }

    static func macCMSPlayer(in html: String) -> MacCMSPlayer? {
        guard let obj = firstMatch(#"(?:player_aaaa|player_data)\s*=\s*(\{[\s\S]*?\})\s*(?:;|</script>|\n)"#, in: html) else { return nil }
        // 苹果CMS 输出的是严格 JSON：先整体解析（顶层键，避开 vod_data 里的同名键），失败再按正则取
        let parsed = (try? JSONSerialization.jsonObject(with: Data(obj.utf8))) as? [String: Any]
        func field(_ name: String) -> String? {
            if let parsed {
                if let v = parsed[name] as? String { return v }
                if let v = parsed[name] as? NSNumber { return v.stringValue }
                return nil
            }
            if let s = firstMatch("[{,]\\s*[\"']?\(name)[\"']?\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)\"", in: obj) { return decodeJSONString(s) }
            if let s = firstMatch("[{,]\\s*[\"']?\(name)[\"']?\\s*:\\s*'([^']*)'", in: obj) { return s }
            return firstMatch("[{,]\\s*[\"']?\(name)[\"']?\\s*:\\s*(-?[0-9]+)", in: obj)
        }
        guard let url = field("url"), !url.isEmpty else { return nil }
        let encrypt = Int(field("encrypt") ?? "0") ?? 0
        var p = MacCMSPlayer(rawURL: url, encrypt: encrypt, from: field("from") ?? "", decoded: nil)
        switch encrypt {
        case 0: p.decoded = url
        case 1: p.decoded = jsUnescape(url)
        case 2: p.decoded = base64Decode(url).map(jsUnescape)
        default: p.decoded = nil
        }
        return p
    }

    // MARK: 规则（整段 @js:，result 为页面 HTML）

    /// 苹果CMS 播放配置 → 直链（legado 与本 App 均可执行：unescape / java.base64Decode）
    static let macCMSRule = #"@js:var h=String(result),u='';var m=h.match(/(?:player_aaaa|player_data)\s*=\s*(\{[\s\S]*?\})\s*(?:;|<\/script>|\n)/);if(m){try{var j=JSON.parse(m[1]);u=String(j.url||'');var e=String(j.encrypt||'0');if(e=='2'){u=unescape(String(java.base64Decode(u)))}else if(e=='1'){u=unescape(u)}}catch(x){}}if(u.indexOf('//')==0){u='https:'+u}u"#

    static func jsVarRule(_ name: String) -> String {
        #"@js:var h=String(result).replace(/\\\//g,'/');var m=h.match(/\b"# + name + #"\s*[:=]\s*["']([^"']+)["']/);var u=m?m[1]:'';if(u.indexOf('//')==0){u='https:'+u}u"#
    }

    static func regexRule(_ kind: SMContentKind) -> String {
        let alt = exts(kind).joined(separator: "|")
        return #"@js:var h=String(result).replace(/\\\//g,'/');var m=h.match(/https?:\/\/[^\s"'<>?&=]+?\.(?:"# + alt + #")(?:\?[^\s"'<>]*)?(?=["'\s<>&]|$)/i);m?m[0]:''"#
    }

    static func iframeParamRule(_ param: String) -> String {
        #"@js:var m=String(result).match(/<iframe[^>]+src\s*=\s*["']([^"']+)["']/i);var u='';if(m){var q=m[1].replace(/&amp;/g,'&').match(/[?&#]"# + param + #"=([^&#]+)/);if(q){u=decodeURIComponent(q[1])}}u"#
    }

    /// 嗅探兜底：返回本页地址，播放器（VideoReaderView / AudioSession）对它做 WebView 嗅探
    static let sniffRule = "@js:baseUrl"

    // MARK: 拦截 / 加密 / 付费

    static func drmHint(_ html: String) -> String? {
        let l = html.lowercased()
        if l.contains("widevine") || l.contains("fairplay") || l.contains("playready") || l.contains("drmtoday")
            || l.contains("com.apple.fps") || l.contains("\"drm\"") || l.contains("drm:") {
            return "播放器使用 DRM（Widevine / FairPlay / PlayReady）加密，外部播放器无法解密，生成的书源大概率不能播放。"
        }
        return nil
    }

    static func encryptedPlayerHint(_ html: String) -> String? {
        if html.contains("eval(function(p,a,c,k,e") {
            return "播放地址藏在打包混淆（p,a,c,k,e,d）的脚本里，无法静态解出，播放时改用 WebView 嗅探。"
        }
        if SourceMakerCore.matches(html, "CryptoJS\\.(AES|DES|TripleDES|Rabbit)\\.decrypt") {
            return "播放地址由页面脚本 AES/DES 解密得到，无法静态解出，播放时改用 WebView 嗅探。"
        }
        return nil
    }

    static func paywallHint(_ text: String) -> String? {
        let words = "(登录|登陆)后(才能|即可)?(观看|收听|播放|继续)|开通\\s*VIP|VIP\\s*(会员)?专享|会员专享|购买本(集|章|节目)|付费(收听|观看|节目)|需要付费|余额不足"
        if SourceMakerCore.matches(text, words) {
            return "页面提示需要登录 / 会员 / 付费才能播放，自动生成的书源无法携带登录状态（需手写 loginUrl 或在「原网页」登录后由 Cookie 带上）。"
        }
        return nil
    }

    // MARK: 媒体分析

    static func analyzeMedia(html: String, pageURL: String, kind: SMContentKind) -> SMMediaAnalysis {
        let doc = SMHTML.parse(html)
        let unescaped = html.replacingOccurrences(of: "\\/", with: "/")
        var notes: [String] = []
        let drm = drmHint(html)

        // 1) <audio>/<video>/<source> 标签
        let mediaTags = doc.descendants().filter { ["audio", "video", "source"].contains($0.tag) }
        for e in mediaTags {
            for attr in ["src", "data-src", "data-url"] {
                let v = e.attr(attr)
                guard isMediaURL(v, kind: kind) || (!v.isEmpty && e.tag != "source" && (e.tag == (kind == .audio ? "audio" : "video")) && !v.lowercased().hasPrefix("blob:") && v.contains("/")) else { continue }
                let sel = SourceMakerCore.docSelector(e, doc: doc)
                let rule = sel + "@" + attr
                let got = SMRuleEval.string(rule, root: doc)
                guard !got.isEmpty else { continue }
                return SMMediaAnalysis(method: .tag, mediaURL: absolute(got, base: pageURL),
                                       rules: ["content": rule], notes: drm.map { [$0] } ?? [], blocked: drm,
                                       label: "<\(e.tag) \(attr)> 标签")
            }
        }

        // 2) 苹果CMS
        if let p = macCMSPlayer(in: html) {
            if let d = p.decoded, isMediaURL(d, kind: kind) {
                return SMMediaAnalysis(method: .maccms, mediaURL: absolute(d, base: pageURL),
                                       rules: ["content": macCMSRule], notes: drm.map { [$0] } ?? [], blocked: drm,
                                       label: "苹果CMS 播放配置（encrypt=\(p.encrypt)\(p.from.isEmpty ? "" : "，线路 \(p.from)")）")
            }
            if p.decoded == nil {
                notes.append("苹果CMS 播放配置用了站点自定义加密（encrypt=\(p.encrypt)），无法静态解码，播放时改用 WebView 嗅探。")
            } else if let d = p.decoded, d.lowercased().hasPrefix("http") || d.hasPrefix("//") {
                notes.append("苹果CMS 播放配置里的地址是解析页而非直链（\(String(d.prefix(60)))），播放时用 WebView 嗅探。")
            } else {
                notes.append("苹果CMS 线路「\(p.from.isEmpty ? "未知" : p.from)」的 url 是站点内部 ID（\(String((p.decoded ?? p.rawURL).prefix(24)))），要靠站点播放器解析，播放时用 WebView 嗅探。")
            }
        }

        // 3) 脚本变量
        let names = ["playUrl", "play_url", "playurl", "videoUrl", "video_url", "audioUrl", "audio_url", "musicUrl",
                     "mp3", "m3u8", "now", "url", "src", "file"]
        for n in names {
            let pattern = "\\b" + NSRegularExpression.escapedPattern(for: n) + "\\s*[:=]\\s*[\"']([^\"']+)[\"']"
            guard let rx = try? NSRegularExpression(pattern: pattern) else { continue }
            let ns = unescaped as NSString
            for m in rx.matches(in: unescaped, range: NSRange(location: 0, length: ns.length)) {
                let v = ns.substring(with: m.range(at: 1))
                guard isMediaURL(v, kind: kind) else { continue }
                // 规则里的正则取「第一个」同名变量：必须与这里命中的是同一个
                if firstMatch(pattern, in: unescaped, options: []) != v { break }
                return SMMediaAnalysis(method: .jsVar, mediaURL: absolute(v, base: pageURL),
                                       rules: ["content": jsVarRule(n)], notes: notes + (drm.map { [$0] } ?? []), blocked: drm,
                                       label: "页面脚本变量 \(n)")
            }
        }

        // 4) 扩展名正则
        let alt = exts(kind).joined(separator: "|")
        if let hit = firstMatch("https?://[^\\s\"'<>?&=]+?\\.(?:\(alt))(?:\\?[^\\s\"'<>]*)?(?=[\"'\\s<>&]|$)", in: unescaped, group: 0) {
            return SMMediaAnalysis(method: .regex, mediaURL: hit, rules: ["content": regexRule(kind)],
                                   notes: notes + (drm.map { [$0] } ?? []), blocked: drm, label: "页面内的 .\(URL(string: hit)?.pathExtension ?? "媒体") 地址")
        }

        // 5) iframe
        let iframes = doc.descendants(tag: "iframe").filter { SourceMakerCore.isUsableHref($0.attr("src")) && $0.attr("src") != "about:blank" }
        if let f = iframes.first {
            let src = f.attr("src").replacingOccurrences(of: "&amp;", with: "&")
            if let comps = URLComponents(string: absolute(src, base: pageURL)) {
                var pairs: [(String, String)] = (comps.queryItems ?? []).compactMap { q in q.value.map { (q.name, $0) } }
                if let frag = comps.fragment { pairs.append(("#", frag)) }
                for (name, value) in pairs where name != "#" {
                    let v = value.removingPercentEncoding ?? value
                    if isMediaURL(v, kind: kind), v.lowercased().hasPrefix("http") || v.hasPrefix("//") {
                        return SMMediaAnalysis(method: .iframeParam, mediaURL: absolute(v, base: pageURL),
                                               rules: ["content": iframeParamRule(NSRegularExpression.escapedPattern(for: name))],
                                               notes: notes, blocked: drm, label: "解析器 iframe 的 \(name)= 参数")
                    }
                }
            }
            let sel = SourceMakerCore.docSelector(f, doc: doc)
            return SMMediaAnalysis(method: .iframe, mediaURL: nil, rules: ["content": sel + "@src", "sourceRegex": sourceRegex(kind)],
                                   iframeURL: absolute(src, base: pageURL), notes: notes, blocked: drm,
                                   label: "播放器 iframe")
        }

        // 6) 无静态地址
        if let e = encryptedPlayerHint(html) { notes.append(e) }
        if let pw = paywallHint(doc.textContent) { notes.append(pw) }
        if let drm { notes.append(drm) }
        return SMMediaAnalysis(method: .sniff, mediaURL: nil, rules: ["content": sniffRule, "sourceRegex": sourceRegex(kind)],
                               notes: notes, blocked: drm, label: "静态未找到地址")
    }

    /// 纯 Swift 版「整页找第一个媒体直链」（复核 / 播放兜底用，与 analyzeMedia 同序）
    static func firstMediaURL(in html: String, pageURL: String, kind: SMContentKind) -> String? {
        let a = analyzeMedia(html: html, pageURL: pageURL, kind: kind)
        return a.method == .iframe ? nil : a.mediaURL
    }

    // MARK: 选集

    static let episodeHead = "^\\s*(第\\s*[0-9零〇一二两三四五六七八九十百千万]+\\s*[集话話期回章节部]|(ep|e)\\s*\\.?\\s*[0-9]{1,4}|[0-9]{1,4}\\s*[集话話期]?\\s*$|[0-9]{1,4}\\s*[\\.、:：\\-_ ]|正片|全集|完整版|高清|超清|蓝光|藍光|标清|hd|bd|tc$|ts$|抢先版?|国语|粤语|中字|上集|下集|[上中下]$|预告片?|花絮|特别篇|sp\\s*[0-9]*$|ova|20[0-9]{2}-?[0-9]{2}-?[0-9]{2})"
    static let episodeTail = "第\\s*[0-9零〇一二两三四五六七八九十百千万]+\\s*[集话話期回]\\s*$"

    static func isEpisodeLike(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= 120 else { return false }
        if SourceMakerCore.matches(t, "^(更新|连载|完结|已完结|全[0-9]+|共[0-9]+)") { return false }
        return SourceMakerCore.matches(t, episodeHead) || SourceMakerCore.matches(t, episodeTail)
    }

    static let playHint = "vodplay|/play|play/|play[_-]|playurl|bofang|/video/|/v/|episode|/ep[0-9/_-]|listen|/ting|/audio/|\\.mp3|\\.m4a|\\.m3u8|\\.mp4|/sound|/track"
    static let pagerWords = "^(下一页|上一页|首页|尾页|末页|»|«|>|<|›|‹|下页|上页)$"

    struct EpisodeAnalysis {
        var toc: SMTocAnalysis
        /// 全部线路（播放列表组）集数，第一项为选中的那组
        var lineCounts: [Int]
        var lineNames: [String]
    }

    static func analyzeEpisodes(html: String, pageURL: String) -> EpisodeAnalysis? {
        let doc = SMHTML.parse(html)
        let anchors = doc.descendants(tag: "a").filter { SourceMakerCore.isUsableHref($0.attr("href")) && !$0.textContent.isEmpty }
        var groups: [ObjectIdentifier: (container: SMNode, anchors: [SMNode])] = [:]
        var orderKeys: [ObjectIdentifier] = []
        for a in anchors {
            var unit = a
            // 单元上提：父级只包这一个链接（可夹着复选框 / 图标），如资源站 <li><input …><a>第01集$…</a></li>
            while let p = unit.parent, p.tag != "#root", ["dd", "li", "span", "p", "td", "div", "b", "strong"].contains(p.tag),
                  p.elementChildren.count == 1 || (["li", "dd", "td", "p", "span"].contains(p.tag) && p.descendants(tag: "a").filter({ SourceMakerCore.isUsableHref($0.attr("href")) }).count == 1) {
                unit = p
            }
            guard let c = unit.parent else { continue }
            let key = ObjectIdentifier(c)
            if groups[key] == nil { groups[key] = (c, []); orderKeys.append(key) }
            groups[key]!.anchors.append(a)
        }
        struct Cand { var container: SMNode; var items: [SMNode]; var shape: String; var eps: Int; var play: Bool }
        var cands: [Cand] = []
        for key in orderKeys {
            let g = groups[key]!
            if g.anchors.contains(where: { SourceMakerCore.matches($0.textContent.trimmingCharacters(in: .whitespacesAndNewlines), pagerWords) }) { continue }
            let urls = g.anchors.map { SourceMakerCore.resolve($0.attr("href"), base: pageURL) }
            let shapes = Dictionary(grouping: urls.indices, by: { SourceMakerCore.shape(urls[$0]) })
            guard let main = shapes.max(by: { $0.value.count < $1.value.count }) else { continue }
            let eps = g.anchors.filter { isEpisodeLike($0.textContent) }.count
            let playCount = urls.filter { SourceMakerCore.matches($0, playHint) }.count
            let play = playCount * 2 > urls.count
            let ok = (eps >= 1 && eps * 2 >= g.anchors.count && (eps >= 2 || play)) || (main.value.count >= 5 && play)
            guard ok else { continue }
            let items = main.value.map { g.anchors[$0] }
            let extra = g.anchors.filter { a in !items.contains { $0 === a } && isEpisodeLike(a.textContent) }
            let all = g.anchors.filter { a in items.contains { $0 === a } || extra.contains { $0 === a } }
            cands.append(Cand(container: g.container, items: all, shape: main.key, eps: eps, play: play))
        }
        guard let best = cands.max(by: { (a, b) in
            (a.play ? 1 : 0, a.eps) < (b.play ? 1 : 0, b.eps)
        }) else { return nil }
        // 线路：以集名为主的各组（不同线路链接形状常不同：分享页 / m3u8 直链）
        let epFamily = cands.filter { $0.eps >= 1 && $0.eps * 2 >= $0.items.count }
        var family = epFamily.isEmpty ? cands.filter { $0.shape == best.shape } : epFamily
        // 多线路：取文档顺序第一组；但若某组链接本身就是媒体直链（资源站 m3u8 线路），优先它（无需嗅探）
        var preferDirect = false
        var pickedIndex = 0
        var names = lineNames(doc: doc, count: family.count)
        if family.count > 1, let i = family.firstIndex(where: { c in
            c.items.allSatisfy { a in
                let u = SourceMakerCore.resolve(a.attr("href"), base: pageURL)
                return isMediaURL(u, kind: .video) || isMediaURL(u, kind: .audio)
            }
        }), i > 0 {
            family.insert(family.remove(at: i), at: 0)
            if names.count == family.count { names.insert(names.remove(at: i), at: 0) }
            preferDirect = true
            pickedIndex = i
        }
        let pick = family[0]

        let rule = playlistRule(items: pick.items, container: pick.container, doc: doc)
        let replayed = SMRuleEval.elements(rule, root: doc)
        var chapters = replayed.map { SMChapter(title: $0.textContent.trimmingCharacters(in: .whitespacesAndNewlines),
                                                url: SourceMakerCore.resolve($0.attr("href"), base: pageURL)) }
        guard !chapters.isEmpty else { return nil }
        var listRuleStr = rule
        let nums: [Int] = chapters.compactMap { c in
            guard let r = c.title.range(of: "[0-9]+", options: .regularExpression) else { return nil }
            return Int(c.title[r])
        }
        if nums.count >= 5 {
            var dec = 0, inc = 0
            for i in 1..<nums.count { if nums[i] < nums[i - 1] { dec += 1 } else if nums[i] > nums[i - 1] { inc += 1 } }
            if dec > inc * 2 { listRuleStr = "-" + listRuleStr; chapters.reverse() }
        }
        let likeRatio = Double(chapters.filter { isEpisodeLike($0.title) }.count) / Double(chapters.count)
        let score = min(1, (chapters.count >= 2 ? 0.7 : 0.55) + 0.3 * likeRatio)
        var note: String?
        let counts = family.map { $0.items.count }
        if family.count > 1 {
            let others = family.dropFirst().enumerated().map { i, c in
                (names.count == family.count ? names[i + 1] : "第 \(i + 2) 组") + " \(c.items.count) 集"
            }
            note = "检测到 \(family.count) 组播放列表（线路）："
                + "已取\(names.count == family.count ? "「\(names[0])」" : "第 \(pickedIndex + 1) 组")\(preferDirect ? "（链接即直链，免嗅探）" : "")（\(chapters.count) 集）；其余：" + others.joined(separator: "、")
                + "。换线路可把 chapterList 开头定位段的序号改掉（如 .0 → .1）。"
        }
        // 集名：链接文字带地址（「第01集$https://…」）而 title 是干净集名时用 title
        let titled = replayed.allSatisfy { a in
            let t = a.attr("title").trimmingCharacters(in: .whitespacesAndNewlines)
            return !t.isEmpty && isEpisodeLike(t) && t.count < a.textContent.count
        }
        if titled {
            let titles = (listRuleStr.hasPrefix("-") ? replayed.reversed() : replayed).map { $0.attr("title").trimmingCharacters(in: .whitespacesAndNewlines) }
            for i in chapters.indices where i < titles.count { chapters[i].title = titles[i] }
        }
        var rules = ["chapterList": listRuleStr, "chapterName": titled ? "title" : "text", "chapterUrl": "href"]
        // 有声书目录常分页（每页 30 / 50 集）
        if let next = SourceMakerCore.nextPageRule(doc: doc, pageURL: pageURL, exclude: Set(chapters.map { $0.url })) {
            rules["nextTocUrl"] = next
        }
        let toc = SMTocAnalysis(rules: rules, chapters: chapters, score: score, note: note)
        return EpisodeAnalysis(toc: toc, lineCounts: counts, lineNames: names)
    }

    /// 选中那组播放列表的规则：容器唯一 → 直接用；同 class 多组 → class.X.N；否则整页位置
    static func playlistRule(items: [SMNode], container: SMNode, doc: SMNode) -> String {
        var tails = [SourceMakerCore.indexed(tag: "a", items: items, scope: container)]
        // 每集一个单元（li / dd …）且集链接是单元里第一个 <a>（后面跟着「报错」之类的链接）→ tag.li@tag.a.0
        let units: [SMNode] = items.compactMap { a in
            var u: SMNode? = a
            while let x = u, let p = x.parent, p !== container { u = p }
            return u === a ? nil : u
        }
        if units.count == items.count, let t = units.first?.tag, units.allSatisfy({ $0.tag == t }),
           zip(units, items).allSatisfy({ u, a in u.descendants(tag: "a").first === a }) {
            tails.append(SourceMakerCore.indexed(tag: t, items: units, scope: container) + "@tag.a.0")
        }
        var bases: [String] = []
        if let s = SourceMakerCore.uniqueSelector(container, doc: doc) { bases.append(s) }
        for c in container.classes {
            let all = doc.descendants(class: c)
            if let i = all.firstIndex(where: { $0 === container }) { bases.append("class.\(c).\(i)") }
        }
        if !container.id.isEmpty { bases.append("id.\(container.id)") }
        bases.append(SourceMakerCore.docSelector(container, doc: doc))
        for tail in tails {
            for b in bases {
                let rule = b + "@" + tail
                let got = SMRuleEval.elements(rule, root: doc)
                if got.count == items.count, zip(got, items).allSatisfy({ $0 === $1 }) { return rule }
            }
        }
        return bases.last! + "@" + tails[0]
    }

    /// 线路名（tab 文字）：短文字，含「线路 / 播放源 / 资源 / 备用 / 云播 / 极速 …」
    static func lineNames(doc: SMNode, count: Int) -> [String] {
        guard count > 1 else { return [] }
        var out: [String] = []
        for e in doc.descendants() where ["a", "li", "span", "h3", "h4", "h5", "button", "div", "strong", "b"].contains(e.tag) {
            let t = e.textContent.trimmingCharacters(in: .whitespacesAndNewlines)
            guard t.count >= 2, t.count <= 14, e.elementChildren.count <= 1,
                  SourceMakerCore.matches(t, "线路|播放源|资源[0-9一二三四五]|备用|云播|极速|^(?i)[a-z]{0,8}(m3u8|yun|zy|ck)$") else { continue }
            if !out.contains(t) { out.append(t) }
        }
        return out.count >= count ? Array(out.prefix(count)) : []
    }
}
