#!/bin/bash
# AltStore/SideStore 源解析 + 版本比较 + 深链接逻辑测试（需 swiftc；CI 构建前执行）
# usage: bash tools/update_check_harness/run.sh
set -euo pipefail
H=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$H/../.." && pwd)
OUT=${TMPDIR:-/tmp}/update_check_harness
swiftc -swift-version 5 ${SWIFTC_EXTRA:-} \
  "$ROOT/Legado/Services/AppUpdateCore.swift" \
  "$H/main.swift" -o "$OUT"
"$OUT"
# 若 CI 产出过 source.json（publish 作业），也用同一套解析器验一遍
if [ -n "${SOURCE_JSON:-}" ] && [ -f "$SOURCE_JSON" ]; then
  "$OUT" "$SOURCE_JSON"
fi
