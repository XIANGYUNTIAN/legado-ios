#!/bin/bash
# 搜索同书合并 / 规范化 / 历史 / 书源分组逻辑测试（macOS / Linux 有 swiftc 即可）
# usage: bash tools/search_merge_harness/run.sh
set -euo pipefail
H=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$H/../.." && pwd)
OUT=${TMPDIR:-/tmp}/search_merge_harness
swiftc -swift-version 5 "$ROOT/Legado/Services/SearchResultMerger.swift" "$H/main.swift" -o "$OUT"
"$OUT"
