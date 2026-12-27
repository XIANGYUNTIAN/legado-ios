#!/bin/bash
# 正则缓存（有界 LRU、负缓存、并发）+ 章节缓存容量 / 孤儿清理逻辑测试（需 swiftc；CI 构建前执行）
# usage: bash tools/regex_cache_harness/run.sh
set -euo pipefail
H=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$H/../.." && pwd)
OUT=${TMPDIR:-/tmp}/regex_cache_harness
swiftc -swift-version 5 \
  "$ROOT/Legado/Services/RegexCache.swift" \
  "$ROOT/Legado/Services/ChapterCachePolicy.swift" \
  "$ROOT/Legado/Services/ChapterDiskStore.swift" \
  "$H/main.swift" -o "$OUT"
"$OUT"
