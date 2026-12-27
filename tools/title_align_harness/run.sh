#!/bin/bash
# 换源章节对齐逻辑测试（macOS / Linux 有 swiftc 即可）
# usage: bash tools/title_align_harness/run.sh
set -euo pipefail
H=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$H/../.." && pwd)
OUT=${TMPDIR:-/tmp}/title_align_harness
swiftc -swift-version 5 "$ROOT/Legado/Services/RegexCache.swift" "$ROOT/Legado/Services/ChapterTitleMatcher.swift" "$H/main.swift" -o "$OUT"
"$OUT"
