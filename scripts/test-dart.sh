#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Host verification for the pure-Dart client core. Needs a Dart SDK (arm64 or x64).
set -euo pipefail
root=$(realpath -- "$(dirname -- "$0")/..")
dart=${DART_SDK:+$DART_SDK/bin/dart}
dart=${dart:-$(command -v dart || true)}
[[ -x $dart ]] || { echo "set DART_SDK to a Dart SDK" >&2; exit 2; }
cd -- "$root"
"$dart" analyze lib/core test/dart

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
# The app package depends on the Flutter SDK, so a plain `dart run` would try to
# resolve it. The core and its test only use dart: libraries, so compile them
# with an empty package config instead.
printf '{"configVersion":2,"packages":[]}' > "$work/packages.json"
for suite in client_test workspace_test; do
  "$dart" compile exe --packages="$work/packages.json" "test/dart/$suite.dart" -o "$work/$suite" >/dev/null
  "$work/$suite"
done
