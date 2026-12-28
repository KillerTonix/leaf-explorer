#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mode="${1:---standalone}"
case "$mode" in
    --standalone|--finder|--test) ;;
    *) echo "Usage: bash build.sh [--standalone | --finder | --test]" >&2; exit 2 ;;
esac
if [[ "$mode" != --test ]]; then
    if [[ "$(uname -s)" != Darwin ]]; then
        echo "Building Leaf requires macOS. To test the shared core here, use bash build.sh --test." >&2
        exit 1
    fi
    if ! xcrun --find clang++ >/dev/null 2>&1; then
        echo "Install the Apple command line tools with xcode-select --install, then retry." >&2
        exit 1
    fi
fi
mkdir -p build
work="$(mktemp -d "$PWD/build/.leaf-XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
"${CXX:-c++}" -std=c++17 -Wall -Wextra Tests/session.cpp -o "$work/test"
"$work/test"
if [[ "$mode" == --test ]]; then exit 0; fi

# LEAF_ARCHS="arm64 x86_64" builds for both kinds of Mac. Unset, the build matches this Mac.
archs=()
for arch in ${LEAF_ARCHS:-}; do archs+=(-arch "$arch"); done
app="$work/Leaf.app"
mkdir -p "$app/Contents/MacOS"
cp Mac/Info.plist "$app/Contents/Info.plist"
if [[ "$mode" == --standalone ]]; then
    /usr/bin/plutil -remove NSServices "$app/Contents/Info.plist"
fi
/usr/bin/plutil -lint "$app/Contents/Info.plist"
# The icon is drawn by a small program, so no image files live in the source.
mkdir -p "$app/Contents/Resources"
xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -Wall -Wextra -O2 \
    -mmacosx-version-min=13.0 -framework Cocoa Mac/Icon.mm -o "$work/icon"
"$work/icon" "$work/Leaf.iconset"
/usr/bin/iconutil -c icns "$work/Leaf.iconset" -o "$app/Contents/Resources/Leaf.icns"
xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -fblocks -Wall -Wextra -O2 \
    -mmacosx-version-min=13.0 ${archs[@]+"${archs[@]}"} \
    -framework Cocoa -framework Quartz -framework QuickLookThumbnailing \
    -framework UniformTypeIdentifiers Mac/Leaf.mm -o "$app/Contents/MacOS/Leaf"
/usr/bin/codesign --force --sign - "$app"
/usr/bin/codesign --verify --strict "$app"
out="$PWD/build/Leaf.app"
if [[ -e "$out" || -L "$out" ]]; then
    if [[ -L "$out" || "$(/usr/bin/plutil -extract CFBundleIdentifier raw "$out/Contents/Info.plist")" != local.leaf.browser ]]; then
        echo "Unexpected existing build/Leaf.app. Move it aside and retry." >&2
        exit 1
    fi
    mv "$out" "$work/previous.app"
fi
if ! mv "$app" "$out"; then
    if [[ -d "$work/previous.app" ]]; then mv "$work/previous.app" "$out"; fi
    exit 1
fi
printf 'Built %s (%s)\n' "$out" "$mode"
