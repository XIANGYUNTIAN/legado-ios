#!/bin/bash
# 制作书源启发式逻辑测试（macOS / Linux 有 swiftc 即可）
# usage: bash tools/source_maker_harness/run.sh
set -euo pipefail
H=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$H/../.." && pwd)
OUT=${TMPDIR:-/tmp}/source_maker_harness
swiftc -swift-version 5 "$ROOT/Legado/Services/SourceMaker/SMHTML.swift" "$ROOT/Legado/Services/SourceMaker/SourceMakerCore.swift" "$ROOT/Legado/Services/SourceMaker/SourceMakerMedia.swift" "$H/main.swift" -o "$OUT"
"$OUT" "$H/fixtures"
