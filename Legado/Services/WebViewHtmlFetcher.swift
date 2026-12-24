import Foundation
import UIKit
import WebKit

/// legado 地址选项 `webView: true` 的实现：隐藏 WKWebView 真实加载页面并执行脚本，
/// 返回渲染后的 HTML（或 `webJs` 脚本的返回值）。
///
/// 对应 legado AnalyzeUrl.getStrResponse 的 `useWebView` 分支（BackstageWebView）。
/// 机制沿用 SiteDomProbe / ComicPageProbe 已真机验证的隐藏 WebView 写法：
/// 主线程创建、硬超时必归还 continuation、强引用在途实例。
/// 失败 / 超时返回空串，由调用方退回普通 HTTP 抓取。
final class WebViewHtmlFetcher: NSObject, WKNavigationDelegate {

    /// 强引用在途实例，避免 continuation 完成前被释放
    private static var active: [WebViewHtmlFetcher] = []

    private var webView: WKWebView?
    private var continuation: CheckedContinuation<String, Never>?
    private var finished = false
    private var script: String = "document.documentElement.outerHTML"

    /// 加载地址并返回渲染后的 HTML。
    /// - Parameters:
    ///   - webJs: legado `webJs`：页面加载完成后执行的脚本，返回值即响应内容；nil 时取整页 outerHTML
    static func html(url: URL,
                     method: String = "GET",
                     body: Data? = nil,
                     headers: [String: String] = [:],
                     webJs: String? = nil,
                     timeout: TimeInterval = 15) async -> String {
        await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
            // WKWebView 必须在主线程创建；continuation 的同步闭包不保证线程。
            Task { @MainActor in
                let fetcher = WebViewHtmlFetcher()
                Self.active.append(fetcher)
                fetcher.start(url: url, method: method, body: body, headers: headers,
                              webJs: webJs, timeout: timeout, continuation: cont)
            }
        }
    }

    private func start(url: URL,
                       method: String,
                       body: Data?,
                       headers: [String: String],
                       webJs: String?,
                       timeout: TimeInterval,
                       continuation: CheckedContinuation<String, Never>) {
        self.continuation = continuation
        if let webJs, !webJs.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            script = webJs
        }
        let config = WKWebViewConfiguration()
        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 1024, height: 1024), configuration: config)
        wv.isHidden = true
        let userAgent = headers.first { $0.key.caseInsensitiveCompare("User-Agent") == .orderedSame }?.value
        wv.customUserAgent = userAgent ?? NetworkService.iPhoneUA
        wv.navigationDelegate = self
        self.webView = wv

        var request = URLRequest(url: url)
        request.httpMethod = method.uppercased()
        if method.uppercased() == "POST" {
            request.httpBody = body
        }
        for (name, value) in headers where name.caseInsensitiveCompare("User-Agent") != .orderedSame {
            request.setValue(value, forHTTPHeaderField: name)
        }
        wv.load(request)

        // 硬超时必须归还 continuation：先尝试取一次当前 DOM，再收口
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(max(timeout, 3) * 1_000_000_000))
            self.collect()
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // 等页面脚本渲染（与 SiteDomProbe 一致的 1.5s 余量）
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self.collect()
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in self.finish("") }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in self.finish("") }
    }

    private func collect() {
        guard !finished, let wv = webView else { return }
        // evaluateJavaScript 卡死兜底
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            self.finish("")
        }
        wv.evaluateJavaScript(script) { [weak self] result, _ in
            var text = ""
            if let string = result as? String {
                text = string
            } else if let number = result as? NSNumber {
                text = number.stringValue
            } else if let result, JSONSerialization.isValidJSONObject(result),
                      let data = try? JSONSerialization.data(withJSONObject: result),
                      let json = String(data: data, encoding: .utf8) {
                text = json
            }
            Task { @MainActor in self?.finish(text) }
        }
    }

    private func finish(_ value: String) {
        guard !finished else { return }
        finished = true
        continuation?.resume(returning: value)
        continuation = nil
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView = nil
        Self.active.removeAll { $0 === self }
    }
}
