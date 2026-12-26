#!/bin/bash
# 外部导入链接（legado:// / yuedu://）解析 + 打开文件路由 + 书架更新判定 逻辑测试
# usage: bash tools/url_scheme_harness/run.sh
set -euo pipefail
H=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$H/../.." && pwd)
OUT=${TMPDIR:-/tmp}/url_scheme_harness
swiftc -swift-version 5 \
  "$ROOT/Legado/Services/ExternalImportLink.swift" \
  "$ROOT/Legado/Services/ShelfUpdateRule.swift" \
  "$H/main.swift" -o "$OUT"
"$OUT"
