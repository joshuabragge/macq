#!/bin/sh
# Builds the menu bar app.
#   menubar/install.sh --build-only <dir>   write "<dir>/macq menu.app"
set -eu
here=$(cd "$(dirname "$0")" && pwd)

build() {
  app="$1/macq menu.app"
  mkdir -p "$app/Contents/MacOS"
  swiftc -O -swift-version 5 -target "$(uname -m)-apple-macosx13.0" \
    -o "$app/Contents/MacOS/macq-menu" "$here/MacqMenu.swift"
  cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>macq-menu</string>
  <key>CFBundleIdentifier</key><string>io.github.joshuabragge.macq-menu</string>
  <key>CFBundleName</key><string>macq menu</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST
}

case "${1:-}" in
  --build-only) build "${2:?a folder to build into}" ;;
  *) echo "usage: menubar/install.sh --build-only <dir>" >&2; exit 2 ;;
esac
