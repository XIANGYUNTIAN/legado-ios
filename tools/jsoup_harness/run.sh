#!/bin/bash
set +e
ROOT=$1; H=$(cd "$(dirname "$0")" && pwd)
PKG=/tmp/jh; rm -rf $PKG; mkdir -p $PKG/Sources/vh
cp $ROOT/tools/video_harness/Package.swift $PKG/; cp $H/main.swift $PKG/Sources/vh/
for f in $ROOT/Legado/Engine/*.swift $ROOT/Legado/Models/Book.swift $ROOT/Legado/Models/BookSource.swift $ROOT/Legado/Models/VideoPlayAsset.swift $ROOT/Legado/Services/NetworkService.swift $ROOT/Legado/Services/CookieStore.swift; do cp $f $PKG/Sources/vh/; done
cd $PKG
for iter in 1 2 3 4 5 6; do
  swift build -c debug > /tmp/jh.log 2>&1; rc=$?
  grep -E "(swift:[0-9]+:[0-9]+: error|^error:)" /tmp/jh.log | sort -u | head -40
  if [ $rc -eq 0 ]; then echo "BUILD OK"; break; fi
  missing=$(grep -oE "cannot find (type )?'[A-Za-z_]+' in scope" /tmp/jh.log | grep -oE "'[A-Za-z_]+'" | tr -d "'" | sort -u)
  added=0
  for m in $missing; do
    f=$(grep -rlE "^\s*(@MainActor\s+)?(final |public |private |fileprivate )*(class|struct|enum|protocol|actor) $m\b" $ROOT/Legado --include=*.swift | head -1)
    if [ -n "$f" ] && ! grep -qE "^import (SwiftUI|UIKit|AVKit)" "$f" && [ ! -f "Sources/vh/$(basename $f)" ]; then cp "$f" Sources/vh/; added=1; echo "added $f"; else echo "cannot add $m ($f)"; fi
  done
  [ $added -eq 0 ] && { echo BUILD FAILED; tail -60 /tmp/jh.log; exit 0; }
done
./.build/debug/vh $H/sources.json 2>&1 | head -100
