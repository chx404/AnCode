#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Host-side JVM verification: PTY bridge (Kotlin <-> real C broker) and PRoot argv builder.
set -euo pipefail
root=$(realpath -- "$(dirname -- "$0")/../..")
classes="$root/android/app/src/main/kotlin/dev/orcamobile/app"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
"${CC:-cc}" -std=c17 -Wall -Wextra -Werror -O2 "$root/android/native/pty_broker.c" -o "$tmp/broker"
kotlinc=${KOTLINC:-kotlinc}

"$kotlinc" -jvm-target 17 "$classes/LaunchFailure.kt" "$classes/PtySession.kt" \
  "$root/tests/PtySessionSmoke.kt" -include-runtime -d "$tmp/pty.jar"
java -jar "$tmp/pty.jar" "$tmp/broker"

"$kotlinc" -jvm-target 17 "$classes/GuestCommand.kt" \
  "$root/tests/GuestCommandTest.kt" -include-runtime -d "$tmp/guest.jar"
java -jar "$tmp/guest.jar"
