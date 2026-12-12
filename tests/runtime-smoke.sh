#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Boots the headless daemon inside a real runtime rootfs (chroot instead of
# PRoot) and exercises Git worktrees through its HTTP API. This is the closest
# host-side proof that the image, Node and the engine fit together.
# Usage: tests/runtime-smoke.sh ROOTFS_DIR
set -euo pipefail
root=$(realpath -- "$(dirname -- "$0")/..")
rootfs=$(realpath -- "${1:?usage: runtime-smoke.sh ROOTFS_DIR}")
[[ -d $rootfs/usr ]] || { echo 'not a rootfs' >&2; exit 2; }
[[ $EUID == 0 ]] || { echo 'chroot needs root' >&2; exit 2; }

rm -rf "$rootfs/engine" "$rootfs/orca"
mkdir -p "$rootfs/engine" "$rootfs/orca/state" "$rootfs/orca/home" "$rootfs/orca/tmp"
cp "$root"/daemon/*.ts "$rootfs/engine/"
printf '{"type":"module"}\n' > "$rootfs/engine/package.json"

# Toolchain inside the image. Git is exercised through the daemon only when
# ORCA_SMOKE_GIT=1: inside this host's PRoot, chroot+git can spin forever, which
# is an emulation artifact and not a property of the image.
chroot "$rootfs" /usr/bin/env -i PATH=/usr/local/bin:/usr/bin:/bin HOME=/orca/home LANG=C.UTF-8 /bin/sh -c '
  set -eu
  node --version
  node -e "require(\"node:sqlite\")" 2>/dev/null
  git --version
  rg --version | head -1
  python3 --version
  test -s /etc/ssl/certs/ca-certificates.crt
'
if [[ ${ORCA_SMOKE_GIT:-0} == 1 ]]; then
  chroot "$rootfs" /bin/sh -c '
    set -eu
    mkdir -p /orca/repositories/demo && cd /orca/repositories/demo
    git init -q -b main .
    git config user.email smoke@example.invalid; git config user.name Smoke
    echo one > readme.txt; git add readme.txt; git commit -qm init
  '
fi
log=$(mktemp)
trap 'rm -f -- "$log"; kill "${pid:-}" 2>/dev/null || true' EXIT
chroot "$rootfs" /usr/bin/env -i PATH=/usr/local/bin:/usr/bin:/bin HOME=/orca/home \
  ORCA_HOME=/orca/state TERM=dumb /usr/local/bin/node /engine/main.ts >"$log" 2>&1 &
pid=$!
line=''
for _ in $(seq 1 200); do
  line=$(grep -m1 '^{"version":1,' "$log" 2>/dev/null || true)
  [[ -n $line ]] && break
  sleep 0.1
done
[[ $line == '{"version":1,'* ]] || { echo "daemon did not report an endpoint: $line" >&2; tail -5 "$log" >&2; exit 1; }
port=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["port"])' "$line")
token=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["token"])' "$line")

python3 - "$port" "$token" <<'PY'
import json, sys, urllib.request
port, token = int(sys.argv[1]), sys.argv[2]
base = f'http://127.0.0.1:{port}/v1'

def call(path, method='GET', body=None):
    request = urllib.request.Request(base + path, method=method,
        data=json.dumps(body).encode() if body is not None else None,
        headers={'Authorization': f'Bearer {token}', **({'Content-Type': 'application/json'} if body else {})})
    try:
        with urllib.request.urlopen(request, timeout=20) as response:
            return response.status, json.loads(response.read() or b'null')
    except urllib.error.HTTPError as error:
        return error.code, json.loads(error.read() or b'null')

status, health = call('/health')
assert status == 200 and health['version'] == 1, (status, health)
import os
if os.environ.get('ORCA_SMOKE_GIT') == '1':
    status, task = call('/tasks', 'POST', {'id': 'smoke', 'repo': '/orca/repositories/demo', 'base': 'main'})
    assert status == 201, (status, task)
    assert task['branch'] == 'orca/smoke'
    status, diff = call('/tasks/smoke/diff')
    assert status == 200 and diff['files'] == [] and diff['untracked'] == [], diff
    status, review = call('/tasks/smoke/review', 'POST', {'revision': diff['revision'], 'file': 0, 'hunk': 0, 'line': 0, 'text': 'x'})
    assert status == 404, status
    status, listing = call('/tasks')
    assert status == 200 and [t['id'] for t in listing] == ['smoke']
    print('runtime smoke: daemon, git worktree and API are healthy')
else:
    status, catalog = call('/adapters')
    assert status == 200 and len(catalog['adapters']) == 4, (status, catalog)
    print('runtime smoke: image toolchain and headless daemon are healthy')
PY
kill "$pid" 2>/dev/null || true
wait "$pid" 2>/dev/null || true
