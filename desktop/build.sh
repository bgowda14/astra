#!/bin/bash
# Builds Astra.app and installs it in ~/Applications.
#   ./build.sh          build, sign and install
#   ./build.sh --open   ...and open it
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release
BIN="$(swift build -c release --show-bin-path)/AstraDesktop"

APP=".build/Astra.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Astra"
cp Resources/Info.plist "$APP/Contents/Info.plist"
[ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns "$APP/Contents/Resources/"

# Sign with your Apple Development certificate so macOS remembers the mic and
# speech permissions between builds; falls back to an ad-hoc signature.
IDENTITY="$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/ {print $2; exit}')"
codesign --force --deep --sign "${IDENTITY:--}" "$APP"

DEST="$HOME/Applications/Astra.app"
mkdir -p "$HOME/Applications"
pkill -x Astra 2>/dev/null && sleep 0.5 || true
rm -rf "$DEST"
cp -R "$APP" "$DEST"
echo "Installed $DEST (signed: ${IDENTITY:-ad-hoc})"
[ "${1:-}" = "--open" ] && open "$DEST"
exit 0
