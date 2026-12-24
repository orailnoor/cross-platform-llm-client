#!/usr/bin/env bash
# Build QuantaCore.xcframework (iOS device + simulator, arm64) from a Tarkh
# checkout and install it into the tarkh_flutter_apple plugin.
#
# Must run on macOS with Xcode (the GitHub macos-latest runner does this in
# .github/workflows/flint-app-all-platforms.yml and release.yml).
set -euo pipefail

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
tarkh=${TARKH_REPO:-/home/jonas/tarkh}
out=${TARKH_APPLE_OUT:-"$repo/local_plugins/tarkh_flutter_apple/ios/Frameworks"}

if [[ "$(uname -s)" != Darwin ]]; then
  echo "ERROR: Apple builds need macOS + Xcode (run this on the macOS runner)." >&2
  exit 1
fi
if [[ ! -f "$tarkh/quanta_core/quanta_c_api.cpp" ]]; then
  echo "Tarkh checkout not found: $tarkh (set TARKH_REPO)." >&2
  exit 1
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
hdr="$work/include"
mkdir -p "$hdr"
cp "$tarkh/quanta_core/quanta_c_api.hpp" "$hdr/quanta_c_api.h"

compile_slice() {
  local sdk=$1 min=$2 sub=$3
  local sdk_path cxx
  sdk_path=$(xcrun --sdk "$sdk" --show-sdk-path)
  cxx=$(xcrun --sdk "$sdk" --find clang++)
  echo "[tarkh/apple] Compiling $sub slice…"
  mkdir -p "$work/$sub"
  "$cxx" -std=c++20 -O3 -ffast-math -fno-finite-math-only \
    -fvisibility=hidden -DQUANTA_APPLE_EMBEDDED=1 \
    -arch arm64 -isysroot "$sdk_path" "$min" \
    -march=armv8.2-a+dotprod+fp16 \
    -c "$tarkh/quanta_core/quanta_c_api.cpp" \
    -o "$work/$sub/quanta_c_api.o"
  ar rcs "$work/$sub/libquanta_core.a" "$work/$sub/quanta_c_api.o"
}

compile_slice iphoneos "-miphoneos-version-min=16.0" iphoneos
compile_slice iphonesimulator "-mios-simulator-version-min=16.0" iphonesimulator

echo "[tarkh/apple] Packaging QuantaCore.xcframework…"
mkdir -p "$out"
rm -rf "$out/QuantaCore.xcframework"
xcodebuild -create-xcframework \
  -library "$work/iphoneos/libquanta_core.a" -headers "$hdr" \
  -library "$work/iphonesimulator/libquanta_core.a" -headers "$hdr" \
  -output "$out/QuantaCore.xcframework"

echo "QuantaCore.xcframework installed into $out"
