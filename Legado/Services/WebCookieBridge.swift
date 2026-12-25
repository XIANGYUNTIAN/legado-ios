import Foundation
import UIKit
import WebKit

/// App Cookie（HTTPCookieStorage.shared / CookieStore）与 WKWebView Cookie 的双向同步。
///
/// WKWebView 使用独立的 WKHTTPCookieStore，不读 HTTPCookieStorage：书源登录 / 过验证拿到的
/// Cookie 不会自动带进隐藏 WebView；WebView 里 JS 验证种下的 Cookie 也不会回到后续直连请求。
/// legado Android 的 WebView 与 okhttp 共用 CookieManager，这里手动补齐这一步。
enum WebCookieBridge {

    /// 把 App 侧与该地址匹配的 Cookie 写进 WKWebsiteDataStore.default()（加载前调用）
    @MainActor
    static func pushAppCookies(for url: URL) async {
        let cookies = HTTPCookieStorage.shared.cookies(for: url) ?? []
        guard !cookies.isEmpty else { return }
        let store = WKWebsiteDataStore.default().httpCookieStore
        for cookie in cookies {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                store.setCookie(cookie) { cont.resume() }
            }
        }
    }

    /// 把 WebView 里与该地址同站的 Cookie 回写 App（CookieStore 持久化，后续直连请求自动带上）
    static func adoptWebCookies(for url: URL) {
        guard let host = url.host?.lowercased() else { return }
        let site = CookieStore.registrableDomain(host)
        WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
            let matched = cookies.filter { c in
                let d = c.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                return d == host || host.hasSuffix("." + d) || d.hasSuffix(site)
            }
            if !matched.isEmpty { CookieStore.shared.adopt(matched) }
        }
    }

    /// 隐藏 WebView 挂到 key window（透明、1 像素可见区）：
    /// 不在视图层级里的 WKWebView 会被系统节流，video 不加载、不触发媒体请求，部分站点的计时器也不跑。
    static func attachOffscreen(_ webView: WKWebView) {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
            ?? UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .first
        guard let window else { return }
        webView.isHidden = false
        webView.alpha = 0.01
        webView.isUserInteractionEnabled = false
        webView.frame = CGRect(x: 0, y: 0, width: 360, height: 640)
        webView.transform = CGAffineTransform(translationX: -10_000, y: 0)
        window.insertSubview(webView, at: 0)
    }
}

/// 反爬 / JS 验证 / 「请刷新」占位页识别。
enum ChallengeDetector {
    private static let markers: [String] = [
        "请刷新", "刷新查看", "刷新页面", "刷新后", "正在验证", "安全验证", "人机验证", "访问验证",
        "请稍候", "正在跳转", "滑动验证", "请开启javascript", "请启用javascript", "enable javascript",
        "just a moment", "checking your browser", "cf-browser-verification", "cf_chl_",
        "challenge-platform", "ddos-guard", "__jsl_clearance", "yunsuo_session", "_guard/auto.js",
        "document.cookie=", "document.cookie =", "location.reload(", "window.location.reload("
    ]

    /// 文本（正文规则返回值或页面 HTML）是否像「需要执行 JS / 刷新后才有内容」的占位页
    static func looksLikeChallenge(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return false }
        let probe = String(trimmed.prefix(6000)).lowercased()
        if markers.contains(where: { probe.contains($0) }) {
            // 长页面里正常出现「刷新」字样很常见：完整页面只看强特征
            if trimmed.count > 6000 {
                let strong = ["just a moment", "checking your browser", "cf_chl_", "__jsl_clearance",
                              "challenge-platform", "ddos-guard", "_guard/auto.js"]
                return strong.contains(where: { probe.contains($0) })
            }
            return true
        }
        return false
    }

    /// 正文规则返回的短文本是否是「请刷新」类占位（legado 书源常用来提示用户手动刷新正文）
    static func isRefreshPlaceholder(_ text: String) -> Bool {
        let plain = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !plain.isEmpty, plain.count <= 120 else { return false }
        return plain.contains("刷新") || plain.contains("重新加载") || plain.contains("稍后再试")
    }
}
