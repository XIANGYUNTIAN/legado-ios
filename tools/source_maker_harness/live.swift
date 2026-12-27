import Foundation

// 本地真站抽查（不进 CI）：curl 抓取 + iconv 解 GBK，跑完整管线并打印生成结果。
// usage: swiftc SMHTML.swift SourceMakerCore.swift SourceMakerMedia.swift live.swift -o live && ./live https://site/ [书名] [text|audio|video]

func sh(_ args: [String], stdin: Data? = nil) -> Data {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = args
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    if let stdin {
        let inp = Pipe()
        p.standardInput = inp
        try? p.run()
        inp.fileHandleForWriting.write(stdin)
        try? inp.fileHandleForWriting.close()
    } else {
        try? p.run()
    }
    let d = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return d
}

func pct(_ s: String, gbk: Bool) -> String {
    let bytes = gbk ? sh(["iconv", "-f", "utf-8", "-t", "gb18030"], stdin: s.data(using: .utf8)) : Data(s.utf8)
    return bytes.map { b -> String in
        let c = Character(UnicodeScalar(b))
        if (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || "-_.~".contains(c) { return String(c) }
        return String(format: "%%%02X", b)
    }.joined()
}

struct CurlFetcher: SMFetcher {
    func fetch(_ r: SMPageRequest) async -> SMPage {
        var rule = r.rule
        var opts: [String: Any] = [:]
        if let i = rule.range(of: ",{") {
            let js = String(rule[rule.index(after: i.lowerBound)...])
            opts = (try? JSONSerialization.jsonObject(with: Data(js.utf8))) as? [String: Any] ?? [:]
            rule = String(rule[..<i.lowerBound])
        }
        let gbk = (opts["charset"] as? String)?.lowercased().contains("gb") == true
        let key = pct(r.key ?? "", gbk: gbk)
        rule = rule.replacingOccurrences(of: "{{key}}", with: key)
        let url = SourceMakerCore.resolve(rule, base: r.baseUrl)
        var args = ["curl", "-s", "-L", "-m", "15", "-A", "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148 Safari/604.1",
                    "-w", "\n__URL__%{url_effective} %{http_code}"]
        if (opts["method"] as? String)?.uppercased() == "POST" {
            let body = ((opts["body"] as? String) ?? "").replacingOccurrences(of: "{{key}}", with: key)
            args += ["-X", "POST", "--data", body]
        }
        args.append(url)
        if r.forceWebView { return SMPage(url: url, error: "no webview in live harness") }
        let d = sh(args)
        guard let tail = d.lastRange(of: Data("\n__URL__".utf8)) else { return SMPage(url: url, error: "curl failed") }
        let meta = String(decoding: d[tail.upperBound...], as: UTF8.self).split(separator: " ")
        var body = Data(d[..<tail.lowerBound])
        let code = meta.count > 1 ? String(meta[1]) : "0"
        var html = String(decoding: body, as: UTF8.self)
        if let cs = SMHTML.metaCharset(html), cs.contains("gb") {
            body = sh(["iconv", "-f", "gb18030", "-t", "utf-8", "-c"], stdin: body)
            html = String(decoding: body, as: UTF8.self)
        }
        print("    fetch \(code) \(meta.first ?? "") (\(html.count) chars)")
        if code.hasPrefix("4") || code.hasPrefix("5") || code == "000" { return SMPage(html: html, url: String(meta.first ?? ""), error: "HTTP \(code)") }
        return SMPage(html: html, url: String(meta.first ?? Substring(url)))
    }
}

let site = CommandLine.arguments[1]
let kind = CommandLine.arguments.count > 3 ? (SMContentKind(rawValue: CommandLine.arguments[3]) ?? .text) : .text
let kw = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : kind.defaultSampleName
var p = SourceMakerPipeline(fetcher: CurlFetcher(), progress: { print("  … \($0)") })
p.kind = kind
let g = await p.run(siteURL: site, keyword: kw)
print("[\(site)] \(kind.title) \(g.siteName) 置信度 \(String(format: "%.2f", g.confidence))")
print("  searchUrl: \(g.searchUrl)")
for (k, v) in [("ruleSearch", g.ruleSearch), ("ruleBookInfo", g.ruleBookInfo), ("ruleToc", g.ruleToc), ("ruleContent", g.ruleContent)] {
    print("  \(k): " + v.keys.sorted().map { "\($0)=\(v[$0]!)" }.joined(separator: " | "))
}
for s in g.stages { print("  [\(s.ok ? "OK" : "FAIL")] \(s.kind.title(for: kind)) \(String(format: "%.2f", s.score)) \(s.message) :: \(s.samples.prefix(3).joined(separator: " / ").prefix(160))") }
for n in g.notes { print("  note: \(n)") }
