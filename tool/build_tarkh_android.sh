#!/usr/bin/env bash
# Build the Tarkh (quanta_core) engine for Android and install it into the
# app's jniLibs, so PrivateLM can run Tarkh locally on Android.
#
# Requires the Tarkh source checkout (default /home/jonas/tarkh) and the
# Android NDK 28.2.13676358 (or ANDROID_NDK_HOME pointing at one).
set -euo pipefail

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
tarkh=${TARKH_REPO:-/home/jonas/tarkh}
if [[ ! -d "$tarkh/quanta_core" ]]; then
  echo "Tarkh checkout not found: $tarkh (set TARKH_REPO)." >&2
  exit 1
fi

sdk=${ANDROID_SDK_ROOT:-${ANDROID_HOME:-}}
if [[ -z "$sdk" && -f "$repo/android/local.properties" ]]; then
  sdk=$(sed -n 's/^sdk.dir=//p' "$repo/android/local.properties")
fi
if [[ -z "$sdk" || ! -d "$sdk" ]]; then
  echo "Android SDK not found (ANDROID_SDK_ROOT/ANDROID_HOME)." >&2
  exit 1
fi
export ANDROID_SDK_ROOT="$sdk" ANDROID_HOME="$sdk"

echo "Building quanta_core for Android (arm64-v8a)…"
"$tarkh/bin/build-quanta-core.sh"

src="$tarkh/quanta_app/.quanta-engine/jniLibs/arm64-v8a"
dest="$repo/android/app/src/main/jniLibs/arm64-v8a"
mkdir -p "$dest"
for lib in libquanta_core.so libquanta_core_i8mm.so; do
  if [[ ! -f "$src/$lib" ]]; then
    echo "Missing build output: $src/$lib" >&2
    exit 1
  fi
  install -m 755 "$src/$lib" "$dest/$lib"
done
echo "Tarkh engine installed into $dest"
