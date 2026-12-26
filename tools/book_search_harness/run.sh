#!/bin/bash
# 书内全文搜索匹配逻辑测试（macOS / Linux 有 swiftc 即可）
# usage: bash tools/book_search_harness/run.sh
set -euo pipefail
H=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$H/../.." && pwd)
OUT=${TMPDIR:-/tmp}/book_search_harness
swiftc -swift-version 5 "$ROOT/Legado/Services/BookTextSearch.swift" "$H/main.swift" -o "$OUT"
"$OUT"
