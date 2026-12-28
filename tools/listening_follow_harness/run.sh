#!/bin/bash
# 听书跟读 / 自由浏览判定逻辑测试（macOS / Linux 有 swiftc 即可）
# usage: bash tools/listening_follow_harness/run.sh
set -euo pipefail
H=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$H/../.." && pwd)
OUT=${TMPDIR:-/tmp}/listening_follow_harness
swiftc -swift-version 5 ${SWIFTC_EXTRA:-} "$ROOT/Legado/Services/ListeningFollowPolicy.swift" "$ROOT/Legado/Services/ListeningSleepPolicy.swift" "$H/main.swift" -o "$OUT"
"$OUT"
