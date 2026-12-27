#!/usr/bin/env python3
"""生成 / 更新 AltStore 源（AltStore 2.0 格式 + 旧版顶层字段，兼容 SideStore）。

usage: make_source.py --source altstore/source.json --version 1.0.0 --build 34 \
         --download-url URL --size BYTES --min-os 17.0 --notes-file notes.md \
         --icon-url URL [--keep 10]
现有 source.json 里的 versions 会保留（同 buildVersion 覆盖），按 build 倒序只留最近 --keep 个。
"""
import argparse, datetime, json, os, plistlib

BUNDLE_ID = "com.legado.ios"
REPO = "XIANGYUNTIAN/legado-ios"

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--source", required=True)
    ap.add_argument("--version", required=True)
    ap.add_argument("--build", required=True)
    ap.add_argument("--download-url", required=True)
    ap.add_argument("--size", type=int, required=True)
    ap.add_argument("--min-os", default="17.0")
    ap.add_argument("--notes-file")
    ap.add_argument("--icon-url", required=True)
    ap.add_argument("--keep", type=int, default=10)
    ap.add_argument("--info-plist", help="IPA 里的 Info.plist：自动填 appPermissions.privacy（AltStore 2.0 会核对）")
    a = ap.parse_args()

    notes = ""
    if a.notes_file and os.path.exists(a.notes_file):
        notes = open(a.notes_file, encoding="utf-8").read().strip()
    if len(notes) > 3000:
        notes = notes[:3000].rsplit("\n", 1)[0] + "\n…"
    now = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")

    old_versions = []
    if os.path.exists(a.source):
        try:
            old = json.load(open(a.source, encoding="utf-8"))
            for app in old.get("apps", []):
                if app.get("bundleIdentifier") == BUNDLE_ID:
                    old_versions = app.get("versions", []) or []
        except Exception as e:  # 损坏就重建
            print("warning: existing source unreadable, rebuilding:", e)

    new = {
        "version": a.version,
        "buildVersion": str(a.build),
        "date": now,
        "localizedDescription": notes or f"构建 {a.build}",
        "downloadURL": a.download_url,
        "size": a.size,
        "minOSVersion": a.min_os,
    }
    versions = [v for v in old_versions if str(v.get("buildVersion")) != str(a.build)]
    versions.append(new)
    def key(v):
        try:
            return int(str(v.get("buildVersion", "0")).split(".")[0])
        except ValueError:
            return 0
    versions.sort(key=key, reverse=True)
    versions = versions[: a.keep]
    latest = versions[0]

    privacy = {"NSCameraUsageDescription": "用于扫描书源二维码"}
    if a.info_plist and os.path.exists(a.info_plist):
        with open(a.info_plist, "rb") as f:
            info = plistlib.load(f)
        privacy = {k: str(v) for k, v in sorted(info.items())
                   if k.startswith("NS") and k.endswith("UsageDescription")}

    app = {
        "name": "阅读（果）",
        "bundleIdentifier": BUNDLE_ID,
        "developerName": "XIANGYUNTIAN",
        "subtitle": "legado 书源兼容的 iOS 阅读器",
        "localizedDescription": (
            "阅读（果）是 legado-E（阅读Sigma，GPL-3.0）的 iOS 复刻：兼容 legado 书源，"
            "书架、分页/滚动阅读、听书、漫画、视频、RSS、替换净化、换源、WebDAV 备份等。\n\n"
            "本应用不提供任何内容，需自行导入书源。源码：https://github.com/" + REPO
        ),
        "iconURL": a.icon_url,
        "tintColor": "#C8553D",
        "category": "entertainment",
        "screenshots": [],
        "versions": versions,
        "appPermissions": {
            "entitlements": [],
            "privacy": privacy,
        },
        # 旧版字段（AltStore 1.x / 早期 SideStore 只认这些）
        "version": latest["version"],
        "versionDate": latest["date"],
        "versionDescription": latest["localizedDescription"],
        "downloadURL": latest["downloadURL"],
        "size": latest["size"],
    }
    source = {
        "name": "阅读（果）",
        "identifier": "io.github.xiangyuntian.legado-ios",
        "subtitle": "阅读（果）自动更新源",
        "description": "XIANGYUNTIAN/legado-ios 的构建，由 GitHub Actions 自动发布。",
        "iconURL": a.icon_url,
        "website": "https://github.com/" + REPO,
        "tintColor": "#C8553D",
        "featuredApps": [BUNDLE_ID],
        "apps": [app],
        "news": [],
    }
    os.makedirs(os.path.dirname(a.source) or ".", exist_ok=True)
    with open(a.source, "w", encoding="utf-8") as f:
        json.dump(source, f, ensure_ascii=False, indent=2)
        f.write("\n")
    print(f"source.json: {len(versions)} version(s), latest {latest['version']} ({latest['buildVersion']})")

if __name__ == "__main__":
    main()
