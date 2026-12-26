import Foundation
import UIKit
import WebKit

/// 视频书源嗅探器（对应 legado 的 sourceRegex / webJs 嗅探链路）。
///
/// iOS 没有 Android WebView 的 shouldInterceptRequest 透明拦截能力，这里多路并举收集媒体直链：
/// 1. 注入 JS（主文档 + 所有 iframe）hook fetch / XHR / video.src / play()，MutationObserver 扫新插入的 video；
/// 2. 每秒扫一遍 `performance.getEntriesByType('resource')`——hls.js / DPlayer / ArtPlayer 拉 m3u8
///    用的 XHR、video 标签直拉的 mp4 都会留下资源计时记录，能兜住 hook 不到的请求；
/// 3. 读 MacCMS `player_aaaa`（国内影视站最常见模板）的 url / encrypt；
/// 4. WKNavigationDelegate：iframe / 主框架导航到媒体地址、响应 MIME 是 video/* 或 mpegurl 时直接截获；
///    解析器 iframe 形如 `jx.xxx.com/?url=https://….m3u8` 时取出内嵌直链。
///
/// 页面先下发 JS 验证 / 「请刷新查看内容」占位时：等验证脚本跑完，仍是占位或迟迟没有候选就自动刷新一次
///（等价于 legado 里用户点「刷新」），整体最长等待 `timeout`（默认 20s）。
/// WebView 与 App 共享 Cookie（加载前推入、结束后回写），挂在窗口外避免被系统节流。
///
/// webJs 仅在它是「纯 JS、返回 URL 或 URL 数组」时执行并优先采用。
final class WebViewSniffer: NSObject, WKNavigationDelegate, WKScriptMessageHandler {

    private var webView: WKWebView?
    private var completion: (([URL]) -> Void)?
    private var candidates: [URL] = []
    private var seen = Set<String>()
    private var timer: Timer?
    private var graceTimer: Timer?
    private var reloadTimer: Timer?
    private var sourceRegex: NSRegularExpression?
    private var webJs: String?
    private var pageURL: URL?
    private var reloaded = false
    private var startedAt = Date()

    /// 是否把音频（mp3 / m4a / aac / ogg / flac / wav / opus）也算作媒体候选。
    /// 视频播放器保持 false（否则 mp3 可能抢在 m3u8 前面被当成视频源）；
    /// 有声书播放器传 true。
    private var includeAudio = false

    private static func sniffScript(includeAudio: Bool) -> String {
    let audioExt = includeAudio ? "|mp3|m4a|aac|ogg|flac|wav|opus" : ""
    let audioHint = includeAudio ? "|audio|music|sound" : ""
    return """
    (function(){
      if (window.__lgSniffer) return; window.__lgSniffer = true;
      function send(u){ try { window.webkit.messageHandlers.sniffer.postMessage(String(u)); } catch(e){} }
      function abs(u){ try { return new URL(String(u), location.href).href; } catch(e){ return String(u); } }
      function mediaExt(u){
        var l = String(u).toLowerCase();
        return /\\.(m3u8|mp4|mpd|flv|mkv|webm|mov|m4v\(audioExt))(\\?|#|$)/.test(l)
            || /(m3u8|\\.mpd|\\.flv|\\/play|media|video|stream|vod\(audioHint))/.test(l);
      }
      function post(u){
        if(!u) return;
        u = abs(u);
        if(u.indexOf('http') !== 0) return;
        if(!mediaExt(u)) return;
        send(u);
      }
      function scanEls(root){
        try {
          var els = (root || document).querySelectorAll('video,audio,source,embed,object');
          for(var i=0;i<els.length;i++){
            var el = els[i];
            post(el.currentSrc); post(el.src); post(el.getAttribute('src')); post(el.getAttribute('data-src'));
            post(el.getAttribute('data-url')); post(el.getAttribute('data'));
          }
          var ifs = (root || document).querySelectorAll('iframe');
          for(var j=0;j<ifs.length;j++){ var s = ifs[j].getAttribute('src') || ifs[j].src; if(s) send('lgframe:' + abs(s)); }
        } catch(e){}
      }
      function scanResources(){
        try {
          var es = performance.getEntriesByType('resource');
          for(var i=0;i<es.length;i++){ post(es[i].name); }
        } catch(e){}
      }
      function scanMacCMS(){
        try {
          var p = window.player_aaaa || window.player_data || window.MacPlayer && window.MacPlayer.PlayUrl && {url: window.MacPlayer.PlayUrl};
          if(!p || !p.url) return;
          var u = String(p.url);
          if(String(p.encrypt) === '1') u = unescape(u);
          else if(String(p.encrypt) === '2') u = unescape(atob(u));
          send('lgmaccms:' + u);
        } catch(e){}
      }
      new MutationObserver(function(muts){
        for(var m=0;m<muts.length;m++){
          var nodes = muts[m].addedNodes || [];
          for(var n=0;n<nodes.length;n++){
            var node = nodes[n];
            if(node.nodeType !== 1) continue;
            var t = node.tagName;
            if(t === 'VIDEO' || t === 'SOURCE' || t === 'AUDIO'){ post(node.src || node.currentSrc || node.getAttribute('src')); }
            if(t === 'IFRAME'){ var s = node.getAttribute('src') || node.src; if(s) send('lgframe:' + abs(s)); }
            if(node.querySelectorAll) scanEls(node);
          }
          if(muts[m].type === 'attributes' && muts[m].target){
            var tg = muts[m].target; post(tg.src || tg.getAttribute && tg.getAttribute('src'));
          }
        }
      }).observe(document.documentElement || document, {childList:true, subtree:true, attributes:true, attributeFilter:['src']});
      var _fetch = window.fetch;
      if (_fetch) window.fetch = function(input, init){
        try { post((typeof input === 'string') ? input : (input && input.url)); } catch(e){}
        return _fetch.apply(this, arguments);
      };
      var _open = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function(m, u){ try { post(u); } catch(e){} return _open.apply(this, arguments); };
      try {
        var d = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
        if (d && d.set) Object.defineProperty(HTMLMediaElement.prototype, 'src', {
          configurable: true, enumerable: d.enumerable,
          get: function(){ return d.get.call(this); },
          set: function(v){ try { post(v); } catch(e){} return d.set.call(this, v); }
        });
      } catch(e){}
      var _play = HTMLMediaElement.prototype.play;
      HTMLMediaElement.prototype.play = function(){
        try { post(this.currentSrc || this.src || this.getAttribute('src')); } catch(e){}
        try { return _play.apply(this, arguments); } catch(e){ return Promise.resolve(); }
      };
      // 大量站点的媒体请求只在 play() 真正触发后才发出：静音后主动播放
      function forcePlay(){
        var vs = document.querySelectorAll('video');
        for(var i=0;i<vs.length;i++){
          var v = vs[i];
          try { v.muted = true; var p = v.play(); if(p && p.catch) p.catch(function(){}); } catch(e){}
          post(v.currentSrc || v.src || v.getAttribute('src'));
        }
        // 常见「点击播放」遮罩
        try {
          var btn = document.querySelector('.dplayer-mobile-play, .art-control-play, .vjs-big-play-button, .prism-big-play-btn, .xgplayer-start, .play-btn, #start, .start-button');
          if (btn && !btn.__lgClicked) { btn.__lgClicked = true; btn.click(); }
        } catch(e){}
      }
      function tick(){ scanEls(); scanResources(); scanMacCMS(); }
      tick();
      document.addEventListener('DOMContentLoaded', function(){ tick(); setTimeout(forcePlay, 500); });
      window.addEventListener('load', function(){ tick(); setTimeout(forcePlay, 800); setTimeout(forcePlay, 2500); });
      setInterval(tick, 1000);
      setTimeout(forcePlay, 3000); setTimeout(forcePlay, 6000);
    })();
    """
    }

    func sniff(pageURL: URL,
               headers: [String: String]?,
               sourceRegexPattern: String?,
               webJs: String?,
               includeAudio: Bool = false,
               timeout: TimeInterval = 20,
               completion: @escaping ([URL]) -> Void) {
        // 复用同一实例切集时，先收掉上一轮
        if self.completion != nil { finish() }
        self.completion = completion
        self.candidates = []
        self.seen.removeAll()
        self.webJs = webJs
        self.includeAudio = includeAudio
        self.pageURL = pageURL
        self.reloaded = false
        self.startedAt = Date()
        self.sourceRegex = nil
        if let p = sourceRegexPattern, !p.isEmpty {
            self.sourceRegex = try? NSRegularExpression(pattern: p)
        }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let uc = WKUserContentController()
        uc.add(self, name: "sniffer")
        let script = WKUserScript(source: WebViewSniffer.sniffScript(includeAudio: includeAudio),
                                  injectionTime: .atDocumentStart,
                                  forMainFrameOnly: false)
        uc.addUserScript(script)
        config.userContentController = uc
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []

        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 360, height: 640), configuration: config)
        wv.navigationDelegate = self
        let ua = headers?.first(where: { $0.key.caseInsensitiveCompare("User-Agent") == .orderedSame })?.value
            ?? NetworkService.iPhoneUA
        wv.customUserAgent = ua
        self.webView = wv
        WebCookieBridge.attachOffscreen(wv)

        var req = URLRequest(url: pageURL)
        headers?.forEach { k, v in
            let lower = k.lowercased()
            if lower != "user-agent" && lower != CookieStore.jarOffHeader.lowercased() {
                req.setValue(v, forHTTPHeaderField: k)
            }
        }
        let loadRequest = req
        Task { @MainActor in
            await WebCookieBridge.pushAppCookies(for: pageURL)
            guard self.webView === wv else { return }
            wv.load(loadRequest)
        }

        timer = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
            self?.finish()
        }
        // 自动刷新一次：约 40% 超时仍零候选（页面多半先下发了 JS 验证 / 「请刷新」占位）
        reloadTimer = Timer.scheduledTimer(withTimeInterval: max(6, timeout * 0.4), repeats: false) { [weak self] _ in
            guard let self, self.candidates.isEmpty, !self.reloaded, let wv = self.webView else { return }
            self.reloaded = true
            print("[sniffer] 无候选，自动刷新一次")
            wv.reload()
        }
    }

    // MARK: - 候选

    /// 强候选：明确的媒体清单 / 文件（出现即可提前收尾）
    private func isStrong(_ url: URL) -> Bool {
        let path = url.path.lowercased()
        if path.hasSuffix(".m3u8") || path.hasSuffix(".mp4") || path.hasSuffix(".flv")
            || path.hasSuffix(".mpd") || path.hasSuffix(".m4v") || path.hasSuffix(".webm") || path.hasSuffix(".mov") {
            return true
        }
        if includeAudio, AudioUrlResolver.audioExtensions.contains(where: { path.hasSuffix($0) }) {
            return true
        }
        return path.contains(".m3u8")
    }

    /// 解析器 iframe / 跳转地址里内嵌的直链：`?url=https://….m3u8`、`#https://….mp4`
    private func embeddedMedia(in url: URL) -> URL? {
        var values: [String] = []
        if let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
            values += items.compactMap { $0.value }
        }
        if let frag = url.fragment { values.append(frag) }
        for raw in values {
            let v = raw.removingPercentEncoding ?? raw
            guard v.lowercased().hasPrefix("http"), let inner = URLSanitizer.sanitize(v), isStrong(inner) else { continue }
            return inner
        }
        return nil
    }

    private func consider(_ raw: String) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        // MacCMS player_aaaa.url：可能是直链，也可能是需要解析器的分享 ID
        if text.hasPrefix("lgmaccms:") {
            text = String(text.dropFirst("lgmaccms:".count)).replacingOccurrences(of: "\\/", with: "/")
            if text.hasPrefix("//") { text = "https:" + text }
            guard let u = URLSanitizer.sanitize(text), isStrong(u) else { return }
            addCandidate(u)
            return
        }
        // iframe 地址本身是网页（解析器 / 播放器页），只取其中内嵌的直链
        if text.hasPrefix("lgframe:") {
            let frame = String(text.dropFirst("lgframe:".count))
            if let u = URLSanitizer.sanitize(frame), let inner = embeddedMedia(in: u) { addCandidate(inner) }
            return
        }
        guard let u = URLSanitizer.sanitize(text), u.scheme == "http" || u.scheme == "https" else { return }
        if let inner = embeddedMedia(in: u) { addCandidate(inner) }
        addCandidate(u)
    }

    private func addCandidate(_ url: URL) {
        let key = url.absoluteString
        guard !seen.contains(key) else { return }
        if let page = pageURL, key == page.absoluteString { return }
        if let rx = sourceRegex {
            let range = NSRange(key.startIndex..., in: key)
            if rx.firstMatch(in: key, range: range) == nil { return }
        } else {
            // 只排除静态资源 / 网页 / 单个分片：/api/play?token=… 这类无扩展名直链要保留
            let path = url.path.lowercased()
            let blocked = [".css", ".js", ".png", ".jpg", ".jpeg", ".gif", ".webp", ".svg",
                           ".woff", ".woff2", ".ttf", ".ico", ".html", ".htm", ".shtml",
                           ".ts", ".key", ".json", ".txt", ".xml", ".vtt", ".srt", ".m4s"]
            if blocked.contains(where: { path.hasSuffix($0) }) { return }
            // 统计 / 广告 / 日志请求里常带 video、play 字样
            let host = url.host?.lowercased() ?? ""
            let noise = ["google", "baidu.com", "cnzz", "umeng", "51.la", "doubleclick", "hm.baidu", "analytics", "beacon"]
            if noise.contains(where: { host.contains($0) }) && !isStrong(url) { return }
        }
        seen.insert(key)
        if isStrong(url) {
            // 强候选排到弱候选前面；短暂宽限后收尾（同一页面常先后报出 master / variant）
            let firstWeak = candidates.firstIndex { !isStrong($0) } ?? candidates.endIndex
            candidates.insert(url, at: firstWeak)
            scheduleGraceFinish()
        } else {
            candidates.append(url)
        }
    }

    private func scheduleGraceFinish() {
        guard graceTimer == nil else { return }
        graceTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: false) { [weak self] _ in
            self?.finish()
        }
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard let s = message.body as? String else { return }
        consider(s)
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let url = navigationAction.request.url {
            if let inner = embeddedMedia(in: url) { addCandidate(inner) }
            if isStrong(url) {
                // iframe / 跳转直接指向媒体文件：截获即可，不让 WebView 自己去播
                addCandidate(url)
                decisionHandler(.cancel)
                return
            }
            // 非 http(s)（如 intent://、自定义 App scheme）一律不跳
            if let scheme = url.scheme?.lowercased(), !["http", "https", "about", "data", "blob"].contains(scheme) {
                decisionHandler(.cancel)
                return
            }
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let mime = navigationResponse.response.mimeType?.lowercased() ?? ""
        if let url = navigationResponse.response.url,
           mime.hasPrefix("video/") || mime.contains("mpegurl") || mime == "application/dash+xml"
            || (includeAudio && mime.hasPrefix("audio/")) {
            addCandidate(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let js = webJs, !js.isEmpty {
            webView.evaluateJavaScript(js) { [weak self] result, _ in
                self?.collectWebJsResult(result)
            }
        }
        // 验证页 / 「请刷新」占位：等验证脚本跑 2.5s，仍是占位就主动刷新一次
        guard !reloaded else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self, weak webView] in
            guard let self, let webView, self.webView === webView, !self.reloaded, self.candidates.isEmpty else { return }
            webView.evaluateJavaScript("document.documentElement ? document.documentElement.outerHTML : ''") { [weak self] result, _ in
                guard let self, !self.reloaded, self.candidates.isEmpty,
                      ChallengeDetector.looksLikeChallenge((result as? String) ?? "") else { return }
                self.reloaded = true
                print("[sniffer] 页面像验证 / 占位页，刷新一次")
                webView.reload()
            }
        }
    }

    private func collectWebJsResult(_ result: Any?) {
        guard let result else { return }
        let urls: [String]
        if let s = result as? String { urls = [s] }
        else if let arr = result as? [String] { urls = arr }
        else if let dict = result as? [String: Any], let s = dict["url"] as? String { urls = [s] }
        else { return }
        for s in urls {
            if let u = URLSanitizer.sanitize(s), u.scheme == "http" || u.scheme == "https" {
                // webJs 明确给出的地址视为强候选
                if !seen.contains(u.absoluteString) {
                    seen.insert(u.absoluteString)
                    candidates.insert(u, at: 0)
                    scheduleGraceFinish()
                }
            }
        }
    }

    private func finish() {
        timer?.invalidate(); timer = nil
        graceTimer?.invalidate(); graceTimer = nil
        reloadTimer?.invalidate(); reloadTimer = nil
        let result = candidates
        let callback = completion
        completion = nil
        if let pageURL { WebCookieBridge.adoptWebCookies(for: pageURL) }
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "sniffer")
        webView?.removeFromSuperview()
        webView = nil
        print("[sniffer] 结束：\(result.count) 个候选，用时 \(String(format: "%.1f", Date().timeIntervalSince(startedAt)))s")
        callback?(result)
    }
}
