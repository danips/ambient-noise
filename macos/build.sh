#!/bin/bash
set -euo pipefail

if [[ $(uname -s) != Darwin ]]; then
    echo "Build Ambient Noise on a Mac with macOS 13 or later." >&2
    exit 1
fi

if ! /usr/bin/xcode-select --print-path >/dev/null 2>&1 || ! /usr/bin/xcrun --find clang >/dev/null 2>&1; then
    echo "Install Apple's Command Line Tools with xcode-select --install, then run this script again." >&2
    exit 1
fi

cd -- "$(dirname -- "$0")"
case "${1:-}" in
    '') output="$PWD/build" ;;
    --install) output="$HOME/Applications" ;;
    *) echo "Usage: $0 [--install]" >&2; exit 2 ;;
esac

app="$output/Ambient Noise.app"
if [[ -e "$app" ]] && [[ $(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Contents/Info.plist") != local.ambientnoise.AmbientNoise ]]; then
    printf 'A different app already exists at %s\n' "$app" >&2
    exit 1
fi

mkdir -p "$output"
stage=$(mktemp -d "$output/.ambient-noise-build.XXXXXXXX")
cleanup() {
    if [[ -e "$stage/Previous.app" && ! -e "$app" ]]; then
        mv "$stage/Previous.app" "$app" || return
    fi
    rm -rf -- "$stage"
}
trap cleanup EXIT

built="$stage/Ambient Noise.app"
mkdir -p "$built/Contents/MacOS" "$built/Contents/Resources"
cp Info.plist "$built/Contents/Info.plist"
cp Resources/waveform-symbolic.pdf Resources/waveform-active-symbolic.pdf "$built/Contents/Resources/"
/usr/bin/xcrun --sdk macosx clang -O2 -Wall -Wextra -Wno-unused-parameter -fobjc-arc -fblocks -mmacosx-version-min=13.0 \
    main.m NoiseGenerator.c -framework AppKit -framework AudioToolbox \
    -framework CoreAudio -framework ServiceManagement -o "$built/Contents/MacOS/AmbientNoise"
/usr/bin/codesign --force --sign - "$built"
/usr/bin/codesign --verify --strict "$built"
if [[ -e "$app" ]]; then
    mv "$app" "$stage/Previous.app"
fi
mv "$built" "$app"

printf 'Built %s\n' "$app"
if [[ ${1:-} == --install ]]; then
    /usr/bin/open "$app"
fi
