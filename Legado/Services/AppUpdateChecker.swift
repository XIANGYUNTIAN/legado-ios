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

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
    }
    static var currentBuild: Int {
        AppUpdateCore.buildNumber(Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? 0
    }

    func check() async {
        if state == .checking { return }
        state = .checking
        do {
            // raw.githubusercontent.com 有约 5 分钟 CDN 缓存，加时间戳绕开
            var comps = URLComponents(string: AppUpdateConfig.sourceURLString)!
            comps.queryItems = [URLQueryItem(name: "t", value: String(Int(Date().timeIntervalSince1970)))]
            var req = URLRequest(url: comps.url!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                state = .failed("源地址返回 HTTP \(http.statusCode)")
                return
            }
            lastChecked = Date()
            guard let info = try AppUpdateCore.latest(in: data) else {
                state = .failed("源里没有找到本 App")
                return
            }
            if AppUpdateCore.isNewer(info, currentVersion: Self.currentVersion, currentBuild: Self.currentBuild) {
                state = .available(info)
            } else {
                state = .upToDate(info)
            }
        } catch is DecodingError {
            state = .failed("源 JSON 格式无法识别")
        } catch {
            state = .failed(error.localizedDescription)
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
