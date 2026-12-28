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
/// 5. Content-Type 识别（`detectByContentType`，默认开）：hook fetch / XHR 读响应头，HLS / DASH 清单、
///    整段音视频即使地址没有扩展名（`/hls/abc`、`/api/stream?id=`、伪装成 .txt 的 m3u8）也能认出；
///    收尾时若只有弱候选，再对前几个发 HEAD / Range GET 看 Content-Type 或 `#EXTM3U` 提升；
/// 6. 点击才播放：每个 frame 页面加载后分几次自动点常见播放器的大播放按钮（SMMedia.autoPlayCoreJS），
///    再静音 video.play()，然后继续嗅探；`didNeedAutoPlay` 记录首个强候选是否出现在点击之后
///   （制作书源据此给生成的书源写 webJs）。
///
/// webJs 在页面加载完成后执行：返回 URL 或 URL 数组时优先采用；返回空（如自动点播放脚本）则继续嗅探。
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
    /// 是否按响应 Content-Type 识别媒体（无扩展名 HLS 等）
    private var detectByContentType = true
    /// 经 Content-Type 确认的媒体地址
    private var mimeConfirmed = Set<String>()
    /// 首次自动点击播放的时间
    private var firstAutoClickAt: Date?
    private var firstStrongAt: Date?
    /// 首个强候选出现在自动点击播放之后（制作书源据此写 webJs）。在 completion 回调前设置好。
    private(set) var didNeedAutoPlay = false
    /// 收尾前正在对弱候选做 Content-Type 探测
    private var probing = false

    private static func sniffScript(includeAudio: Bool, detectContentType: Bool) -> String {
    let audioExt = includeAudio ? "|mp3|m4a|aac|ogg|flac|wav|opus" : ""
    let audioHint = includeAudio ? "|audio|music|sound" : ""
    let audioType = includeAudio ? "true" : "false"
    let detectCT = detectContentType ? "true" : "false"
    return SMMedia.autoPlayCoreJS + """
    (function(){
      if (window.__lgSniffer) return; window.__lgSniffer = true;
      var AUDIO = \(audioType), DETECT_CT = \(detectCT);
      function send(u){ try { window.webkit.messageHandlers.sniffer.postMessage(String(u)); } catch(e){} }
      function abs(u){ try { return new URL(String(u), location.href).href; } catch(e){ return String(u); } }
      function mediaExt(u){
        var l = String(u).toLowerCase();
        return /\\.(m3u8|mp4|mpd|flv|mkv|webm|mov|m4v\(audioExt))(\\?|#|$)/.test(l)
            || /(m3u8|\\.mpd|\\.flv|\\/hls\\/|playlist|master|chunklist|\\/play|media|video|stream|vod\(audioHint))/.test(l);
      }
      function post(u){
        if(!u) return;
        u = abs(u);
        if(u.indexOf('http') !== 0) return;
        if(!mediaExt(u)) return;
        send(u);
      }
      // 响应头 Content-Type：HLS / DASH 清单、整段音视频（TS 分片除外）
      function mediaType(ct){
        var t = String(ct || '').toLowerCase().split(';')[0].trim();
        if (!t) return false;
        if (t.indexOf('mpegurl') >= 0 || t === 'application/dash+xml') return true;
        if (t === 'video/mp2t' || t === 'video/iso.segment' || t === 'audio/mp2t') return false;
        if (t.indexOf('video/') === 0) return true;
        return AUDIO && t.indexOf('audio/') === 0;
      }
      function postMime(ct, u){
        if (!DETECT_CT || !u || !mediaType(ct)) return;
        u = abs(u); if (u.indexOf('http') !== 0) return;
        send('lgmime:' + String(ct).split(';')[0].trim() + '\\n' + u);
      }
      function scanEls(root){
        try {
          var els = (root || document).querySelectorAll('video,audio,source,embed,object');
          for(var i=0;i<els.length;i++){
            var el = els[i];
            post(el.currentSrc); post(el.src); post(el.getAttribute('src')); post(el.getAttribute('data-src'));
            post(el.getAttribute('data-url')); post(el.getAttribute('data'));
            // <source type="application/x-mpegURL" src="/hls/abc">：声明的类型即佐证
            var ty = el.getAttribute('type'); var s0 = el.getAttribute('src') || el.src;
            if (ty && s0) postMime(ty, s0);
          }
          var ifs = (root || document).querySelectorAll('iframe');
          for(var j=0;j<ifs.length;j++){ var s = ifs[j].getAttribute('src') || ifs[j].src; if(s) send('lgframe:' + abs(s)); }
        } catch(e){}
      }
      function scanResources(){
        try {
          var es = performance.getEntriesByType('resource');
          for(var i=0;i<es.length;i++){
            post(es[i].name);
            // 部分内核的 PerformanceResourceTiming 带 contentType
            if (es[i].contentType) postMime(es[i].contentType, es[i].name);
          }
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
        var fu = '';
        try { fu = (typeof input === 'string') ? input : (input && input.url); post(fu); } catch(e){}
        var pr = _fetch.apply(this, arguments);
        if (DETECT_CT) {
          try {
            pr.then(function(r){ try { postMime(r.headers.get('content-type'), r.url || fu); } catch(e){} }, function(){});
          } catch(e){}
        }
        return pr;
      };
      var _open = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function(m, u){
        try { post(u); this.__lgUrl = u; } catch(e){}
        if (DETECT_CT && !this.__lgHooked) {
          this.__lgHooked = true;
          try {
            this.addEventListener('readystatechange', function(){
              if (this.readyState !== 2) return;
              try { postMime(this.getResponseHeader('content-type'), this.responseURL || this.__lgUrl); } catch(e){}
            });
          } catch(e){}
        }
        return _open.apply(this, arguments);
      };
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
      // 大量站点的媒体请求只在点了播放 / play() 真正触发后才发出：自动点播放按钮 + 静音 play()
      function forcePlay(){
        try { window.__lgAutoPlay(function(sel){ send('lgclick:' + sel); }); } catch(e){}
        var vs = document.querySelectorAll('video,audio');
        for(var i=0;i<vs.length;i++){ var v = vs[i]; post(v.currentSrc || v.src || v.getAttribute('src')); }
      }
      function tick(){ scanEls(); scanResources(); scanMacCMS(); }
      tick();
      document.addEventListener('DOMContentLoaded', function(){ tick(); setTimeout(forcePlay, 500); });
      window.addEventListener('load', function(){ tick(); setTimeout(forcePlay, 800); setTimeout(forcePlay, 2500); setTimeout(forcePlay, 5000); });
      setInterval(tick, 1000);
      setTimeout(forcePlay, 3000); setTimeout(forcePlay, 6000); setTimeout(forcePlay, 9000);
    })();
    """
    }

    func sniff(pageURL: URL,
               headers: [String: String]?,
               sourceRegexPattern: String?,
               webJs: String?,
               includeAudio: Bool = false,
               detectByContentType: Bool = true,
               timeout: TimeInterval = 20,
               completion: @escaping ([URL]) -> Void) {
        // 复用同一实例切集时，先收掉上一轮
        if self.completion != nil { deliver() }
        self.completion = completion
        self.candidates = []
        self.seen.removeAll()
        self.webJs = webJs
        self.includeAudio = includeAudio
        self.detectByContentType = detectByContentType
        self.mimeConfirmed.removeAll()
        self.firstAutoClickAt = nil
        self.firstStrongAt = nil
        self.didNeedAutoPlay = false
        self.probing = false
        self.pageURL = pageURL
        self.reloaded = false
        self.startedAt = Date()
        self.sourceRegex = nil
        if let p = sourceRegexPattern, !p.isEmpty {
            self.sourceRegex = RegexCache.shared.regex(p)
        }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let uc = WKUserContentController()
        uc.add(self, name: "sniffer")
        let script = WKUserScript(source: WebViewSniffer.sniffScript(includeAudio: includeAudio,
                                                                          detectContentType: detectByContentType),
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

    /// 强候选：明确的媒体清单 / 文件（出现即可提前收尾）。
    /// 扩展名、无扩展名 HLS（/hls/abc、index?type=m3u8、playlist）走 SMMedia 统一判定；Content-Type 确认过的也算。
    private func isStrong(_ url: URL) -> Bool {
        if mimeConfirmed.contains(url.absoluteString) { return true }
        return SMMedia.classifySniffURL(url.absoluteString, includeAudio: includeAudio) == .strong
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
        // 自动点击播放的回报：记下首次点击时间
        if text.hasPrefix("lgclick:") {
            if firstAutoClickAt == nil {
                firstAutoClickAt = Date()
                print("[sniffer] 自动点击播放：\(text.dropFirst("lgclick:".count))")
            }
            return
        }
        // 响应头确认的媒体：lgmime:<content-type>\n<url>
        if text.hasPrefix("lgmime:") {
            let body = String(text.dropFirst("lgmime:".count))
            let parts = body.split(separator: "\n", maxSplits: 1).map(String.init)
            guard parts.count == 2, SMMedia.isMediaContentType(parts[0], includeAudio: includeAudio),
                  let u = URLSanitizer.sanitize(parts[1]), u.scheme == "http" || u.scheme == "https" else { return }
            addCandidate(u, mime: true)
            return
        }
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

    /// - Parameter mime: 已由响应 Content-Type 确认是媒体（无视扩展名黑名单；sourceRegex 不匹配时作兜底候选）
    private func addCandidate(_ url: URL, mime: Bool = false) {
        let key = url.absoluteString
        if let page = pageURL, key == page.absoluteString, !mime { return }
        if mime {
            let wasSeen = seen.contains(key)
            let newlyConfirmed = mimeConfirmed.insert(key).inserted
            // 先以弱候选进来、后被响应头确认：提到强候选区
            if wasSeen {
                if newlyConfirmed, let i = candidates.firstIndex(of: url) {
                    candidates.remove(at: i)
                    insertStrong(url)
                }
                return
            }
        }
        guard !seen.contains(key) else { return }
        let cls = SMMedia.classifySniffURL(key, includeAudio: includeAudio)
        if !mime, cls == .reject { return }
        if let rx = sourceRegex {
            let range = NSRange(key.startIndex..., in: key)
            if rx.firstMatch(in: key, range: range) == nil {
                // 书源正则没覆盖（如无扩展名 HLS），但响应头确认是媒体：排在最后兜底，不提前收尾
                guard mime else { return }
                seen.insert(key)
                candidates.append(url)
                return
            }
        } else if !mime {
            // 只排除网页 / 数据文件：/api/play?token=… 这类无扩展名直链要保留
            let path = url.path.lowercased()
            if SMMedia.sniffSoftReject.contains(where: { path.hasSuffix($0) }) { return }
            // 统计 / 广告 / 日志请求里常带 video、play 字样
            let host = url.host?.lowercased() ?? ""
            let noise = ["google", "baidu.com", "cnzz", "umeng", "51.la", "doubleclick", "hm.baidu", "analytics", "beacon"]
            if noise.contains(where: { host.contains($0) }) && !isStrong(url) { return }
        }
        seen.insert(key)
        if isStrong(url) {
            insertStrong(url)
        } else {
            candidates.append(url)
        }
    }

    /// 强候选排到弱候选前面；短暂宽限后收尾（同一页面常先后报出 master / variant）
    private func insertStrong(_ url: URL) {
        if firstStrongAt == nil {
            firstStrongAt = Date()
            if let click = firstAutoClickAt, click <= firstStrongAt! { didNeedAutoPlay = true }
        }
        let firstWeak = candidates.firstIndex { !isStrong($0) } ?? candidates.endIndex
        candidates.insert(url, at: firstWeak)
        scheduleGraceFinish()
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
        if let url = navigationResponse.response.url, SMMedia.isMediaContentType(mime, includeAudio: includeAudio) {
            addCandidate(url, mime: true)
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

    /// 收尾：只有弱候选时先对前几个做 Content-Type / #EXTM3U 探测（并发，最多约 6s），确认的提到最前
    private func finish() {
        guard completion != nil else { return }
        if detectByContentType, !probing, !candidates.isEmpty, !candidates.contains(where: isStrong) {
            probing = true
            timer?.invalidate(); timer = nil
            graceTimer?.invalidate(); graceTimer = nil
            reloadTimer?.invalidate(); reloadTimer = nil
            webView?.stopLoading()
            let targets = Array(candidates.prefix(4))
            let referer = pageURL?.absoluteString
            let ua = webView?.customUserAgent ?? NetworkService.iPhoneUA
            let audio = includeAudio
            Task { @MainActor [weak self] in
                let confirmed = await SnifferMediaProbe.probe(targets, referer: referer, userAgent: ua, includeAudio: audio)
                guard let self, self.probing else { return }
                for u in confirmed.reversed() {
                    self.mimeConfirmed.insert(u.absoluteString)
                    if let i = self.candidates.firstIndex(of: u) {
                        self.candidates.remove(at: i)
                        self.candidates.insert(u, at: 0)
                    }
                }
                if !confirmed.isEmpty { print("[sniffer] Content-Type 探测确认 \(confirmed.count) 个弱候选") }
                self.deliver()
            }
            return
        }
        deliver()
    }

    private func deliver() {
        probing = false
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

/// 弱候选的 Content-Type 探测（与 WebView 无关，不绑主线程）
enum SnifferMediaProbe {
    /// 并发探测：HEAD（不支持时 Range GET 前 1KB），Content-Type 是媒体或正文以 #EXTM3U 开头即确认；保持输入顺序
    static func probe(_ urls: [URL], referer: String?, userAgent: String, includeAudio: Bool) async -> [URL] {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        config.timeoutIntervalForResource = 4
        config.httpCookieStorage = HTTPCookieStorage.shared
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        @Sendable func one(_ url: URL) async -> Bool {
            for method in ["HEAD", "GET"] {
                var r = URLRequest(url: url, timeoutInterval: 3)
                r.httpMethod = method
                r.setValue(userAgent, forHTTPHeaderField: "User-Agent")
                if let referer { r.setValue(referer, forHTTPHeaderField: "Referer") }
                if method == "GET" { r.setValue("bytes=0-1023", forHTTPHeaderField: "Range") }
                guard let res = try? await session.data(for: r), let http = res.1 as? HTTPURLResponse else { continue }
                let data = res.0
                guard (200..<400).contains(http.statusCode) else { continue }
                let type = http.value(forHTTPHeaderField: "Content-Type") ?? ""
                if SMMedia.isMediaContentType(type, includeAudio: includeAudio) { return true }
                if method == "GET", String(decoding: data.prefix(16), as: UTF8.self).hasPrefix("#EXTM3U") { return true }
                if method == "HEAD", !type.isEmpty, !type.lowercased().contains("octet-stream"),
                   !type.lowercased().contains("text/plain") { return false }
            }
            return false
        }
        return await withTaskGroup(of: (Int, Bool).self) { group in
            for (i, u) in urls.enumerated() { group.addTask { (i, await one(u)) } }
            var hits: [Int] = []
            for await (i, ok) in group where ok { hits.append(i) }
            return hits.sorted().map { urls[$0] }
        }
    }

}
