import Foundation
import UIKit

/// 「我的 › 关于 › 检查更新」：读 AltStore/SideStore 源 JSON，与当前 CFBundleVersion 比较。
@MainActor
final class AppUpdateChecker: ObservableObject {
    static let shared = AppUpdateChecker()

    enum State: Equatable {
        case idle
        case checking
        case upToDate(AppUpdateInfo?)
        case available(AppUpdateInfo)
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var lastChecked: Date?
    /// 本次检查实际用到的线路（所选线路失败、回落另一条时与设置不同）
    @Published private(set) var usedLine: DownloadLine?

    /// 「下载线路」：没设置过时按地区 / 语言自动选（中国大陆或简体中文 → 国内镜像）
    @Published var downloadLine: DownloadLine {
        didSet {
            UserDefaults.standard.set(downloadLine.rawValue, forKey: AppUpdateConfig.downloadLineKey)
            if oldValue != downloadLine { state = .idle; usedLine = nil }
        }
    }

    static var automaticLine: DownloadLine {
        DownloadLine.defaultLine(regionCode: Locale.current.region?.identifier,
                                 preferredLanguages: Locale.preferredLanguages)
    }

    init() {
        downloadLine = DownloadLine.stored(UserDefaults.standard.string(forKey: AppUpdateConfig.downloadLineKey))
            ?? Self.automaticLine
    }

    /// 当前线路下的 IPA 下载地址
    func downloadURL(for info: AppUpdateInfo) -> URL { downloadLine.apply(to: info.downloadURL) }

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
    }
    static var currentBuild: Int {
        AppUpdateCore.buildNumber(Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? 0
    }

    func check() async {
        if state == .checking { return }
        state = .checking
        let primary = downloadLine
        var firstError: String?
        // 先走所选线路；网络失败再试另一条（下载地址仍按所选线路给）
        for line in [primary, primary.other] {
            switch await fetch(line) {
            case .success(let info):
                usedLine = line
                lastChecked = Date()
                guard let info else {
                    state = .failed("源里没有找到本 App")
                    return
                }
                if AppUpdateCore.isNewer(info, currentVersion: Self.currentVersion, currentBuild: Self.currentBuild) {
                    state = .available(info)
                } else {
                    state = .upToDate(info)
                }
                return
            case .failure(let message):
                if firstError == nil { firstError = "\(line.title)：\(message)" }
            }
        }
        state = .failed(firstError ?? "未知错误")
    }

    private enum FetchResult {
        case success(AppUpdateInfo?)
        case failure(String)
    }

    private func fetch(_ line: DownloadLine) async -> FetchResult {
        // raw.githubusercontent.com 有约 5 分钟 CDN 缓存，加时间戳绕开
        guard var comps = URLComponents(string: line.sourceURLString) else { return .failure("源地址无效") }
        comps.queryItems = [URLQueryItem(name: "t", value: String(Int(Date().timeIntervalSince1970)))]
        guard let url = comps.url else { return .failure("源地址无效") }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                return .failure("源地址返回 HTTP \(http.statusCode)")
            }
            return .success(try AppUpdateCore.latest(in: data))
        } catch is DecodingError {
            return .failure("源 JSON 格式无法识别")
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    /// 依次尝试打开 URL（SideStore / AltStore 未安装时 open 回调 false）
    static func open(_ urls: [URL?], completion: @escaping (Bool) -> Void = { _ in }) {
        let list = urls.compactMap { $0 }
        func attempt(_ i: Int) {
            guard i < list.count else { completion(false); return }
            UIApplication.shared.open(list[i], options: [:]) { ok in
                if ok { completion(true) } else { attempt(i + 1) }
            }
        }
        attempt(0)
    }
}
