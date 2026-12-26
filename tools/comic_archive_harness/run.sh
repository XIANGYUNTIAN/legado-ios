#!/bin/bash
# 本地漫画包（CBZ/ZIP）条目过滤 / 自然排序 / 分章 / 加密探测逻辑测试（macOS 有 swiftc 即可）
# usage: bash tools/comic_archive_harness/run.sh
set -euo pipefail
H=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$H/../.." && pwd)
OUT=${TMPDIR:-/tmp}/comic_archive_harness
swiftc -swift-version 5 "$ROOT/Legado/Services/ComicArchiveIndex.swift" "$H/main.swift" -o "$OUT"
"$OUT"
