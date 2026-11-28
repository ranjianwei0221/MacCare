#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
SRC="$ROOT/Sources"
OUT="$ROOT/build/MacCare.app"

rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"

cp "$ROOT/AppIcon.icns" "$OUT/Contents/Resources/AppIcon.icns"
cp "$ROOT/Info.plist" "$OUT/Contents/Info.plist"

swiftc -parse-as-library -O -swift-version 5 \
  "$SRC/Models.swift" \
  "$SRC/SystemProbe.swift" \
  "$SRC/Maintenance.swift" \
  "$SRC/Optimizer.swift" \
  "$SRC/FreezeRescueView.swift" \
  "$SRC/Views.swift" \
  "$SRC/MacCareApp.swift" \
  -o "$OUT/Contents/MacOS/MacCare" \
  -framework SwiftUI -framework AppKit

rm -rf "$OUT/Contents/_CodeSignature"
xattr -cr "$OUT" 2>/dev/null || true

echo "Built $OUT"
