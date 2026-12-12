// SPDX-License-Identifier: MIT
package dev.orcamobile.app

import java.io.File
import java.io.FileInputStream
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS

/**
 * Installs a real runtime image through the same code path the app uses and
 * checks the result. Run with tests/real-runtime-check.sh ARCHIVE MANIFEST.
 */
fun main(args: Array<String>) {
    require(args.size == 2) { "usage: RealRuntimeCheck ARCHIVE MANIFEST" }
    val archive = File(args[0]).absoluteFile
    val manifest = File(args[1]).absoluteFile
    require(archive.isFile && manifest.isFile) { "missing archive or manifest" }
    val work = Files.createTempDirectory("orca-real-runtime-").toFile()
    val started = System.nanoTime()
    try {
        val rootfs = installRuntime(work, { name ->
            when (name) {
                "runtime/ubuntu-arm64.tar.gz.bin" -> FileInputStream(archive)
                "runtime/ubuntu-arm64.tar.gz.bin.sha256" -> FileInputStream(manifest)
                else -> error("unexpected asset $name")
            }
        }) { path, mode -> Files.setAttribute(path, "unix:mode", mode) }
        val seconds = (System.nanoTime() - started) / 1_000_000_000.0
        val root = rootfs.toPath()
        check(Files.isDirectory(root, NOFOLLOW_LINKS)) { "rootfs is not a directory" }
        val required = listOf(
            "bin/sh", "usr/bin/git", "usr/bin/curl", "usr/bin/python3", "usr/bin/rg",
            "usr/local/bin/node", "usr/local/bin/npm", "etc/ssl/certs/ca-certificates.crt",
        )
        for (path in required) {
            val file = root.resolve(path)
            check(Files.exists(file)) { "missing $path" }
            check(Files.isExecutable(file) || path.startsWith("etc/")) { "not executable: $path" }
        }
        // Relocated absolute symlinks must stay inside the guest root.
        Files.walk(root).use { paths ->
            paths.filter { Files.isSymbolicLink(it) }.forEach { link ->
                val target = Files.readSymbolicLink(link)
                check(!target.isAbsolute) { "absolute symlink left in image: $link -> $target" }
                val resolved = link.parent.resolve(target).normalize()
                check(resolved.startsWith(root)) { "symlink escapes the runtime: $link -> $target" }
            }
        }
        val second = installRuntime(work, { name ->
            when (name) {
                "runtime/ubuntu-arm64.tar.gz.bin" -> FileInputStream(archive)
                "runtime/ubuntu-arm64.tar.gz.bin.sha256" -> FileInputStream(manifest)
                else -> error("unexpected asset $name")
            }
        }) { path, mode -> Files.setAttribute(path, "unix:mode", mode) }
        check(second.canonicalPath == rootfs.canonicalPath) { "second install must reuse the verified version" }
        val node = root.resolve("usr/local/bin/node")
        check(Files.size(node) > 10_000_000) { "node binary looks truncated" }
        println("real runtime installed in %.1fs at %s".format(seconds, rootfs))
        println("entries: ${Files.walk(root).use { it.count() }}")
    } finally {
        Files.walk(work.toPath()).use { paths -> paths.sorted(Comparator.reverseOrder()).forEach(Files::deleteIfExists) }
        work.delete()
    }
}
