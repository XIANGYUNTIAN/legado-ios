#!/bin/bash
# 有声书地址解析 / 进度逻辑测试（macOS / Linux 有 swiftc 即可）
# usage: bash tools/audio_resolver_harness/run.sh
set -euo pipefail
H=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$H/../.." && pwd)
OUT=${TMPDIR:-/tmp}/audio_resolver_harness
swiftc -swift-version 5 "$ROOT/Legado/Services/AudioUrlResolver.swift" "$H/main.swift" -o "$OUT"
"$OUT"
