#!/bin/bash
# 发现分类（legado-E 控件 / 弹性布局 / 缓存）纯逻辑测试（macOS / Linux 有 swiftc 即可）
# usage: bash tools/explore_kind_harness/run.sh
set -euo pipefail
H=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$H/../.." && pwd)
OUT=${TMPDIR:-/tmp}/explore_kind_harness
swiftc -swift-version 5 "$ROOT/Legado/Services/ExploreKindCore.swift" "$H/main.swift" -o "$OUT"
"$OUT"
