#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
DIR=$(mktemp -d "$PWD/build/v5.XXXXXX")
OUT="$DIR/MacCare 5.1.app"
EXE="$OUT/Contents/MacOS/MacCare5"
swiftc -O -j 4 -swift-version 5 -parse-as-library -target arm64-apple-macos13.0 Sources/*.swift -framework AppKit -framework SwiftUI -o "$DIR/MacCare5"
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"
mv "$DIR/MacCare5" "$EXE"
cp -X AppIcon.icns "$OUT/Contents/Resources/"
cp -X LICENSE "$OUT/Contents/Resources/"
cp -X Info.plist "$OUT/Contents/"
plutil -lint "$OUT/Contents/Info.plist"
# Finder metadata may be reapplied while a cloud-backed build directory syncs.
verified=no
for attempt in 1 2 3; do
  xattr -rd com.apple.FinderInfo "$OUT" 2>/dev/null || true
  if codesign -f --sign - "$OUT" && codesign --verify --strict --verbose=2 "$OUT"; then
    verified=yes
    break
  fi
  sleep 1
done
[[ "$verified" == "yes" ]] || exit 1
xcrun vtool -show-build "$EXE"
cp -X LICENSE "$DIR/LICENSE"
(cd "$DIR" && /usr/bin/zip -Xqr MacCare-5.1-arm64.zip "MacCare 5.1.app" LICENSE)
echo "$DIR" > build/latest.txt
echo "已生成 $OUT"
