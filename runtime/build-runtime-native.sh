#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Build the arm64 runtime image without Docker: debootstrap + an official Node tarball.
# Produces the same artifact as build-runtime.sh (ubuntu-arm64.tar.gz + .sha256).
#
# Usage: build-runtime-native.sh NODE_SHA256 OUTPUT_DIR [NODE_VERSION]
#   NODE_SHA256 is the published SHA-256 for node-vVERSION-linux-arm64.tar.xz
#   (https://nodejs.org/dist/VERSION/SHASUMS256.txt). It is required so a
#   tampered mirror cannot slip a different binary into the APK.
set -euo pipefail
if [[ $# -lt 2 || $# -gt 3 ]]; then
  echo "Usage: $0 NODE_SHA256 OUTPUT_DIR [NODE_VERSION]" >&2
  exit 2
fi
node_sha=${1,,}
out=$2
node_version=${3:-v24.11.1}
[[ $node_sha =~ ^[0-9a-f]{64}$ ]] || { echo 'NODE_SHA256 must be 64 hex characters' >&2; exit 2; }
[[ $node_version =~ ^v24\.[0-9]+\.[0-9]+$ ]] || { echo 'NODE_VERSION must be a Node 24 release' >&2; exit 2; }
[[ $EUID == 0 ]] || { echo 'debootstrap needs root' >&2; exit 2; }
command -v debootstrap >/dev/null || { echo 'install debootstrap first' >&2; exit 2; }

mkdir -p -- "$out"
out=$(realpath -- "$out")
stage=$(mktemp -d /tmp/orca-runtime.XXXXXX)
cleanup() { rm -rf -- "$stage"; }
trap cleanup EXIT
rootfs=$stage/rootfs
node_tar=$stage/node.tar.xz

curl -fsSL --retry 3 -o "$node_tar" "https://nodejs.org/dist/$node_version/node-$node_version-linux-arm64.tar.xz"
printf '%s  %s\n' "$node_sha" "$node_tar" | sha256sum --check --status || { echo 'Node archive checksum mismatch' >&2; exit 1; }

debootstrap --variant=minbase --arch=arm64 --components=main,universe \
  --include=ca-certificates,curl,git,libstdc++6,libatomic1,python3,ripgrep \
  noble "$rootfs" http://ports.ubuntu.com/ubuntu-ports >"$stage/debootstrap.log" 2>&1 ||
  { tail -20 "$stage/debootstrap.log" >&2; exit 1; }

mkdir -p "$rootfs/usr/local" "$rootfs/proc" "$rootfs/dev" "$rootfs/orca" "$rootfs/engine"
tar -xJf "$node_tar" --strip-components=1 -C "$rootfs/usr/local"
rm -f "$node_tar"

# Host-provided files that a container would supply at run time.
cp /etc/resolv.conf "$rootfs/etc/resolv.conf"
chroot "$rootfs" /bin/sh -c '
  set -eu
  export PATH=/usr/local/bin:/usr/bin:/bin LANG=C.UTF-8
  node --version
  npm --version
  node -e "require(\"node:sqlite\"); if (process.arch !== \"arm64\") process.exit(1)"
  git --version
  curl --version >/dev/null
  rg --version | head -1
  python3 --version
  test -s /etc/ssl/certs/ca-certificates.crt
  test -d /usr/lib/aarch64-linux-gnu
'
chroot "$rootfs" /bin/sh -c 'rm -rf /var/lib/apt/lists/* /var/cache/apt/* /tmp/* /var/log/* 2>/dev/null || true'

core=$(cd "$rootfs" && du -sk . | cut -f1)
free_kb=$(df -Pk "$out" | awk 'NR==2 {print $4}')
(( free_kb > core * 2 + 102400 )) || { echo 'not enough free space for the image' >&2; exit 1; }

tar --numeric-owner --owner=0 --group=0 --sort=name --mtime='@1700000000' \
  -C "$rootfs" -cf - . | gzip -n > "$stage/ubuntu-arm64.tar.gz"
printf '%s  ubuntu-arm64.tar.gz\n' "$(sha256sum "$stage/ubuntu-arm64.tar.gz" | cut -d ' ' -f1)" > "$stage/ubuntu-arm64.tar.gz.sha256"
mv -- "$stage/ubuntu-arm64.tar.gz" "$stage/ubuntu-arm64.tar.gz.sha256" "$out/"
printf '%s\n' "$out/ubuntu-arm64.tar.gz" "$out/ubuntu-arm64.tar.gz.sha256"
du -h "$out/ubuntu-arm64.tar.gz"
