#!/usr/bin/env bash
# Linux/JDK host regression runner, independent of the Android Gradle project.
# ORCA_JVM_JARS points to a directory containing Kotlin compiler-embeddable 2.1.21
# and its runtime dependencies, Commons Compress 1.28.0 and its runtime dependencies.
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
: "${ORCA_JVM_JARS:?provide Commons Compress, Commons IO and Kotlin stdlib jars}"
jars=$(realpath -- "$ORCA_JVM_JARS")
java_bin="${JAVA_HOME:+$JAVA_HOME/bin/}java"
kcompile=("${ORCA_KOTLINC:-kotlinc}")
classpath=$(printf '%s:' "$jars"/*.jar)
classpath=${classpath%:}
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cat > "$work/Context.kt" <<'EOF'
package android.content
abstract class Context {
    abstract val filesDir: java.io.File
    abstract val assets: AssetManager
}
abstract class AssetManager {
    abstract fun open(name: String): java.io.InputStream
}
EOF
cat > "$work/Os.kt" <<'EOF'
package android.system
object Os {
    fun chmod(path: String, mode: Int) {
        java.nio.file.Files.setAttribute(java.nio.file.Paths.get(path), "unix:mode", mode)
    }
}
EOF
"${kcompile[@]}" -no-reflect -jvm-target 1.8 -classpath "$classpath" -d "$work/classes" \
    "$work/Context.kt" "$work/Os.kt" \
    android/app/src/main/kotlin/dev/orcamobile/app/RuntimeInstaller.kt \
    tests/RuntimeInstallerHostTest.kt
"$java_bin" -cp "$work/classes:$classpath" dev.orcamobile.app.RuntimeInstallerHostTestKt
