#!/bin/sh
# Builds the macq command.
#   cli/build.sh <file>              for this Mac
#   cli/build.sh --universal <file>  for Apple silicon and Intel
#   cli/build.sh --install           build and put in ~/.local/bin/macq
set -eu
here=$(cd "$(dirname "$0")" && pwd)

compile() {  # <arch> <file>
  swiftc -O -swift-version 5 -target "$1-apple-macosx13.0" -o "$2" \
    "$here/JSON.swift" "$here/Processes.swift" "$here/Queue.swift" "$here/Needs.swift" "$here/Schedule.swift" "$here/Run.swift" \
    "$here/Help.swift" "$here/main.swift"
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
case "${1:-}" in
  --universal)
    out=${2:?a file to write}
    compile arm64 "$work/arm64"
    compile x86_64 "$work/x86_64"
    lipo -create -output "$out" "$work/arm64" "$work/x86_64" ;;
  --install)
    compile "$(uname -m)" "$work/macq"
    mkdir -p "$HOME/.local/bin"
    rm -f "$HOME/.local/bin/macq"  # a link from the app must not be written through
    install -m 755 "$work/macq" "$HOME/.local/bin/macq"
    echo "installed $HOME/.local/bin/macq" ;;
  "" | -*) echo "usage: cli/build.sh <file> | --universal <file> | --install" >&2; exit 2 ;;
  *) compile "$(uname -m)" "$1" ;;
esac
