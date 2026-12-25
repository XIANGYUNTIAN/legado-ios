#if PLAYTEST
import Foundation
import AVFoundation

/// 实测：同一 m3u8 分别用 纯净 / AVURLAsset 原生头 / HeaderProxyLoader 代理 播放，看 20s 内能否走到 >1s
func playOnce(_ label: String, _ item: AVPlayerItem, keep: AnyObject?) async -> String {
    let player = AVPlayer(playerItem: item)
    player.isMuted = true
    player.play()
    for i in 0..<40 {
        try? await Task.sleep(nanoseconds: 500_000_000)
        let t = player.currentTime().seconds
        if item.status == .failed {
            return "\(label): FAILED after \(Double(i)/2)s error=\(item.error.map { "\($0)" } ?? "-") log=\(item.errorLog()?.events.last.map { "\($0.errorStatusCode) \($0.errorComment ?? "")" } ?? "-")"
        }
        if t > 1.0 { player.pause(); return "\(label): PLAYING t=\(t) after \(Double(i)/2)s" }
    }
    let ev = item.errorLog()?.events.map { "\($0.errorStatusCode) \($0.errorDomain) \($0.errorComment ?? "")" }.joined(separator: " | ") ?? "-"
    player.pause()
    _ = keep
    return "\(label): TIMEOUT 20s status=\(item.status.rawValue) t=\(player.currentTime().seconds) errlog=\(ev)"
}

func playTest(_ url: URL) async {
    let headers = ["Referer": (url.scheme ?? "https") + "://" + (url.host ?? "") + "/",
                   "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"]
    print("PLAYTEST url=\(url)")
    print(await playOnce("plain", AVPlayerItem(url: url), keep: nil))
    print(await playOnce("nativeHeaders", MediaAssetFactory.playerItem(url: url, headers: headers), keep: nil))
    let loader = HeaderProxyLoader(headers: headers)
    if let proxied = loader.proxiedURL(for: url) {
        let asset = AVURLAsset(url: proxied)
        asset.resourceLoader.setDelegate(loader, queue: DispatchQueue(label: "pt.loader"))
        print(await playOnce("headerProxyLoader(old)", AVPlayerItem(asset: asset), keep: loader))
    }
}
#endif
