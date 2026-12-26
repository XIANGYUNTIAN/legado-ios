import Foundation

/// 有声书（bookSourceType == 1）地址解析与播放进度计算。
///
/// 与视频链路（VideoReaderView / VideoPlayAsset）分开：音频站点的正文规则通常直接返回
/// 一条 mp3 / m4a / m3u8 地址，或返回一个播放页（需要嗅探）。这里只做纯字符串 / URL 逻辑，
/// 不依赖 UIKit，便于 `tools/audio_resolver_harness` 用 swiftc 直接编译测试。
enum AudioUrlResolver {

    /// 视为音频直链的扩展名（m3u8 既可能是视频也可能是音频 HLS，按音频处理）
    static let audioExtensions = [".mp3", ".m4a", ".aac", ".m3u8", ".ogg", ".flac", ".wav", ".opus"]

    // MARK: - legado 地址选项

    /// 解析 legado 的「URL + ##$##,{选项}」语法（章节地址与正文规则结果均可能携带）。
    /// 返回（真实地址，是否要求 webView 模式）。
    static func parseURLOption(_ raw: String) -> (url: String, webView: Bool) {
        guard raw.contains("##$##") else { return (raw, false) }
        let parts = raw.components(separatedBy: "##$##")
        let urlPart = parts.first ?? raw
        let optPart = parts.dropFirst().joined(separator: "##$##")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "^,", with: "", options: .regularExpression)
        var webView = false
        if let data = optPart.data(using: .utf8),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let w = obj["webView"] as? Bool {
                webView = w
            } else if let w = obj["webView"] as? String,
                      w.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true" {
                webView = true
            }
        }
        return (urlPart, webView)
    }

    // MARK: - 地址判定

    static func isAudioURL(_ raw: String) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, let url = URL(string: s), url.scheme?.hasPrefix("http") == true else { return false }
        let path = url.path.lowercased()
        if audioExtensions.contains(where: { path.hasSuffix($0) }) { return true }
        // 无扩展名的音频接口（/api/audio?id=…）按路径关键词兜底
        let lower = s.lowercased()
        return lower.contains("/audio") || lower.contains("audio.") || lower.contains("mime=audio")
    }

    /// 仅接受 http/https 的 URL 构造（与 URLSanitizer 同语义，但保持本文件可被 swiftc 单独编译）
    static func sanitize(_ raw: String) -> URL? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, let u = URL(string: s),
              let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https",
              u.host?.isEmpty == false else { return nil }
        return u
    }

    static func absolutize(_ raw: String, base: URL?) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        s = s.replacingOccurrences(of: "\\/", with: "/")
        if s.hasPrefix("//") { s = "https:" + s }
        if s.hasPrefix("http://") || s.hasPrefix("https://") {
            return sanitize(s)
        }
        guard let base else { return nil }
        guard let u = URL(string: s, relativeTo: base)?.absoluteURL,
              let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        return u
    }

    // MARK: - 从文本 / HTML 中找音频直链

    /// 依次尝试：整段就是一条地址 → `<audio src>` / `<source src>` → 常见 JS 变量 → 扩展名正则。
    /// `base` 为页面地址（相对地址解析基准）。
    static func firstAudioURL(in text: String, base: URL?) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, !trimmed.contains("<"), !trimmed.contains("\n") {
            if let u = absolutize(trimmed, base: base), isAudioURL(u.absoluteString) {
                return u.absoluteString
            }
        }
        let html = text.replacingOccurrences(of: "\\/", with: "/")
        // 1) 标签属性：<audio src=…>、<source src=…>、data-src / data-url
        let tagPatterns = [
            #"<(?:audio|source)[^>]*\bsrc\s*=\s*["']([^"']+)["']"#,
            #"<(?:audio|source)[^>]*\bdata-(?:src|url)\s*=\s*["']([^"']+)["']"#
        ]
        for pattern in tagPatterns {
            if let hit = firstMatch(pattern, in: html, group: 1),
               let u = absolutize(hit, base: base), isAudioURL(u.absoluteString) {
                return u.absoluteString
            }
        }
        // 2) JS 变量：url / src / playUrl / now / audio
        let jsPatterns = [
            #"(?:playUrl|play_url|audioUrl|audio_url|musicUrl|url|src)\s*[:=]\s*["']([^"']+\.(?:mp3|m4a|aac|m3u8|ogg|flac|wav|opus)[^"']*)["']"#
        ]
        for pattern in jsPatterns {
            if let hit = firstMatch(pattern, in: html, group: 1),
               let u = absolutize(hit, base: base), isAudioURL(u.absoluteString) {
                return u.absoluteString
            }
        }
        // 3) 裸扩展名正则
        if let hit = firstMatch(#"https?://[^\s"'<>\\]+\.(?:mp3|m4a|aac|m3u8|ogg|flac|wav|opus)[^\s"'<>\\]*"#,
                                 in: html, group: 0),
           let u = absolutize(hit, base: base) {
            return u.absoluteString
        }
        return nil
    }

    private static func firstMatch(_ pattern: String, in text: String, group: Int) -> String? {
        guard let rx = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = text as NSString
        guard let m = rx.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges > group else { return nil }
        let hit = ns.substring(with: m.range(at: group)).trimmingCharacters(in: .whitespacesAndNewlines)
        return hit.isEmpty ? nil : hit
    }

    // MARK: - 进度

    /// 恢复播放位置：距结尾不足 3 秒视为已播完，从 0 开始（避免一进来就跳下一集）。
    static func resumePosition(saved: Double, duration: Double) -> Double {
        guard saved.isFinite, saved > 0 else { return 0 }
        guard duration.isFinite, duration > 0 else { return saved }
        if saved >= duration - 3 { return 0 }
        return min(saved, max(0, duration - 1))
    }

    /// 是否已播到结尾（自动下一集判定）
    static func isFinished(position: Double, duration: Double) -> Bool {
        guard duration.isFinite, duration > 0 else { return false }
        return position >= duration - 1.5
    }

    /// 秒 → "mm:ss" / "h:mm:ss"
    static func timeText(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds.rounded())
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }

    /// 倍速档位（与视频播放器一致）
    static let playbackRates: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0]

    static func rateLabel(_ rate: Double) -> String {
        if rate == rate.rounded() { return "\(Int(rate))×" }
        var text = String(format: "%.2f", rate)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text + "×"
    }
}
