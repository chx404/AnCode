#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Builds PRoot for Android arm64 from the GPL upstream (termux/proot).
#
# PRoot needs libtalloc and optionally libandroid-shmem. The NDK ships neither,
# so this script cross-builds talloc first and then PRoot with the NDK toolchain.
# Both binaries are executables renamed to lib*.so so they can ship in jniLibs;
# they are NOT JNI libraries and must never be passed to System.loadLibrary.
#
# Usage: build-proot.sh ANDROID_NDK_ROOT JNI_LIBS_ARM64_DIR [PROOT_GIT_REF]
# Ref default is the tag this recipe was reviewed against; pin your own.
set -euo pipefail
if [[ $# -lt 2 || $# -gt 3 ]]; then
  echo "Usage: $0 ANDROID_NDK_ROOT JNI_LIBS_ARM64_DIR [PROOT_GIT_REF]" >&2
  exit 2
fi
ndk=$(realpath -- "$1")
dest=$2
ref=${3:-master}
[[ -d $ndk ]] || { echo 'missing NDK root' >&2; exit 2; }
shopt -s nullglob
toolchains=("$ndk"/toolchains/llvm/prebuilt/*/bin)
[[ ${#toolchains[@]} == 1 ]] || { echo 'expected exactly one NDK toolchain' >&2; exit 2; }
bin=${toolchains[0]}
cc=$bin/aarch64-linux-android26-clang
ar=$bin/llvm-ar
[[ -x $cc && -x $ar ]] || { echo "missing NDK clang/ar in $bin" >&2; exit 2; }

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
git clone --depth 1 --branch "$ref" https://github.com/termux/proot "$work/proot" ||
  { echo "cannot fetch PRoot ref $ref" >&2; exit 1; }
[[ -f $work/proot/src/GNUmakefile ]] || { echo 'unexpected PRoot layout' >&2; exit 1; }

# talloc: small, self-contained; Samba's tarball builds with a plain cc.
talloc_version=${TALLOC_VERSION:-2.4.2}
curl -fsSL --retry 3 -o "$work/talloc.tar.gz" "https://www.samba.org/ftp/talloc/talloc-$talloc_version.tar.gz"
tar -xzf "$work/talloc.tar.gz" -C "$work"
prefixed=$work/talloc-$talloc_version/bin/default
if [[ ! -x $work/talloc-$talloc_version/configure ]]; then
  echo "talloc $talloc_version has no configure script; pin a release that ships one" >&2
  exit 1
fi
( cd "$work/talloc-$talloc_version" && \
  CC="$cc" AR="$ar" RANLIB=$bin/llvm-ranlib \
  CFLAGS="-fPIC -O2" ./configure --prefix="$prefixed" --disable-rpath --without-gettext >/dev/null && \
  make -j"$(nproc)" >/dev/null && make install >/dev/null ) ||
  { echo 'talloc cross-build failed' >&2; exit 1; }

mkdir -p "$dest"
out=$(realpath -- "$dest")
(
  cd "$work/proot/src"
  make HAS_LOADER_32BIT= proot loader/loader -j"$(nproc)" \
    CC="$cc" LD="$cc" STRIP="$bin/llvm-strip" \
    CC_LD="$cc" \
    CFLAGS="-O2 -fPIE -pie -I$prefixed/include" \
    LDFLAGS="-L$prefixed/lib -ltalloc -fPIE -pie -Wl,-z,max-page-size=16384 -Wl,-z,common-page-size=16384 -Wl,-z,relro,-z,now" \
    >"$work/build.log" 2>&1 || { tail -30 "$work/build.log" >&2; exit 1; }
)
install -m 0755 "$work/proot/src/proot" "$out/libproot.so"
install -m 0755 "$work/proot/src/loader/loader" "$out/libproot-loader.so"
file "$out/libproot.so" "$out/libproot-loader.so" 2>/dev/null || true
printf '%s\n%s\n' "$out/libproot.so" "$out/libproot-loader.so"
