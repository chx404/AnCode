package dev.orcamobile.app

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.nio.file.Path
import java.security.MessageDigest
import java.util.concurrent.Executors
import java.util.zip.GZIPOutputStream

private const val ARCHIVE_PATH = "runtime/ubuntu-arm64.tar.gz.bin"
private const val SUM_PATH = "$ARCHIVE_PATH.sha256"

private fun digest(bytes: ByteArray): String = MessageDigest.getInstance("SHA-256").digest(bytes)
    .joinToString("") { "%02x".format(it) }

private fun install(
    dir: File,
    archive: ByteArray,
    manifest: String = "${digest(archive)}  ubuntu-arm64.tar.gz\n",
    chmod: (Path, Int) -> Unit = { path, mode -> Files.setAttribute(path, "unix:mode", mode) },
): File = installRuntime(dir, { name ->
    ByteArrayInputStream(when (name) {
        ARCHIVE_PATH -> archive
        SUM_PATH -> manifest.toByteArray()
        else -> error("Unexpected asset: $name")
    })
}, chmod)

private fun fixture(block: (File) -> Unit) {
    val tmp = Files.createTempDirectory("orca-installer-test-")
    try {
        block(tmp.toFile())
    } finally {
        Files.walk(tmp).use { paths -> paths.sorted(Comparator.reverseOrder()).forEach(Files::deleteIfExists) }
    }
}

private class Tar {
    private val bytes = ByteArrayOutputStream()

    fun add(name: String, type: Char = '0', data: String = "", link: String = "", mode: Int = 0x1ed) =
        raw(name, type, data.toByteArray(), link, mode)

    fun raw(
        name: String,
        type: Char,
        data: ByteArray,
        link: String = "",
        mode: Int = 0x1ed,
        declared: Long = data.size.toLong(),
        corruptChecksum: Boolean = false,
    ) {
        val header = ByteArray(512)
        fun text(offset: Int, size: Int, value: String) {
            val encoded = value.toByteArray()
            check(encoded.size <= size)
            encoded.copyInto(header, offset)
        }
        fun octal(offset: Int, width: Int, number: Long) = text(offset, width, number.toString(8).padStart(width - 1, '0'))
        text(0, 100, name)
        octal(100, 8, mode.toLong())
        octal(108, 8, 0)
        octal(116, 8, 0)
        octal(124, 12, declared)
        octal(136, 12, 0)
        text(148, 8, "        ")
        header[156] = type.code.toByte()
        text(157, 100, link)
        text(257, 6, "ustar\u0000")
        text(263, 2, "00")
        if (type == '3' || type == '4') {
            octal(329, 8, 1)
            octal(337, 8, 3)
        }
        val checksum = header.sumOf { it.toInt() and 0xff } + if (corruptChecksum) 1 else 0
        text(148, 8, checksum.toString(8).padStart(6, '0') + "\u0000 ")
        bytes.write(header)
        bytes.write(data)
        bytes.write(ByteArray((512 - data.size % 512) % 512))
    }

    fun gzip(terminators: Int = 2, trailing: ByteArray = byteArrayOf()): ByteArray {
        val output = ByteArrayOutputStream()
        GZIPOutputStream(output).use { zipped ->
            bytes.writeTo(zipped)
            zipped.write(ByteArray(terminators * 512))
            zipped.write(trailing)
        }
        return output.toByteArray()
    }
}

private fun pax(key: String, value: String): String {
    val body = " $key=$value\n"
    var length = body.toByteArray().size + 1
    while (length != body.toByteArray().size + length.toString().length) {
        length = body.toByteArray().size + length.toString().length
    }
    return "$length$body"
}

private fun badArchive(archive: ByteArray, expected: String? = null, manifest: String? = null) = fixture { dir ->
    val failure = try {
        if (manifest == null) install(dir, archive) else install(dir, archive, manifest)
        error("accepted malformed archive")
    } catch (error: IOException) {
        error
    }
    if (expected != null) check(failure.message?.contains(expected) == true) { "Unexpected failure: $failure" }
    val leftovers = dir.resolve("runtime").list().orEmpty()
    check(leftovers.all { it == ".install.lock" }) { "Leftover staged/published files: ${leftovers.toList()}" }
}

private fun ordinaryArchive() = Tar().apply { add("bin/bash", data = "bash") }.gzip()

private fun testInstallAndReuse() = fixture { dir ->
    val longName = "usr/lib/${"a".repeat(120)}"
    val gnuName = "usr/share/${"b".repeat(120)}"
    val archive = Tar().apply {
        add("./", '5', mode = 0x1e8) // 0750
        add("bin", '2', link = "usr/bin")
        add("usr/bin/sh", '2', link = "/usr/bin/bash")
        add("usr/bin/copy", '1', link = "usr/bin/late", mode = 0)
        add("usr/bin/late", '1', link = "./usr/bin/bash", mode = 0)
        add("usr/bin/bash", data = "something executable", mode = 0x9ed) // setuid is stripped
        add("usr/bin/root", '2', link = "/")
        add("usr/bin/tree", '2', link = "../../usr")
        add("PaxHeaders/0", 'x', pax("path", longName) + pax("SCHILY.xattr.user.example", "ignored"))
        add("abbreviated", data = "pax")
        add("PaxHeaders/0", 'x', pax("linkpath", "/$longName"))
        add("short-link", '2', link = "abbrev")
        add("././@LongLink", 'L', "$gnuName\u0000")
        add("gnu", data = "gnu")
        add("././@LongLink", 'K', "/$gnuName\u0000")
        add("gnu-link", '2', link = "abbrev")
        add("tmp/", '5', mode = 0x3ff) // 01777
        add("dev/null", '3')
        add("dev/block", '4')
        add("run/example", '6')
    }.gzip(trailing = ByteArray(1024))
    val root = install(dir, archive).toPath()
    check(root == dir.toPath().resolve("runtime/${digest(archive)}/rootfs"))
    check(Files.readSymbolicLink(root.resolve("usr/bin/sh")).toString() == "bash")
    check(Files.readSymbolicLink(root.resolve("usr/bin/root")).toString() == "../..")
    check(Files.readSymbolicLink(root.resolve("usr/bin/tree")).toString() == "..")
    check(root.resolve("bin/sh").toFile().readText() == "something executable")
    check(root.resolve("short-link").toFile().readText() == "pax")
    check(root.resolve("gnu-link").toFile().readText() == "gnu")
    for (name in listOf("usr/bin/copy", "usr/bin/late")) {
        check(Files.isSameFile(root.resolve("usr/bin/bash"), root.resolve(name)))
    }
    for (name in listOf("dev/null", "dev/block", "run/example")) {
        check(!Files.exists(root.resolve(name), NOFOLLOW_LINKS))
    }
    fun mode(path: Path) = Files.getAttribute(path, "unix:mode", NOFOLLOW_LINKS) as Int and 0xfff
    check(mode(root) == 0x1e8)
    check(mode(root.resolve("tmp")) == 0x3ff)
    check(mode(root.resolve("usr/bin/bash")) == 0x1ed)
    val stale = root.parent.parent.resolve(".install-crash")
    Files.createDirectory(stale)
    Files.createSymbolicLink(stale.resolve("outside"), root)
    check(install(dir, archive).toPath() == root)
    check(!Files.exists(stale, NOFOLLOW_LINKS))
    check(install(dir, ordinaryArchive()).toPath() != root)
    check(Files.exists(root.resolve("usr/bin/bash")))
}

private fun testMaliciousPaths() {
    for (name in listOf("../escaped", "dir/../../escaped", "/tmp/absolute")) {
        badArchive(Tar().apply { add(name, data = "no") }.gzip())
    }
    badArchive(Tar().apply {
        add("PaxHeaders/0", 'x', pax("path", "/tmp/pax-absolute"))
        add("abbreviated", data = "no")
    }.gzip())
    badArchive(Tar().apply {
        add("././@LongLink", 'L', "/tmp/gnu-absolute\u0000")
        add("abbreviated", data = "no")
    }.gzip())
    badArchive(Tar().apply {
        add("redirect", '2', link = "regular")
        add("redirect/pwn", data = "no")
        add("regular/pwn", data = "would overwrite")
    }.gzip(), "symlink")
    badArchive(Tar().apply {
        add("regular", data = "yes")
        add("a/b", '2', link = "../../escaped")
    }.gzip(), "unsafe symlink")
    badArchive(Tar().apply {
        add("regular", data = "yes")
        add("root", '2', link = ".")
        add("escape", '2', link = "root/../escaped")
    }.gzip(), "unsafe symlink")
}

private fun testHardLinks() {
    val cases = listOf("../target", "/target", "missing", "dir", "sym", "symdir/file", "dev/node")
    for (target in cases) {
        badArchive(Tar().apply {
            add("dir/file", data = "data")
            add("sym", '2', link = "dir/file")
            add("symdir", '2', link = "dir")
            add("dev/node", '3')
            add("hard", '1', link = target)
        }.gzip())
    }
    badArchive(Tar().apply {
        add("file", data = "data")
        add("a", '1', link = "b")
        add("b", '1', link = "a")
    }.gzip(), "cyclic")
    badArchive(Tar().apply {
        add("file", data = "data")
        add("hard", '1', link = "file")
        add("hard/child", data = "data")
    }.gzip(), "non-directory parent")
}

private fun testCorruptAndUnsupportedArchives() {
    val archive = ordinaryArchive()
    badArchive(archive, "SHA-256 mismatch", "0".repeat(64))
    badArchive(archive, "manifest", "${digest(archive)}  unexpected-name\n")
    badArchive(archive.copyOf(archive.size - 1))
    badArchive(archive.clone().also { it[it.lastIndex - 7] = (it[it.lastIndex - 7].toInt() xor 1).toByte() })
    badArchive(Tar().apply { add("file", data = "data") }.gzip(terminators = 1), "truncated")
    badArchive(Tar().apply { add("file", data = "data") }.gzip(trailing = byteArrayOf(1)), "nonzero data")
    badArchive(Tar().apply { raw("file", '0', byteArrayOf(1), corruptChecksum = true) }.gzip(), "checksum")
    badArchive(Tar().apply { raw("file", '0', byteArrayOf(), declared = 1024L * 1024 * 1024 + 1) }.gzip(), "member size")
    badArchive(Tar().apply { raw("PaxHeaders/0", 'x', byteArrayOf(), declared = 65_537) }.gzip(), "metadata size")
    badArchive(Tar().apply { add("PaxHeaders/0", 'x', "99999999999999999999 path=foo\n") }.gzip(), "oversized PAX")
    badArchive(Tar().apply { add("PaxHeaders/0", 'x', pax("size", "4")); add("file", data = "data") }.gzip(), "structural PAX")
    badArchive(Tar().apply { add("file", 'S') }.gzip(), "Unsupported runtime tar type")
}

private fun testFailureRollbackAndConcurrency() = fixture { dir ->
    val archive = ordinaryArchive()
    try {
        install(dir, archive, chmod = { path, mode ->
            if (path.fileName.toString() == "rootfs" && mode != 0x1c0) throw IOException("injected chmod")
            Files.setAttribute(path, "unix:mode", mode)
        })
        error("Injected failure did not happen")
    } catch (error: IOException) {
        check(error.message == "injected chmod")
    }
    check(dir.resolve("runtime").list().orEmpty().toList() == listOf(".install.lock"))
    val pool = Executors.newFixedThreadPool(4)
    try {
        val runs = (1..8).map { pool.submit<File> { install(dir, archive) } }
        val roots = runs.map { it.get() }.toSet()
        check(roots.size == 1 && roots.single().resolve("bin/bash").readText() == "bash")
    } finally {
        pool.shutdownNow()
    }
}

fun main() {
    testInstallAndReuse()
    testMaliciousPaths()
    testHardLinks()
    testCorruptAndUnsupportedArchives()
    testFailureRollbackAndConcurrency()
    println("RuntimeInstaller: 5 host regression groups passed")
}
