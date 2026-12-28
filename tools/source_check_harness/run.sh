#!/bin/bash
# 书源校验结果排序（问题优先 / 响应最快 / 原顺序）与耗时文案（需 swiftc；CI 构建前执行）
# usage: bash tools/source_check_harness/run.sh
set -euo pipefail
H=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$H/../.." && pwd)
OUT=${TMPDIR:-/tmp}/source_check_harness
swiftc -swift-version 5 ${SWIFTC_EXTRA:-} \
  "$ROOT/Legado/Services/SourceCheckOrdering.swift" \
  "$H/main.swift" -o "$OUT"
"$OUT"
