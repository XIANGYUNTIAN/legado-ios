#!/bin/bash
# 自动封面：书名/作者匹配、封面地址校验、文件名解析、EPUB 封面定位逻辑测试（需 swiftc；CI 构建前执行）
# usage: bash tools/cover_match_harness/run.sh
set -euo pipefail
H=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$H/../.." && pwd)
OUT=${TMPDIR:-/tmp}/cover_match_harness
swiftc -swift-version 5 "$ROOT/Legado/Services/CoverMatcher.swift" "$H/main.swift" -o "$OUT"
"$OUT"
