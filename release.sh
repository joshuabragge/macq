#!/bin/sh
# Builds "macq menu.app" for Apple silicon and Intel and puts it in a disk image.
#   ./release.sh <version>             signed, notarized and stapled: dist/macq-<version>.dmg
#   ./release.sh --unsigned <version>  to try the build out; other Macs will refuse to open it
#   --out <folder>                     write the image there instead of dist/
#
# Signing needs a "Developer ID Application" certificate (SIGN_IDENTITY picks one of several)
# and a notarytool keychain profile called macq (or NOTARY_PROFILE):
#   xcrun notarytool store-credentials macq --apple-id <Apple ID> --team-id <team>
# macOS asks for your keychain password when the key is used. Click Allow, not Always Allow.
set -eu
here=$(cd "$(dirname "$0")" && pwd)

usage() { echo "usage: release.sh [--unsigned] [--out <folder>] <version, such as 1.0>" >&2; exit 2; }
fail() { echo "release: $1" >&2; exit 1; }

signed=yes
out="$here/dist"
version=
while [ $# -gt 0 ]; do
  case "$1" in
    --unsigned) signed= ;;
    --out) [ $# -gt 1 ] || usage; out=$2; shift ;;
    -*) usage ;;
    *) [ -z "$version" ] || usage; version=$1 ;;
  esac
  shift
done
echo "$version" | grep -qxE '[0-9]+(\.[0-9]+){0,2}' || usage

# everything that can be checked, before the build and before any password prompt
if [ "$signed" ]; then
  git -C "$here" diff --quiet HEAD || fail "commit your changes first, so the release matches a commit"
  identity=${SIGN_IDENTITY:-}
  if [ -z "$identity" ]; then
    identity=$(security find-identity -v -p codesigning |
      sed -n 's/^ *[0-9]*) \([0-9A-F]\{40\}\) "Developer ID Application: .*/\1/p' | sort -u)
    [ "$(echo "$identity" | grep -c .)" = 1 ] ||
      fail "need exactly one Developer ID Application certificate; set SIGN_IDENTITY to choose"
  fi
  profile=${NOTARY_PROFILE:-macq}
  xcrun notarytool history --keychain-profile "$profile" >/dev/null || fail \
    "cannot use the notarytool profile $profile. Set it up: xcrun notarytool store-credentials $profile"
  stamp=--timestamp
else
  identity=-
  stamp=--timestamp=none
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
stage="$work/image"
mkdir "$stage"
MACQ_VERSION=$version MACQ_UNIVERSAL=1 sh "$here/menubar/install.sh" --build-only "$stage"
app="$stage/macq menu.app"

# inside before outside; the hardened runtime either way, so what is tried is what ships
codesign --force --options runtime --sign "$identity" $stamp \
  --entitlements "$here/menubar/macq.entitlements" "$app/Contents/Resources/macq"
codesign --force --options runtime --sign "$identity" $stamp "$app"
codesign --verify --deep --strict "$app"

ln -s /Applications "$stage/Applications"
if [ "$signed" ]; then name="macq-$version.dmg"; else name="macq-$version-unsigned.dmg"; fi
image="$work/$name"
hdiutil create -quiet -volname macq -srcfolder "$stage" -format UDZO "$image"

if [ "$signed" ]; then
  codesign --force --sign "$identity" --timestamp "$image"
  echo "release: waiting for Apple to notarize, usually a few minutes"
  xcrun notarytool submit "$image" --keychain-profile "$profile" --wait 2>&1 | tee "$work/notary.log"
  grep -q "status: Accepted" "$work/notary.log" || fail \
    "not notarized. Ask why: xcrun notarytool log <id above> --keychain-profile $profile"
  xcrun stapler staple "$image"
  spctl -a -t open --context context:primary-signature "$image"
fi

# only a finished image appears in the output folder
mkdir -p "$out"
mv "$image" "$out/$name"
echo "release: $out/$name"
shasum -a 256 "$out/$name"
