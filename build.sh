#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
PROJECT="$ROOT/ios/RemoteOS/RemoteOS.xcodeproj"
SCHEME="RemoteOS"
DERIVED="$ROOT/build/ios-derived"
OUT="$ROOT/build/ipa"
APP="$DERIVED/Build/Products/Release-iphoneos/RemoteOS.app"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "build.sh requires macOS and Xcode." >&2
  exit 1
fi
command -v xcodebuild >/dev/null || { echo "Xcode command line tools are required." >&2; exit 1; }
[[ -d "$PROJECT" ]] || { echo "Missing iOS project: $PROJECT" >&2; exit 1; }

rm -rf "$DERIVED" "$OUT"
mkdir -p "$OUT/Payload"
xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration Release \
  -sdk iphoneos -derivedDataPath "$DERIVED" \
  CODE_SIGNING_ALLOWED=NO build
[[ -d "$APP" ]] || { echo "Build did not produce RemoteOS.app" >&2; exit 1; }
cp -R "$APP" "$OUT/Payload/"
(cd "$OUT" && /usr/bin/zip -qr "$ROOT/build/RemoteOS.ipa" Payload)
echo "Created $ROOT/build/RemoteOS.ipa (unsigned)."
