#!/bin/sh
# Builds the menu bar app.
#   menubar/install.sh                      build, put in ~/Applications and open
#   menubar/install.sh --build-only <dir>   write "<dir>/macq menu.app"
# MACQ_UNIVERSAL=1 builds for Apple silicon and Intel; MACQ_VERSION sets the version.
set -eu
here=$(cd "$(dirname "$0")" && pwd)

compile() {  # <arch> <file>
  swiftc -O -swift-version 5 -target "$1-apple-macosx13.0" -o "$2" \
    "$here/CommandLineTool.swift" "$here/Settings.swift" "$here/Status.swift" \
    "$here/Model.swift" "$here/Panel.swift" "$here/main.swift"
}

build() {
  app="$1/macq menu.app"
  version=${MACQ_VERSION:-0.0.0}
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
  binary="$app/Contents/MacOS/macq-menu"
  if [ "${MACQ_UNIVERSAL:-}" = 1 ]; then
    sh "$here/../cli/build.sh" --universal "$app/Contents/Resources/macq"
    arches=$(mktemp -d)
    compile arm64 "$arches/arm64"
    compile x86_64 "$arches/x86_64"
    lipo -create -output "$binary" "$arches/arm64" "$arches/x86_64"
    rm -rf "$arches"
  else
    sh "$here/../cli/build.sh" "$app/Contents/Resources/macq"
    compile "$(uname -m)" "$binary"
  fi
  cp "$here/AppIcon.icns" "$app/Contents/Resources/AppIcon.icns"
  cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>macq-menu</string>
  <key>CFBundleIdentifier</key><string>io.github.joshuabragge.macq-menu</string>
  <key>CFBundleName</key><string>macq menu</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$version</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST
  codesign --force --sign - "$app/Contents/Resources/macq"  # inside before outside
  codesign --force --sign - "$app"
}

install_app() {
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  build "$work"
  target="$HOME/Applications/macq menu.app"
  if [ -e "$target" ]; then
    grep -q io.github.joshuabragge.macq-menu "$target/Contents/Info.plist" ||
      { echo "$target is something else; not replacing it" >&2; exit 1; }
    pkill -f "^$target/Contents/MacOS/macq-menu" || true
    rm -rf "$target"
  fi
  mkdir -p "$HOME/Applications"
  mv "$work/macq menu.app" "$target"
  open "$target"
  echo "installed $target"
}

case "${1:-}" in
  "") install_app ;;
  --build-only) build "${2:?a folder to build into}" ;;
  *) echo "usage: menubar/install.sh [--build-only <dir>]" >&2; exit 2 ;;
esac
