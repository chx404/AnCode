#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Installs a real runtime image through RuntimeInstaller and checks the result.
# Usage: tests/real-runtime-check.sh IMAGE_DIR [JVM_JARS]
set -euo pipefail
root=$(realpath -- "$(dirname -- "$0")/..")
image=$(realpath -- "${1:?usage: real-runtime-check.sh IMAGE_DIR [JVM_JARS]}")
jars=${2:-${ORCA_JVM_JARS:-}}
[[ -n $jars && -d $jars ]] || { echo 'set ORCA_JVM_JARS to a dir with commons-compress/io/lang3 and kotlin-stdlib' >&2; exit 2; }
kotlinc=${KOTLINC:-kotlinc}
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
classpath=$(printf '%s:' "$jars"/*.jar)
classpath=${classpath%:}
cat > "$work/Context.kt" <<'EOF'
package android.content
abstract class Context { abstract val filesDir: java.io.File; abstract val assets: AssetManager }
abstract class AssetManager { abstract fun open(name: String): java.io.InputStream }
EOF
cat > "$work/Os.kt" <<'EOF'
package android.system
object Os { fun chmod(path: String, mode: Int) { java.nio.file.Files.setAttribute(java.nio.file.Paths.get(path), "unix:mode", mode) } }
EOF
"$kotlinc" -jvm-target 17 -classpath "$classpath" -nowarn -d "$work/classes" \
  "$work/Context.kt" "$work/Os.kt" \
  "$root/android/app/src/main/kotlin/dev/orcamobile/app/RuntimeInstaller.kt" \
  "$root/tests/RealRuntimeCheck.kt"
java -cp "$work/classes:$classpath" dev.orcamobile.app.RealRuntimeCheckKt \
  "$image/ubuntu-arm64.tar.gz" "$image/ubuntu-arm64.tar.gz.sha256"
