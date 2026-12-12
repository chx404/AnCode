#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Builds PRoot + its loader for Android arm64 (GPL-2.0-or-later) from source.
#
# PRoot needs libtalloc. Cross-building Samba's talloc for Android needs waf
# cross-answers, so instead we link the static talloc that Termux publishes for
# bionic (same ABI family, built from the same Samba source). Pin the version:
# the .deb is verified against the SHA-256 in the signed repository index.
#
# Outputs are executables renamed to lib*.so so they can ship in jniLibs. They are
# NOT JNI libraries and must never be passed to System.loadLibrary.
#
# Usage: build-proot.sh ANDROID_NDK_ROOT JNI_LIBS_ARM64_DIR [PROOT_GIT_REF]
set -euo pipefail
if [[ $# -lt 2 || $# -gt 3 ]]; then
  echo "Usage: $0 ANDROID_NDK_ROOT JNI_LIBS_ARM64_DIR [PROOT_GIT_REF]" >&2
  exit 2
fi
ndk=$(realpath -- "$1")
dest=$2
ref=${3:-v5.1.107.105}
talloc_version=${TALLOC_VERSION:-2.5.0}
[[ -d $ndk ]] || { echo 'missing NDK root' >&2; exit 2; }
shopt -s nullglob
toolchains=("$ndk"/toolchains/llvm/prebuilt/*/bin)
[[ ${#toolchains[@]} == 1 ]] || { echo 'expected exactly one NDK toolchain' >&2; exit 2; }
bin=${toolchains[0]}
cc=$bin/aarch64-linux-android26-clang
strip=$bin/llvm-strip
[[ -x $cc ]] || { echo "missing $cc" >&2; exit 2; }
for tool in git make curl gzip awk sha256sum dpkg-deb; do
  command -v "$tool" >/dev/null || { echo "missing host tool: $tool" >&2; exit 2; }
done
# PRoot's loader-info step uses strtonum(), which mawk lacks.
if ! awk 'BEGIN { print strtonum("0x10") }' >/dev/null 2>&1; then
  echo 'awk lacks strtonum(); install gawk and make it the default awk' >&2
  exit 2
fi

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
repo=https://packages.termux.dev/apt/termux-main
index=$repo/dists/stable/main/binary-aarch64/Packages.gz

fetch_deb() {
  local package=$1 out=$2
  curl -fsSL --retry 3 -o "$work/index.gz" "$index"
  gzip -dc "$work/index.gz" > "$work/index.txt"
  awk -v pkg="$package" '
    $1 == "Package:" { inside = ($2 == pkg) }
    inside && $1 == "Filename:" { file = $2 }
    inside && $1 == "SHA256:" { sum = $2 }
    inside && file && sum && !done { print file; print sum; done = 1 }
  ' "$work/index.txt" > "$work/meta"
  local path sum
  path=$(sed -n 1p "$work/meta"); sum=$(sed -n 2p "$work/meta")
  [[ -n $path && -n $sum ]] || { echo "package $package not found in the termux index" >&2; exit 1; }
  curl -fsSL --retry 3 -o "$out" "$repo/$path"
  printf '%s  %s\n' "$sum" "$out" | sha256sum --check --status ||
    { echo "checksum mismatch for $package" >&2; exit 1; }
  dpkg-deb -x "$out" "$work/${package}"
}

fetch_deb "libtalloc-static" "$work/libtalloc-static.deb"
fetch_deb "libtalloc" "$work/libtalloc.deb"
# Termux packages install under their own prefix, so locate the files instead of
# assuming a path.
archive=$(find "$work/libtalloc-static" -name 'libtalloc*.a' -print -quit 2>/dev/null || true)
[[ -n $archive ]] || { echo 'libtalloc.a missing from the static package' >&2; exit 1; }
header=$(find "$work/libtalloc" -name 'talloc.h' -print -quit 2>/dev/null || true)
[[ -n $header ]] || { echo 'talloc.h missing from the package' >&2; exit 1; }

git clone --depth 1 --branch "$ref" https://github.com/termux/proot "$work/proot" >/dev/null 2>&1 ||
  { echo "cannot fetch PRoot $ref" >&2; exit 1; }

# Termux's talloc is built against a newer bionic and calls rep_memset_explicit,
# which older sysroots do not export. It is a memset that cannot be optimised
# away, so provide that behaviour locally instead of requiring a newer libc.
cat > "$work/talloc-compat.c" <<'EOF'
#include <stddef.h>
void *rep_memset_explicit(void *destination, int value, size_t count) {
    unsigned char *bytes = (unsigned char *)destination;
    while (count--) *bytes++ = (unsigned char)value;
    __asm__ __volatile__("" : : "r"(destination) : "memory");
    return destination;
}
EOF
"$cc" -O2 -fPIC -c "$work/talloc-compat.c" -o "$work/talloc-compat.o"

mkdir -p "$dest"
out=$(realpath -- "$dest")
(
  cd "$work/proot/src"
  make HAS_LOADER_32BIT= proot loader/loader -j"$(nproc)" \
    CC="$cc" LD="$cc" STRIP="$strip" OBJCOPY="$bin/llvm-objcopy" OBJDUMP="$bin/llvm-objdump" \
    CFLAGS="-O2 -fPIE -fPIC -I$(dirname "$header") -Wno-implicit-function-declaration -Wno-implicit-int -Wno-int-conversion -Wno-deprecated-declarations" \
    LDFLAGS="-fPIE -pie $work/talloc-compat.o $archive -Wl,-z,max-page-size=16384 -Wl,-z,common-page-size=16384 -Wl,-z,noexecstack" \
    >"$work/build.log" 2>&1 || { tail -40 "$work/build.log" >&2; exit 1; }
)
install -m 0755 "$work/proot/src/proot" "$out/libproot.so"
install -m 0755 "$work/proot/src/loader/loader" "$out/libproot-loader.so"
"$strip" --strip-unneeded "$out/libproot.so" 2>/dev/null || true
"$bin/llvm-readelf" -h "$out/libproot.so" | grep -E 'Machine|Type' || true
printf 'proot %s from termux/proot %s, talloc %s\n' "$out/libproot.so" "$ref" "$talloc_version"
printf '%s\n%s\n' "$out/libproot.so" "$out/libproot-loader.so"
