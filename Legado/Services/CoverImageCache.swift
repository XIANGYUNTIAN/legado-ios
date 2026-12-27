import Foundation
import UIKit
import ImageIO
import CryptoKit
import Network

// MARK: - 自动封面设置（UserDefaults；界面用 @AppStorage 读写同一组键）

enum CoverSettings {
    static let autoFetchKey = "cover.autoFetch"
    static let wifiOnlyKey = "cover.wifiOnly"
    static let ruleEnabledKey = "cover.rule.enabled"
    static let ruleSearchUrlKey = "cover.rule.searchUrl"
    static let ruleCoverRuleKey = "cover.rule.coverRule"

    /// 「自动获取封面」默认开
    static var autoFetch: Bool {
        UserDefaults.standard.object(forKey: autoFetchKey) as? Bool ?? true
    }
    /// 「仅 Wi‑Fi」默认关
    static var wifiOnly: Bool {
        UserDefaults.standard.bool(forKey: wifiOnlyKey)
    }
    /// legado 风格封面规则：搜索地址（{{key}} 书名、{{author}} 作者，支持 legado 地址语法）+ 封面规则
    static var rule: (searchUrl: String, coverRule: String)? {
        let d = UserDefaults.standard
        guard d.bool(forKey: ruleEnabledKey) else { return nil }
        let url = (d.string(forKey: ruleSearchUrlKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rule = (d.string(forKey: ruleCoverRuleKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty, !rule.isEmpty else { return nil }
        return (url, rule)
    }
}

// MARK: - 网络类型（仅 Wi‑Fi 判断）

final class NetworkPathWatcher: @unchecked Sendable {
    static let shared = NetworkPathWatcher()
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var path: NWPath?

    private init() {
        monitor.pathUpdateHandler = { [weak self] p in
            self?.lock.lock(); self?.path = p; self?.lock.unlock()
        }
        monitor.start(queue: DispatchQueue(label: "legado.cover.path"))
    }

    /// 当前是否 Wi‑Fi / 有线（未知时按「不是」处理，仅 Wi‑Fi 模式下宁可不取）
    var isOnWiFi: Bool {
        lock.lock(); defer { lock.unlock() }
        guard let p = path, p.status == .satisfied else { return false }
        return (p.usesInterfaceType(.wifi) || p.usesInterfaceType(.wiredEthernet)) && !p.isExpensive
    }

    var isOnline: Bool {
        lock.lock(); defer { lock.unlock() }
        return path?.status == .satisfied
    }

    /// 按设置是否允许走网络取封面
    var allowsCoverNetwork: Bool {
        CoverSettings.wifiOnly ? isOnWiFi : true
    }
}

// MARK: - 封面图片缓存（内存 NSCache + 磁盘 LRU，带容量上限）
//
// 以前书源搜索 / 发现列表的封面用 AsyncImage（只有系统 URLCache，无上限管理），
// 书架封面在 Documents/Covers 下无限增长（生成封面也写盘）。这里统一：
//   - 远程封面下载结果按 URL 的 SHA256 存 Caches/CoverCache，总量超过上限按最久未用淘汰；
//   - 内存 NSCache 按像素字节计成本，上限 48MB；
//   - 下载后校验：魔数是图片、能解码、尺寸像封面（排除 1×1 / 横幅 / HTML 错误页），并下采样到长边 ≤ 720px。

final class CoverImageCache: @unchecked Sendable {
    static let shared = CoverImageCache()

    /// 磁盘缓存上限
    static let diskLimitBytes: Int64 = 80 * 1024 * 1024
    /// 下采样长边像素
    static let maxPixel: CGFloat = 720

    private let dir: URL
    private let memory = NSCache<NSString, UIImage>()
    private let io = DispatchQueue(label: "legado.cover.cache", qos: .utility)
    private var writesSinceTrim = 0
    private let lock = NSLock()

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        dir = caches.appendingPathComponent("CoverCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        memory.totalCostLimit = 48 * 1024 * 1024
        memory.countLimit = 400
        io.async { [weak self] in self?.trimIfNeeded(force: true) }
    }

    private func key(_ url: String) -> String {
        SHA256.hash(data: Data(url.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func fileURL(_ url: String) -> URL { dir.appendingPathComponent(key(url) + ".img") }

    static func cost(_ img: UIImage) -> Int {
        let px = img.size.width * img.scale * img.size.height * img.scale
        return Int(px * 4)
    }

    /// 只查缓存（内存 → 磁盘），不走网络
    func cached(_ url: String) -> UIImage? {
        if let m = memory.object(forKey: url as NSString) { return m }
        let f = fileURL(url)
        guard let data = try? Data(contentsOf: f), let img = Self.decode(data) else { return nil }
        memory.setObject(img, forKey: url as NSString, cost: Self.cost(img))
        // 读命中刷新修改时间，供 LRU 淘汰
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: f.path)
        return img
    }

    /// 取封面：缓存优先，否则下载 + 校验 + 写缓存。rawURL 可带 legado `,{"headers":{}}` 选项。
    func image(for rawURL: String, headers extra: [String: String] = [:], referer: String? = nil,
               timeout: TimeInterval = 10) async -> UIImage? {
        let (urlString, optHeaders) = CoverMatcher.stripOptions(rawURL)
        let absolute = urlString.hasPrefix("//") ? "https:" + urlString : urlString
        if let hit = cached(absolute) { return hit }
        guard let url = URLSanitizer.sanitize(absolute) else { return nil }
        var headers = extra.merging(optHeaders) { _, new in new }
        if headers["Referer"] == nil, headers["referer"] == nil, let referer, !referer.isEmpty {
            headers["Referer"] = referer
        }
        guard let data = try? await NetworkService.shared.fetchData(from: url, headers: headers.isEmpty ? nil : headers,
                                                                    timeout: timeout),
              CoverMatcher.imageKind(data) != nil,
              let img = Self.decode(data),
              CoverMatcher.isPlausibleCoverSize(width: Double(img.size.width * img.scale),
                                                height: Double(img.size.height * img.scale))
        else { return nil }
        memory.setObject(img, forKey: absolute as NSString, cost: Self.cost(img))
        let f = fileURL(absolute)
        io.async { [weak self] in
            guard let self else { return }
            try? (img.jpegData(compressionQuality: 0.85) ?? data).write(to: f, options: .atomic)
            self.lock.lock(); self.writesSinceTrim += 1; let n = self.writesSinceTrim; self.lock.unlock()
            if n >= 20 { self.trimIfNeeded(force: true) }
        }
        return img
    }

    /// ImageIO 下采样解码（webp / heic 也行），长边 ≤ maxPixel
    static func decode(_ data: Data, maxPixel: CGFloat = CoverImageCache.maxPixel) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    /// 超过上限时按修改时间从旧到新删到 80%
    private func trimIfNeeded(force: Bool) {
        lock.lock(); writesSinceTrim = 0; lock.unlock()
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])
        else { return }
        var items: [(URL, Int64, Date)] = files.compactMap { u in
            let v = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return (u, Int64(v?.fileSize ?? 0), v?.contentModificationDate ?? .distantPast)
        }
        var total = items.reduce(Int64(0)) { $0 + $1.1 }
        guard total > Self.diskLimitBytes else { return }
        items.sort { $0.2 < $1.2 }
        let target = Self.diskLimitBytes * 8 / 10
        for (u, size, _) in items where total > target {
            try? fm.removeItem(at: u)
            total -= size
        }
    }

    /// 当前磁盘占用（设置页显示）
    func diskUsage() async -> Int64 {
        await withCheckedContinuation { cont in
            io.async { [dir] in
                let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
                let total = files.reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
                cont.resume(returning: total)
            }
        }
    }

    func clear() {
        memory.removeAllObjects()
        io.async { [dir] in
            let fm = FileManager.default
            for f in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
                try? fm.removeItem(at: f)
            }
        }
    }
}
