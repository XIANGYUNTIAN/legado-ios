import Foundation

// MARK: - AltStore / SideStore 源（自动更新分发）
//
// CI（.github/workflows/build-ios.yml 的 publish 作业）在 main 构建成功或手动
// workflow_dispatch publish=true 时：
//   1. 建 GitHub prerelease `build-<CFBundleVersion>`，附 Legado.ipa
//   2. 更新 `dist` 分支的 altstore/source.json（AltStore 2.0 源格式 + 旧版顶层字段）
// App 内「我的 › 关于 › 检查更新」读这份 JSON，比较 buildVersion。
//
// 本文件只依赖 Foundation（tools/update_check_harness 在 Linux 上直接编译测试）。

enum AppUpdateConfig {
    /// 稳定的源地址：raw.githubusercontent.com 上的 dist 分支
    static let sourceURLString = "https://raw.githubusercontent.com/XIANGYUNTIAN/legado-ios/dist/altstore/source.json"
    /// project.yml 里的 PRODUCT_BUNDLE_IDENTIFIER。免费 Apple ID 侧载后实际 bundle id
    /// 会被 AltStore/SideStore 改成 `com.legado.ios.<TEAMID>`，所以匹配源里的条目时用这个常量。
    static let bundleIdentifier = "com.legado.ios"
    static let releasesPage = "https://github.com/XIANGYUNTIAN/legado-ios/releases"
}

struct AltSourceVersion: Codable, Equatable {
    var version: String
    var buildVersion: String?
    var date: String?
    var localizedDescription: String?
    var downloadURL: String
    var size: Int?
    var minOSVersion: String?
}

struct AltSourceApp: Codable {
    var name: String?
    var bundleIdentifier: String
    var versions: [AltSourceVersion]?
    // 旧版（AltStore 1.x / 早期 SideStore）顶层字段
    var version: String?
    var versionDate: String?
    var versionDescription: String?
    var downloadURL: String?
    var size: Int?
}

struct AltSource: Codable {
    var name: String?
    var identifier: String?
    var apps: [AltSourceApp]
}

/// 一次检查的结论
struct AppUpdateInfo: Equatable {
    var version: String
    var build: Int
    var date: String?
    var notes: String
    var downloadURL: URL
    var size: Int?
    var minOSVersion: String?
}

enum AppUpdateCore {
    /// "34" / "34.1" / " 34 " → 34；无法解析 → nil
    static func buildNumber(_ s: String?) -> Int? {
        guard let s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        let head = s.split(separator: ".").first.map(String.init) ?? s
        return Int(head)
    }

    /// 语义版本比较 "1.0.10" > "1.0.9"
    static func compareVersion(_ a: String, _ b: String) -> ComparisonResult {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x < y ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }

    /// 从源里挑出本 App 的最新版本（versions[] 优先；没有则回落旧版顶层字段）
    static func latest(in data: Data, bundleIdentifier: String = AppUpdateConfig.bundleIdentifier) throws -> AppUpdateInfo? {
        let source = try JSONDecoder().decode(AltSource.self, from: data)
        guard let app = source.apps.first(where: { $0.bundleIdentifier == bundleIdentifier })
                ?? source.apps.first(where: { bundleIdentifier.hasPrefix($0.bundleIdentifier + ".") })
        else { return nil }

        var candidates: [AltSourceVersion] = app.versions ?? []
        if candidates.isEmpty, let v = app.version, let d = app.downloadURL {
            candidates = [AltSourceVersion(version: v, buildVersion: nil, date: app.versionDate,
                                           localizedDescription: app.versionDescription,
                                           downloadURL: d, size: app.size, minOSVersion: nil)]
        }
        let best = candidates.max { lhs, rhs in
            let c = compareVersion(lhs.version, rhs.version)
            if c != .orderedSame { return c == .orderedAscending }
            return (buildNumber(lhs.buildVersion) ?? 0) < (buildNumber(rhs.buildVersion) ?? 0)
        }
        guard let best, let url = URL(string: best.downloadURL) else { return nil }
        return AppUpdateInfo(version: best.version,
                             build: buildNumber(best.buildVersion) ?? 0,
                             date: best.date,
                             notes: best.localizedDescription ?? "",
                             downloadURL: url,
                             size: best.size,
                             minOSVersion: best.minOSVersion)
    }

    /// 源里的版本是否比当前安装的新：先比 version，相同再比 buildVersion
    static func isNewer(_ info: AppUpdateInfo, currentVersion: String, currentBuild: Int) -> Bool {
        switch compareVersion(info.version, currentVersion) {
        case .orderedDescending: return true
        case .orderedAscending: return false
        case .orderedSame: return info.build > currentBuild
        }
    }

    private static func encoded(_ s: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: ":/?&=+#")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    /// sidestore://source?url=… / altstore://source?url=…
    static func addSourceURL(scheme: String, sourceURL: String = AppUpdateConfig.sourceURLString) -> URL? {
        URL(string: "\(scheme)://source?url=\(encoded(sourceURL))")
    }

    /// sidestore://install?url=<ipa> / altstore://install?url=<ipa>（同 bundle id 覆盖安装 = 更新，数据保留）
    static func installURL(scheme: String, ipa: URL) -> URL? {
        URL(string: "\(scheme)://install?url=\(encoded(ipa.absoluteString))")
    }

    static func sizeText(_ bytes: Int?) -> String? {
        guard let bytes, bytes > 0 else { return nil }
        return String(format: "%.1f MB", Double(bytes) / 1_048_576)
    }
}
