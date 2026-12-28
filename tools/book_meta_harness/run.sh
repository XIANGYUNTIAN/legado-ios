#!/bin/bash
# 本地书籍元数据：文件名解析（书名/作者/注记）、正文开头扫描、编码嗅探、EPUB OPF、合并优先级（需 swiftc；CI 构建前执行）
# usage: bash tools/book_meta_harness/run.sh
set -euo pipefail
H=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$H/../.." && pwd)
OUT=${TMPDIR:-/tmp}/book_meta_harness
swiftc -swift-version 5 ${SWIFTC_EXTRA:-} \
  "$ROOT/Legado/Services/BookMetadataParser.swift" \
  "$H/main.swift" -o "$OUT"
"$OUT"
