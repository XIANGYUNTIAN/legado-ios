import Foundation

var failures = 0
var checks = 0
func expect(_ cond: Bool, _ msg: String) {
    checks += 1
    if !cond { failures += 1; print("FAIL: \(msg)") }
}

// 传入文件路径时：只校验这份 source.json 能被 App 解析
if CommandLine.arguments.count > 1 {
    let url = URL(fileURLWithPath: CommandLine.arguments[1])
    do {
        let data = try Data(contentsOf: url)
        guard let info = try AppUpdateCore.latest(in: data) else {
            print("FAIL: source has no app \(AppUpdateConfig.bundleIdentifier)"); exit(1)
        }
        print("source OK: latest \(info.version) (\(info.build)) \(info.downloadURL) size=\(info.size ?? -1)")
        exit(0)
    } catch {
        print("FAIL: \(error)"); exit(1)
    }
}

// buildNumber
expect(AppUpdateCore.buildNumber("34") == 34, "build 34")
expect(AppUpdateCore.buildNumber(" 35 ") == 35, "build trims")
expect(AppUpdateCore.buildNumber("36.1") == 36, "build 36.1")
expect(AppUpdateCore.buildNumber("") == nil, "empty")
expect(AppUpdateCore.buildNumber(nil) == nil, "nil")
expect(AppUpdateCore.buildNumber("abc") == nil, "abc")

// compareVersion
expect(AppUpdateCore.compareVersion("1.0.10", "1.0.9") == .orderedDescending, "1.0.10 > 1.0.9")
expect(AppUpdateCore.compareVersion("1.0", "1.0.0") == .orderedSame, "1.0 == 1.0.0")
expect(AppUpdateCore.compareVersion("1.2.0", "1.10.0") == .orderedAscending, "1.2 < 1.10")

let json = """
{
  "name": "阅读（果）",
  "identifier": "io.github.xiangyuntian.legado-ios",
  "apps": [
    { "name": "Other", "bundleIdentifier": "com.other.app",
      "versions": [ { "version": "9.9.9", "buildVersion": "999", "downloadURL": "https://x/other.ipa" } ] },
    { "name": "阅读（果）", "bundleIdentifier": "com.legado.ios",
      "version": "1.0.0", "downloadURL": "https://legacy/old.ipa",
      "versions": [
        { "version": "1.0.0", "buildVersion": "35", "date": "2026-12-27T08:00:00Z",
          "localizedDescription": "- a\\n- b",
          "downloadURL": "https://github.com/XIANGYUNTIAN/legado-ios/releases/download/build-35/Legado.ipa",
          "size": 23900000, "minOSVersion": "17.0" },
        { "version": "1.0.0", "buildVersion": "34", "date": "2026-12-26T08:00:00Z",
          "downloadURL": "https://github.com/XIANGYUNTIAN/legado-ios/releases/download/build-34/Legado.ipa",
          "size": 23800000, "minOSVersion": "17.0" }
      ] }
  ]
}
""".data(using: .utf8)!

do {
    let info = try AppUpdateCore.latest(in: json)
    expect(info?.build == 35, "picks highest build (got \(String(describing: info?.build)))")
    expect(info?.downloadURL.absoluteString.hasSuffix("build-35/Legado.ipa") == true, "download URL")
    expect(info?.notes == "- a\n- b", "notes")
    expect(info?.minOSVersion == "17.0", "minOS")
    if let info {
        expect(AppUpdateCore.isNewer(info, currentVersion: "1.0.0", currentBuild: 34), "35 newer than 34")
        expect(!AppUpdateCore.isNewer(info, currentVersion: "1.0.0", currentBuild: 35), "35 not newer than 35")
        expect(!AppUpdateCore.isNewer(info, currentVersion: "1.0.0", currentBuild: 40), "35 not newer than 40")
        expect(!AppUpdateCore.isNewer(info, currentVersion: "1.1.0", currentBuild: 1), "1.0.0 older than 1.1.0")
        expect(AppUpdateCore.isNewer(info, currentVersion: "0.9", currentBuild: 99), "1.0.0 newer than 0.9")
        let inst = AppUpdateCore.installURL(scheme: "sidestore", ipa: info.downloadURL)?.absoluteString ?? ""
        expect(inst == "sidestore://install?url=https%3A%2F%2Fgithub.com%2FXIANGYUNTIAN%2Flegado-ios%2Freleases%2Fdownload%2Fbuild-35%2FLegado.ipa", "install url \(inst)")
    }
    // 侧载后的 bundle id 带 TEAMID 后缀也能匹配
    let suffixed = try AppUpdateCore.latest(in: json, bundleIdentifier: "com.legado.ios.ABCDE12345")
    expect(suffixed?.build == 35, "suffixed bundle id matches")
    expect(try AppUpdateCore.latest(in: json, bundleIdentifier: "com.nope") == nil, "unknown app → nil")
} catch {
    expect(false, "decode threw \(error)")
}

// 只有旧版顶层字段
let legacy = """
{ "name": "x", "apps": [ { "bundleIdentifier": "com.legado.ios", "version": "1.0.1",
  "versionDescription": "old", "downloadURL": "https://h/a.ipa", "size": 5 } ] }
""".data(using: .utf8)!
do {
    let info = try AppUpdateCore.latest(in: legacy)
    expect(info?.version == "1.0.1" && info?.build == 0, "legacy fallback")
    if let info { expect(AppUpdateCore.isNewer(info, currentVersion: "1.0.0", currentBuild: 34), "legacy newer by version") }
} catch { expect(false, "legacy threw \(error)") }

// 深链接
let add = AppUpdateCore.addSourceURL(scheme: "altstore")?.absoluteString ?? ""
expect(add == "altstore://source?url=https%3A%2F%2Fraw.githubusercontent.com%2FXIANGYUNTIAN%2Flegado-ios%2Fdist%2Faltstore%2Fsource.json", "add source \(add)")
expect(AppUpdateCore.sizeText(23_900_000) == "22.8 MB", "size text \(AppUpdateCore.sizeText(23_900_000) ?? "")")
expect(AppUpdateCore.sizeText(nil) == nil, "size nil")

// 下载线路（国内镜像 / GitHub）
expect(DownloadLine.defaultLine(regionCode: "CN", preferredLanguages: ["en-US"]) == .mirror, "line CN region")
expect(DownloadLine.defaultLine(regionCode: "US", preferredLanguages: ["zh-Hans-US"]) == .mirror, "line zh-Hans")
expect(DownloadLine.defaultLine(regionCode: nil, preferredLanguages: ["zh-CN"]) == .mirror, "line zh-CN")
expect(DownloadLine.defaultLine(regionCode: "TW", preferredLanguages: ["zh-Hant-TW"]) == .github, "line zh-Hant")
expect(DownloadLine.defaultLine(regionCode: "US", preferredLanguages: ["en-US", "zh-Hans"]) == .github, "line en first")
expect(DownloadLine.defaultLine(regionCode: nil, preferredLanguages: []) == .github, "line empty")
expect(DownloadLine.stored("mirror") == .mirror && DownloadLine.stored("x") == nil && DownloadLine.stored(nil) == nil, "line stored")
let gh = URL(string: "https://github.com/XIANGYUNTIAN/legado-ios/releases/download/build-35/Legado.ipa")!
let mirrored = DownloadLine.mirror.apply(to: gh)
expect(mirrored.absoluteString == "https://gh-proxy.com/https://github.com/XIANGYUNTIAN/legado-ios/releases/download/build-35/Legado.ipa", "mirror apply \(mirrored)")
expect(DownloadLine.mirror.apply(to: mirrored) == mirrored, "mirror apply idempotent")
expect(DownloadLine.github.apply(to: mirrored) == gh, "github strips prefix")
expect(DownloadLine.github.apply(to: gh) == gh, "github keeps")
let other = URL(string: "https://example.com/a.ipa")!
expect(DownloadLine.mirror.apply(to: other) == other, "mirror only github hosts")
expect(DownloadLine.mirror.sourceURLString == "https://gh-proxy.com/https://raw.githubusercontent.com/XIANGYUNTIAN/legado-ios/dist/altstore/source-cn.json", "mirror source url")
expect(DownloadLine.github.sourceURLString == AppUpdateConfig.sourceURLString, "github source url")
let addCN = AppUpdateCore.addSourceURL(scheme: "sidestore", sourceURL: DownloadLine.mirror.sourceURLString)?.absoluteString ?? ""
expect(addCN == "sidestore://source?url=https%3A%2F%2Fgh-proxy.com%2Fhttps%3A%2F%2Fraw.githubusercontent.com%2FXIANGYUNTIAN%2Flegado-ios%2Fdist%2Faltstore%2Fsource-cn.json", "add cn source \(addCN)")
let instCN = AppUpdateCore.installURL(scheme: "sidestore", ipa: mirrored)?.absoluteString ?? ""
expect(instCN.hasPrefix("sidestore://install?url=https%3A%2F%2Fgh-proxy.com%2Fhttps%3A%2F%2Fgithub.com"), "install cn \(instCN)")

print("update_check_harness: \(checks - failures)/\(checks) passed")
exit(failures == 0 ? 0 : 1)
