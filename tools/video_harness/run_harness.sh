#!/bin/bash
# usage: run_harness.sh <label> <repo-root>
set +e
LABEL=$1; ROOT=$2; H=$(cd "$(dirname "$0")" && pwd)
PKG=/tmp/vh-$LABEL; rm -rf $PKG; mkdir -p $PKG/Sources/vh
cp $H/Package.swift $PKG/; cp $H/main.swift $PKG/Sources/vh/
FILES="$ROOT/Legado/Engine/*.swift $ROOT/Legado/Models/Book.swift $ROOT/Legado/Models/BookSource.swift $ROOT/Legado/Models/VideoPlayAsset.swift $ROOT/Legado/Services/NetworkService.swift $ROOT/Legado/Services/CookieStore.swift"
for f in $FILES; do cp $f $PKG/Sources/vh/; done
EXTRA=""
if grep -q "enum MediaAssetFactory" $ROOT/Legado/Views/VideoReaderView.swift; then
  { echo "import Foundation"; echo "import AVFoundation"; sed -n '/^enum MediaAssetFactory/,$p' $ROOT/Legado/Views/VideoReaderView.swift | tr -d '\r'; } > $PKG/Sources/vh/Player.swift
  cp $H/PlayTest.swift $PKG/Sources/vh/
  EXTRA="-Xswiftc -DPLAYTEST"
fi
cd $PKG
for iter in 1 2 3 4 5 6; do
  swift build -c debug $EXTRA > /tmp/build-$LABEL.log 2>&1; rc=$?
  grep -E "(swift:[0-9]+:[0-9]+: error|^error:)" /tmp/build-$LABEL.log | sort -u | head -40
  if [ $rc -eq 0 ]; then echo "BUILD OK ($LABEL)"; break; fi
  missing=$(grep -oE "cannot find (type )?'[A-Za-z_]+' in scope" /tmp/build-$LABEL.log | grep -oE "'[A-Za-z_]+'" | tr -d "'" | sort -u)
  added=0
  for m in $missing; do
    f=$(grep -rlE "^\s*(@MainActor\s+)?(final |public |private |fileprivate )*(class|struct|enum|protocol|actor) $m\b" $ROOT/Legado --include=*.swift | head -1)
    if [ -n "$f" ] && ! grep -qE "^import (SwiftUI|UIKit|AVKit)" "$f" && [ ! -f "Sources/vh/$(basename $f)" ]; then
      echo "adding $f for $m"; cp "$f" Sources/vh/; added=1
    else echo "cannot add for $m ($f)"; fi
  done
  [ $added -eq 0 ] && { echo "BUILD FAILED ($LABEL)"; tail -80 /tmp/build-$LABEL.log; exit 0; }
done
./.build/debug/vh $LABEL $H/sources.json "凡人修仙传" 2>&1 | head -200
