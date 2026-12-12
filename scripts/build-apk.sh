#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Build the ARM64 sideload APK. Every prerequisite is checked before Gradle runs,
# so a missing runtime image or native launcher fails fast with a clear message.
set -euo pipefail
root=$(realpath -- "$(dirname -- "$0")/..")
cd -- "$root"
fail() { printf 'build-apk: %s\n' "$1" >&2; exit 1; }

command -v flutter >/dev/null || fail "flutter is not on PATH"
sdk=${ANDROID_SDK_ROOT:-${ANDROID_HOME:-}}
[[ -n $sdk && -d $sdk ]] || fail "set ANDROID_SDK_ROOT to an installed Android SDK"
ndk=${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-}}
[[ -n $ndk && -d $ndk ]] || fail "set ANDROID_NDK_HOME (r27+) to cross-build the native launcher"
[[ -x android/gradlew ]] || fail "android/gradlew is missing; run 'gradle wrapper --gradle-version 8.14.3' in android/"
# Flutter normally writes this file; create it when CI checks out a bare tree.
if ! grep -q '^flutter.sdk=' android/local.properties 2>/dev/null; then
  flutter_root=$(flutter --version --machine | sed -n 's/.*"flutterRoot" *: *"\([^"]*\)".*/\1/p')
  [[ -n $flutter_root ]] || fail "cannot determine flutter.sdk"
  printf 'flutter.sdk=%s\nsdk.dir=%s\n' "$flutter_root" "$sdk" > android/local.properties
fi

libs=android/app/src/main/jniLibs/arm64-v8a
mkdir -p -- "$libs"
[[ -f $libs/liborca_pty.so ]] || bash android/scripts/build-pty.sh "$ndk" "$libs"
[[ -f $libs/liborca_pty.so ]] || fail "liborca_pty.so was not produced"
for binary in libproot.so libproot-loader.so; do
  [[ -f $libs/$binary ]] || fail "$libs/$binary is missing: run android/scripts/build-proot.sh (see docs/architecture.md)"
done
# BusyBox is optional: the image ships coreutils, and the app never launches it directly.
[[ -f $libs/libbusybox.so ]] || printf 'build-apk: note: libbusybox.so absent, packaging without BusyBox applets\n'
for asset in runtime/ubuntu-arm64.tar.gz.bin runtime/ubuntu-arm64.tar.gz.bin.sha256; do
  [[ -f android/app/src/main/assets/$asset ]] || fail "android/app/src/main/assets/$asset is missing; run runtime/build-runtime.sh"
done
(cd android/app/src/main/assets/runtime && sha256sum --check --status ubuntu-arm64.tar.gz.bin.sha256) ||
  fail "runtime image does not match its SHA-256 manifest"

flutter build apk --release --target-platform android-arm64
apk=build/app/outputs/flutter-apk/app-release.apk
[[ -f $apk ]] || fail "expected $apk"
printf 'APK: %s\n%s\n' "$root/$apk" "$(sha256sum "$apk")"
