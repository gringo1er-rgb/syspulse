#!/bin/bash
# Compile SysPulse.app puis l'installe dans ~/Applications et la lance.
set -euo pipefail
cd "$(dirname "$0")"

APP=SysPulse
VERSION="v1.5"
BUILD=build
APPDIR="$BUILD/$APP.app"
ARCH="$(uname -m)"

if ! command -v swiftc >/dev/null 2>&1; then
  echo "swiftc introuvable : installe les Command Line Tools avec :"
  echo "    xcode-select --install"
  echo "puis relance ./build.sh"
  exit 1
fi

echo "[1/4] swiftc -O ($ARCH-apple-macosx13.0)"
rm -rf "$APPDIR"
mkdir -p "$APPDIR/Contents/MacOS" "$APPDIR/Contents/Resources"
swiftc -O -target "$ARCH-apple-macosx13.0" "$APP.swift" -o "$APPDIR/Contents/MacOS/$APP"

echo "[2/4] Info.plist"
cat > "$APPDIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$APP</string>
  <key>CFBundleDisplayName</key><string>$APP</string>
  <key>CFBundleIdentifier</key><string>fr.syspulse.widget</string>
  <key>CFBundleExecutable</key><string>$APP</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
</dict>
</plist>
PLIST

echo "[3/4] signature ad-hoc"
codesign --force --deep --sign - "$APPDIR" >/dev/null 2>&1 || codesign --force --sign - "$APPDIR"

echo "[4/4] installation dans ~/Applications"
mkdir -p "$HOME/Applications"
# Décharger le launch agent AVANT de tuer : sinon KeepAlive relance
# l'instance tuée et le `open` final crée un doublon (deux panneaux
# superposés, clic droit imprévisible).
AGENT="$HOME/Library/LaunchAgents/fr.syspulse.widget.plist"
launchctl bootout "gui/$(id -u)/fr.syspulse.widget" >/dev/null 2>&1 || true
osascript -e "tell application \"$APP\" to quit" >/dev/null 2>&1 || true
pkill -x "$APP" >/dev/null 2>&1 || true
sleep 0.5
rm -rf "$HOME/Applications/$APP.app"
cp -R "$APPDIR" "$HOME/Applications/"
open "$HOME/Applications/$APP.app"
# Ré-activer l'agent de démarrage s'il était installé.
[ -f "$AGENT" ] && launchctl bootstrap "gui/$(id -u)" "$AGENT" >/dev/null 2>&1 || true
echo "OK — $HOME/Applications/$APP.app ($VERSION)"
