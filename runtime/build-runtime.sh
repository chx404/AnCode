#!/usr/bin/env bash
# Build an ARM64 rootfs on a Docker host, not on the Android device.
set -euo pipefail
if [[ $# != 3 ]]; then
  echo "Usage: $0 NODE_V24_LINUX_ARM64_TAR_XZ TRUSTED_SHA256 OUTPUT_DIR" >&2
  echo "       $0 --from-image LOCAL_PREBUILT_IMAGE OUTPUT_DIR" >&2
  exit 2
fi
mkdir -p -- "$3"
out=$(realpath "$3")
base=${ORCA_UBUNTU_IMAGE:-ubuntu:24.04}
ctx=$(mktemp -d)
image="orca-runtime-build:$(basename "$ctx" | tr '[:upper:]' '[:lower:]')"
remove_image=true
if [[ $1 == --from-image ]]; then
  image=$2
  remove_image=false
fi
cid=''
artifact=''
manifest=''
cleanup() {
  [[ -z $cid ]] || docker rm "$cid" >/dev/null 2>&1 || :
  if $remove_image; then docker image rm "$image" >/dev/null 2>&1 || :; fi
  [[ -z $artifact ]] || rm -f -- "$artifact"
  [[ -z $manifest ]] || rm -f -- "$manifest"
  rm -rf -- "$ctx"
}
trap cleanup EXIT
if $remove_image; then
node_archive=$(realpath "$1")
node_sha=${2,,}
[[ $node_sha =~ ^[0-9a-f]{64}$ ]] || { echo 'Invalid Node SHA256' >&2; exit 2; }
cp -- "$node_archive" "$ctx/node.tar.xz"
printf '%s  %s\n' "$node_sha" "$ctx/node.tar.xz" | sha256sum --check --status
cat > "$ctx/Dockerfile" <<'DOCKER'
ARG BASE
FROM ${BASE} AS toolchain
COPY node.tar.xz /tmp/node.tar.xz
RUN set -eu; apt-get update; apt-get install -y --no-install-recommends xz-utils; \
    mkdir /node; tar -xJf /tmp/node.tar.xz --strip-components=1 -C /node; \
    /node/bin/node -e 'if(process.arch !== "arm64" || !process.version.startsWith("v24.")) process.exit(1)'
FROM ${BASE}
RUN set -eu; apt-get update; DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    bash git curl ca-certificates ripgrep python3 libstdc++6; \
    rm -rf /var/lib/apt/lists/*
COPY --from=toolchain /node/ /usr/local/
RUN set -eu; mkdir -p /orca /engine; git --version; curl --version; rg --version; python3 --version; \
    node --version; npm --version; node -e 'require("node:sqlite")'
DOCKER
docker build --platform linux/arm64 --build-arg "BASE=$base" -t "$image" "$ctx"
fi
[[ $(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$image") == linux/arm64 ]] || { echo 'Expected local linux/arm64 image' >&2; exit 2; }
cid=$(docker create --pull=never --platform linux/arm64 "$image")
artifact=$(mktemp "$out/.runtime.XXXXXX")
manifest=$(mktemp "$out/.checksum.XXXXXX")
docker export "$cid" | gzip -n > "$artifact"
name=ubuntu-arm64.tar.gz
printf '%s  %s\n' "$(sha256sum "$artifact" | cut -d ' ' -f1)" "$name" > "$manifest"
mv -- "$artifact" "$out/$name"
mv -- "$manifest" "$out/$name.sha256"
printf '%s\n' "$out/$name" "$out/$name.sha256"
