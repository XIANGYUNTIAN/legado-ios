import Foundation

// 有声书地址解析 / 进度逻辑测试（AudioUrlResolver）。
// 运行：bash tools/audio_resolver_harness/run.sh（macOS / Linux，需 swiftc；CI 在构建前执行）

var failures = 0
var passed = 0
func check(_ cond: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
    if cond { passed += 1 } else { failures += 1; print("FAIL: \(name) \(detail())") }
}
func eq<T: Equatable>(_ a: T, _ b: T, _ name: String) { check(a == b, name, "got \(a), want \(b)") }

typealias R = AudioUrlResolver

// 1. legado 地址选项
let opt = R.parseURLOption("https://a.example/ep/1##$##,{\"webView\":true}")
eq(opt.url, "https://a.example/ep/1", "parseURLOption url")
eq(opt.webView, true, "parseURLOption webView")
let plain = R.parseURLOption("https://a.example/ep/1")
eq(plain.url, "https://a.example/ep/1", "parseURLOption plain")
eq(plain.webView, false, "parseURLOption plain webView")

// 2. 直链判定
check(R.isAudioURL("https://cdn.example/a.mp3"), "isAudioURL mp3")
check(R.isAudioURL("https://cdn.example/a.m4a?token=1"), "isAudioURL m4a query")
check(R.isAudioURL("https://cdn.example/live/index.m3u8"), "isAudioURL m3u8")
check(R.isAudioURL("https://cdn.example/a.flac"), "isAudioURL flac")
check(!R.isAudioURL("https://cdn.example/page.html"), "isAudioURL html")
check(!R.isAudioURL(""), "isAudioURL empty")

// 3. 绝对化
let base = URL(string: "https://site.example/book/1")!
eq(R.absolutize("/media/a.mp3", base: base)?.absoluteString, "https://site.example/media/a.mp3", "absolutize root")
eq(R.absolutize("a.mp3", base: base)?.absoluteString, "https://site.example/book/a.mp3", "absolutize relative")
eq(R.absolutize("//cdn.example/a.mp3", base: base)?.absoluteString, "https://cdn.example/a.mp3", "absolutize scheme-relative")
check(R.absolutize("javascript:void(0)", base: base) == nil, "absolutize rejects js")

// 4. 从 HTML / 规则结果中找地址
eq(R.firstAudioURL(in: "https://cdn.example/x.mp3", base: base), "https://cdn.example/x.mp3", "first bare url")
eq(R.firstAudioURL(in: #"<audio id="p" src="/audio/1.mp3" preload="none"></audio>"#, base: base),
   "https://site.example/audio/1.mp3", "first audio tag")
eq(R.firstAudioURL(in: #"<source src="https://cdn.example/2.m4a" type="audio/mp4">"#, base: base),
   "https://cdn.example/2.m4a", "first source tag")
eq(R.firstAudioURL(in: #"var playUrl = "https:\/\/cdn.example\/3.m3u8";"#, base: base),
   "https://cdn.example/3.m3u8", "first js var escaped")
eq(R.firstAudioURL(in: #"<div>暂无</div>"#, base: base), nil, "first none")
// 正文规则返回「地址 + 选项」
let ruleRaw = "https://cdn.example/4.mp3##$##,{\"webView\":false}"
let (ruleURL, _) = R.parseURLOption(ruleRaw)
eq(R.firstAudioURL(in: ruleURL, base: base), "https://cdn.example/4.mp3", "first from rule raw")

// 5. 进度
eq(R.resumePosition(saved: 100, duration: 200), 100, "resume mid")
eq(R.resumePosition(saved: 198, duration: 200), 0, "resume near end restarts")
eq(R.resumePosition(saved: 0, duration: 200), 0, "resume zero")
eq(R.resumePosition(saved: 30, duration: 0), 30, "resume unknown duration")
check(R.isFinished(position: 199, duration: 200), "isFinished near end")
check(!R.isFinished(position: 100, duration: 200), "isFinished mid")
check(!R.isFinished(position: 10, duration: 0), "isFinished unknown duration")

// 6. 时间文本
eq(R.timeText(0), "00:00", "time 0")
eq(R.timeText(65), "01:05", "time 65")
eq(R.timeText(3725), "1:02:05", "time hour")
eq(R.rateLabel(1.0), "1×", "rate 1")
eq(R.rateLabel(1.25), "1.25×", "rate 1.25")

print("audio_resolver_harness: \(passed) passed, \(failures) failed")
if failures > 0 { exit(1) }
