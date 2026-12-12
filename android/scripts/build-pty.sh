#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail
if [[ $# != 2 || ! -d $1/toolchains/llvm/prebuilt ]]; then
  printf 'Usage: %s ANDROID_NDK_ROOT JNI_LIBS_ARM64_DIR\n' "$0" >&2
  exit 2
fi
here=$(dirname -- "$(realpath -- "$0")")
ndk=$(realpath -- "$1")
shopt -s nullglob
candidates=("$ndk"/toolchains/llvm/prebuilt/*/bin/aarch64-linux-android26-clang)
if (( ${#candidates[@]} != 1 )) || [[ ! -x ${candidates[0]:-} ]]; then
  echo 'Expected one runnable Android NDK ARM64 API 26 Clang driver' >&2
  exit 2
fi
mkdir -p -- "$2"
out=$(realpath -- "$2")
tmp=$(mktemp "$out/.pty.XXXXXX")
trap 'rm -f -- "$tmp"' EXIT
"${candidates[0]}" -std=c17 -Wall -Wextra -Werror -O2 -fPIE -pie \
  -Wl,-z,max-page-size=16384 -Wl,-z,common-page-size=16384 -Wl,-z,relro,-z,now \
  "$here/../native/pty_broker.c" -o "$tmp"
chmod 0755 "$tmp"
mv -- "$tmp" "$out/liborca_pty.so"
printf '%s\n' "$out/liborca_pty.so"
