package dev.orcamobile.app

import android.content.Context
import android.system.Os
import org.apache.commons.compress.archivers.tar.TarArchiveEntry
import org.apache.commons.compress.archivers.tar.TarUtils
import org.apache.commons.compress.archivers.zip.ZipEncodingHelper
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.nio.charset.CodingErrorAction
import java.nio.file.FileAlreadyExistsException
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.nio.file.Path
import java.nio.file.Paths
import java.nio.file.StandardCopyOption
import java.nio.file.StandardCopyOption.ATOMIC_MOVE
import java.nio.file.StandardOpenOption.CREATE
import java.nio.file.StandardOpenOption.CREATE_NEW
import java.nio.file.StandardOpenOption.WRITE
import java.security.MessageDigest
import java.util.zip.GZIPInputStream

internal class RuntimeInstaller(private val context: Context) {
    /** Blocking disk I/O: call on a worker thread. */
    fun install(): File = installRuntime(context.filesDir, { context.assets.open(it) }) { path, mode ->
        Os.chmod(path.toString(), mode)
    }
}

// aapt2 strips a trailing ".gz" from assets and stores them uncompressed, so the
// gzip archive ships under a neutral suffix and is streamed through GZIPInputStream.
private const val ARCHIVE = "runtime/ubuntu-arm64.tar.gz.bin"
private const val MANIFEST = "$ARCHIVE.sha256"
private const val STAGE_PREFIX = ".install-"
private const val COMPLETE = ".complete-v1"
private const val MIB = 1024L * 1024
private const val MAX_COMPRESSED = 1024 * MIB
private const val MAX_TAR = 4096 * MIB
private const val MAX_FILE = 1024 * MIB
private const val MAX_HEADERS = 200_000
private const val MAX_OBJECTS = 200_000
private const val MAX_PATH = 4096
private const val MAX_DEPTH = 64
private const val MAX_NAME_BYTES = 32 * MIB
private const val TAR_RECORD = 512
private const val MAX_PAX = 64 * 1024
private const val FS_UNIT = 16 * 1024L
private const val FREE_RESERVE = 64 * MIB
private const val OWNER_RWX = 0x1c0 // 0700
private const val IMPLICIT_DIR_MODE = 0x1ed // 0755
private const val MODE_MASK = 0x3ff // rwxrwxrwx + sticky; no setuid/setgid
private val installMonitor = Any()
private val checksumLine = Regex("([0-9a-fA-F]{64})(?:[ \\t]+\\*?ubuntu-arm64\\.tar\\.gz(?:\\.bin)?)?")
private val hex = "0123456789abcdef"

/** Asset streams are repeatable and immutable (the APK); parameters also allow host-side tests. */
internal fun installRuntime(
    filesDir: File,
    openAsset: (String) -> InputStream,
    chmod: (Path, Int) -> Unit,
): File = synchronized(installMonitor) {
    val digest = openAsset(MANIFEST).use { input ->
        val data = ByteArray(256)
        var size = 0
        while (size < data.size) {
            val n = input.read(data, size, data.size - size)
            if (n == -1) break
            size += n
        }
        checkArchive(size < data.size, "checksum manifest is too long")
        val line = String(data, 0, size, Charsets.US_ASCII).trimEnd('\r', '\n')
        checksumLine.matchEntire(line)?.groupValues?.get(1)?.lowercase()
            ?: throw IOException("Invalid runtime SHA-256 manifest")
    }
    val runtime = filesDir.toPath().resolve("runtime")
    ensureDirectory(runtime)
    FileChannel.open(runtime.resolve(".install.lock"), CREATE, WRITE, NOFOLLOW_LINKS).use { channel ->
        channel.lock().use {
            // An interrupted extraction only leaves a private staging directory.
            Files.newDirectoryStream(runtime, "$STAGE_PREFIX*").use { stages ->
                for (stage in stages) removeStage(stage, chmod)
            }
            val version = runtime.resolve(digest)
            val installed = version.resolve("rootfs")
            if (Files.exists(version, NOFOLLOW_LINKS)) {
                if (Files.isDirectory(version, NOFOLLOW_LINKS) &&
                    Files.isRegularFile(version.resolve(COMPLETE), NOFOLLOW_LINKS) &&
                    Files.isDirectory(installed, NOFOLLOW_LINKS)
                ) return@synchronized installed.toFile()
                throw IOException("Invalid existing runtime version: $digest")
            }

            openAsset(ARCHIVE).use { verifyChecksum(it, digest) }
            preflight(runtime, openAsset)
            val stage = Files.createTempDirectory(runtime, STAGE_PREFIX)
            try {
                val root = Files.createDirectory(stage.resolve("rootfs"))
                unpack(root, openAsset, chmod)
                Files.createFile(stage.resolve(COMPLETE))
                Files.move(stage, version, ATOMIC_MOVE)
            } catch (failure: Exception) {
                try {
                    removeStage(stage, chmod)
                } catch (cleanup: Exception) {
                    failure.addSuppressed(cleanup)
                }
                throw failure
            }
            installed.toFile()
        }
    }
}

private fun verifyChecksum(input: InputStream, expected: String) {
    val sha = MessageDigest.getInstance("SHA-256")
    val buffer = ByteArray(64 * 1024)
    var size = 0L
    while (true) {
        val n = input.read(buffer)
        if (n == -1) break
        size += n
        checkArchive(size <= MAX_COMPRESSED, "compressed size limit exceeded")
        sha.update(buffer, 0, n)
    }
    val actual = buildString(64) {
        for (byte in sha.digest()) {
            val value = byte.toInt() and 0xff
            append(hex[value ushr 4])
            append(hex[value and 0xf])
        }
    }
    checkArchive(actual == expected, "SHA-256 mismatch")
}

private fun preflight(runtime: Path, openAsset: (String) -> InputStream) {
    val space = runtime.toFile().usableSpace
    var required = FREE_RESERVE + 3 * FS_UNIT // staging, rootfs, marker
    var objects = 0
    var fileCount = 0
    var names = 0L
    val directories = HashSet<Path>()
    fun chargeObject(size: Long = 0) {
        objects++
        checkArchive(objects <= MAX_OBJECTS, "filesystem object limit exceeded")
        required += FS_UNIT + ((size + FS_UNIT - 1) / FS_UNIT) * FS_UNIT
        checkArchive(required <= space, "insufficient free space (need at least $required bytes)")
    }
    checkArchive(required <= space, "insufficient free space (need at least $required bytes)")
    walkArchive(openAsset) { entry, _ ->
        names += entry.name.toByteArray(Charsets.UTF_8).size + entry.target.toByteArray(Charsets.UTF_8).size
        checkArchive(names <= MAX_NAME_BYTES, "archive name budget exceeded")
        var directory: Path? = if (entry.kind == Kind.DIRECTORY) entry.path else entry.path.parent
        while (directory != null && directory.nameCount > 0 && directory.toString().isNotEmpty()) {
            if (!directories.add(directory)) break
            chargeObject()
            directory = directory.parent
        }
        when (entry.kind) {
            Kind.FILE -> {
                fileCount++
                chargeObject(entry.size)
            }
            Kind.SYMLINK, Kind.HARDLINK, Kind.SKIP -> chargeObject()
            Kind.DIRECTORY -> Unit
        }
    }
    checkArchive(fileCount > 0, "archive has no regular files")
}

private fun unpack(root: Path, openAsset: (String) -> InputStream, chmod: (Path, Int) -> Unit) {
    val directories = HashMap<Path, Int>()
    val hardlinks = LinkedHashMap<Path, Path>()
    val special = HashSet<Path>()
    walkArchive(openAsset) { entry, payload ->
        val dest = root.resolve(entry.path)
        if (dest != root) {
            var parent = root
            for (part in entry.path) {
                val next = parent.resolve(part)
                if (next == dest) break
                checkArchive(next !in hardlinks && next !in special, "non-directory parent: ${entry.name}")
                ensureDirectory(next)
                directories.putIfAbsent(next, IMPLICIT_DIR_MODE)
                parent = next
            }
        }
        checkArchive(dest !in hardlinks && dest !in special, "duplicate entry: ${entry.name}")
        if (entry.kind != Kind.DIRECTORY) {
            checkArchive(!Files.exists(dest, NOFOLLOW_LINKS), "duplicate entry: ${entry.name}")
        }
        when (entry.kind) {
            Kind.DIRECTORY -> {
                if (dest != root) ensureDirectory(dest)
                directories[dest] = entry.mode
            }
            Kind.FILE -> {
                Files.newOutputStream(dest, CREATE_NEW, WRITE, NOFOLLOW_LINKS).use(payload::copyTo)
                chmod(dest, entry.mode)
            }
            Kind.SYMLINK -> Files.createSymbolicLink(dest, relocatedTarget(entry.path, entry.target))
            Kind.HARDLINK -> hardlinks[dest] = root.resolve(memberPath(entry.target, false))
            Kind.SKIP -> special.add(dest) // device nodes / FIFOs are never recreated
        }
    }

    while (hardlinks.isNotEmpty()) {
        val chain = LinkedHashSet<Path>()
        var target = hardlinks.entries.first().key
        while (true) {
            val next = hardlinks[target] ?: break
            checkArchive(chain.add(target), "cyclic hard link")
            target = next
        }
        // Validate every ancestor before using a no-follow check on the final inode.
        var parent = target.parent
        val ancestors = ArrayList<Path>()
        while (parent != root) {
            checkArchive(parent != null && parent.startsWith(root), "hard-link target outside rootfs")
            val directory = parent ?: throw IOException("Invalid hard-link parent")
            ancestors.add(directory)
            parent = directory.parent
        }
        for (dir in ancestors.asReversed()) {
            checkArchive(Files.isDirectory(dir, NOFOLLOW_LINKS), "hard-link target has a non-directory parent")
        }
        checkArchive(Files.isRegularFile(target, NOFOLLOW_LINKS), "hard-link target is not a regular file")
        for (dest in chain) {
            // mode is shared with the target inode, not taken from the link header
            linkOrCopy(target, dest)
            hardlinks.remove(dest)
        }
    }
    directories.putIfAbsent(root, IMPLICIT_DIR_MODE)
    for ((path, mode) in directories.entries.sortedByDescending { it.key.nameCount }) chmod(path, mode)
}

/**
 * Android app storage can refuse hard links (SELinux or a filesystem without
 * them), which surfaced as `path -> path` FileSystemExceptions on device. Fall
 * back to a copy so the tree still materialises; only deduplication is lost.
 */
internal fun linkOrCopy(target: Path, dest: Path) {
    try {
        Files.createLink(dest, target)
    } catch (error: java.nio.file.FileSystemException) {
        Files.copy(target, dest, StandardCopyOption.COPY_ATTRIBUTES, NOFOLLOW_LINKS)
    }
}

private fun ensureDirectory(path: Path) {
    if (!Files.exists(path, NOFOLLOW_LINKS)) Files.createDirectory(path)
    checkArchive(Files.isDirectory(path, NOFOLLOW_LINKS), "non-directory or symlink: ${path.fileName}")
}

private fun removeStage(path: Path, chmod: (Path, Int) -> Unit) {
    if (Files.isDirectory(path, NOFOLLOW_LINKS)) {
        // Archived directory modes may already have been applied before a failure.
        chmod(path, OWNER_RWX)
        Files.newDirectoryStream(path).use { children ->
            for (child in children) removeStage(child, chmod)
        }
    }
    Files.deleteIfExists(path)
}

private fun memberPath(name: String, allowRoot: Boolean): Path {
    checkArchive(!name.startsWith('/') && name.isNotEmpty(), "absolute or empty archive path: $name")
    val parts = pathParts(name).filter { it.isNotEmpty() && it != "." }
    checkArchive(parts.none { it == ".." }, "archive path traverses its parent: $name")
    checkArchive(parts.isNotEmpty() || allowRoot, "non-directory archive root entry")
    return Paths.get(parts.joinToString("/"))
}

private fun pathParts(name: String): List<String> {
    checkArchive(name.length <= MAX_PATH && name.toByteArray(Charsets.UTF_8).size <= MAX_PATH &&
        '\u0000' !in name && '\\' !in name, "invalid or oversized archive path")
    val parts = name.split('/')
    checkArchive(parts.size <= MAX_DEPTH && parts.all { it.toByteArray(Charsets.UTF_8).size <= 255 },
        "archive path is too deep or has an oversized component")
    return parts
}

private fun relocatedTarget(link: Path, name: String): Path {
    checkArchive(name.isNotEmpty(), "empty symlink target")
    val parent = link.parent ?: Paths.get("")
    val destination = ArrayList<String>()
    if (!name.startsWith('/') && parent.toString().isNotEmpty()) {
        for (part in parent) destination.add(part.toString())
    }
    // Interior '..' after a named component could be interpreted through a symlink,
    // so reject it instead of either changing its meaning or keeping an escape gadget.
    var named = false
    for (part in pathParts(name)) {
        when (part) {
            "", "." -> Unit
            ".." -> {
                checkArchive(!named && destination.isNotEmpty(), "unsafe symlink target: $name")
                destination.removeAt(destination.lastIndex)
            }
            else -> {
                named = true
                destination.add(part)
            }
        }
    }
    val relative = parent.relativize(Paths.get(destination.joinToString("/")))
    return if (relative.toString().isEmpty()) Paths.get(".") else relative
}

private enum class Kind { FILE, DIRECTORY, SYMLINK, HARDLINK, SKIP }

private data class Member(
    val name: String,
    val path: Path,
    val target: String,
    val size: Long,
    val mode: Int,
    val kind: Kind,
)

/**
 * Commons decodes the tar headers; explicit framing bounds PAX/GNU metadata before
 * allocating and admits only the record types and PAX overrides we can safely restore.
 */
private fun walkArchive(openAsset: (String) -> InputStream, visit: (Member, TarPayload) -> Unit) {
    openAsset(ARCHIVE).use { raw ->
        GZIPInputStream(raw, 64 * 1024).use { gzip ->
            val reader = TarReader(gzip)
            val record = ByteArray(TAR_RECORD)
            val encoding = ZipEncodingHelper.getZipEncoding("UTF-8")
            var headers = 0
            var extensions = 0
            var longName: String? = null
            var longTarget: String? = null
            while (true) {
                reader.readFully(record)
                if (record.all { it == 0.toByte() }) {
                    checkArchive(extensions == 0, "orphaned tar metadata")
                    reader.readFully(record)
                    checkArchive(record.all { it == 0.toByte() }, "missing second tar end record")
                    reader.finish()
                    break
                }
                checkArchive(++headers <= MAX_HEADERS, "tar header limit exceeded")
                checkArchive(TarUtils.verifyCheckSum(record), "bad tar header checksum")
                val header = try {
                    TarArchiveEntry(record, encoding)
                } catch (error: IllegalArgumentException) {
                    throw IOException("Invalid runtime tar header", error)
                }
                val size = header.size
                checkArchive(size in 0..MAX_FILE, "invalid tar member size")
                val flag = header.linkFlag.toInt().toChar()
                when (flag) {
                    'x', 'X', 'L', 'K' -> {
                        checkArchive(++extensions <= 3, "too many extended headers per tar member")
                        checkArchive(size in 1..MAX_PAX.toLong(), "invalid tar metadata size")
                        val metadata = ByteArray(size.toInt())
                        reader.readFully(metadata)
                        when (flag) {
                            'x', 'X' -> readPax(metadata) { key, value ->
                                when (key) {
                                    "path" -> {
                                        checkArchive(longName == null, "duplicate extended tar path")
                                        longName = value
                                    }
                                    "linkpath" -> {
                                        checkArchive(longTarget == null, "duplicate extended tar link path")
                                        longTarget = value
                                    }
                                }
                            }
                            'L' -> {
                                checkArchive(longName == null, "duplicate GNU long name")
                                longName = decodeUtf8(metadata, 0, metadata.indexOf(0.toByte()).let {
                                    if (it < 0) metadata.size else it
                                })
                            }
                            'K' -> {
                                checkArchive(longTarget == null, "duplicate GNU long link")
                                longTarget = decodeUtf8(metadata, 0, metadata.indexOf(0.toByte()).let {
                                    if (it < 0) metadata.size else it
                                })
                            }
                        }
                    }
                    else -> {
                        val name = longName ?: header.name
                        val target = longTarget ?: header.linkName
                        val kind = when (flag) {
                            '\u0000' -> if (name.endsWith('/')) Kind.DIRECTORY else Kind.FILE
                            '0', '7' -> Kind.FILE
                            '5' -> Kind.DIRECTORY
                            '2' -> Kind.SYMLINK
                            '1' -> Kind.HARDLINK
                            '3', '4', '6' -> Kind.SKIP
                            else -> throw IOException("Unsupported runtime tar type: ${flag.code}")
                        }
                        checkArchive(kind == Kind.FILE || size == 0L, "data on a non-file tar member")
                        checkArchive(header.mode in 0..0xfff, "invalid tar member mode")
                        checkArchive(longTarget == null || kind == Kind.SYMLINK || kind == Kind.HARDLINK,
                            "extended tar link path on a non-link")
                        val path = memberPath(name, kind == Kind.DIRECTORY)
                        val payload = TarPayload(reader, size)
                        visit(Member(name, path, target, size, header.mode and MODE_MASK, kind), payload)
                        payload.copyTo(null)
                        extensions = 0
                        longName = null
                        longTarget = null
                    }
                }
                reader.transfer((TAR_RECORD - size % TAR_RECORD) % TAR_RECORD, null)
            }
        }
    }
}

private fun readPax(data: ByteArray, pathField: (String, String) -> Unit) {
    var start = 0
    while (start < data.size) {
        var cursor = start
        var length = 0
        while (cursor < data.size && data[cursor] in '0'.code.toByte()..'9'.code.toByte()) {
            length = length * 10 + (data[cursor++].toInt() - '0'.code)
            checkArchive(length <= data.size - start, "oversized PAX record")
        }
        val end = start + length
        checkArchive(cursor > start && cursor + 2 < end && data[cursor++] == ' '.code.toByte() &&
            data[end - 1] == '\n'.code.toByte(), "malformed PAX record")
        val keyStart = cursor
        while (cursor < end - 1 && data[cursor] != '='.code.toByte()) cursor++
        checkArchive(cursor > keyStart && cursor < end - 1, "malformed PAX key")
        val key = decodeUtf8(data, keyStart, cursor - keyStart)
        checkArchive(key != "size" && !key.startsWith("GNU.sparse") &&
            key != "SCHILY.realsize" && key != "SCHILY.filetype", "unsupported structural PAX key: $key")
        if (key == "path" || key == "linkpath") {
            pathField(key, decodeUtf8(data, cursor + 1, end - cursor - 2))
        }
        start = end
    }
}

private fun decodeUtf8(bytes: ByteArray, offset: Int, size: Int): String = Charsets.UTF_8.newDecoder()
    .onMalformedInput(CodingErrorAction.REPORT)
    .onUnmappableCharacter(CodingErrorAction.REPORT)
    .decode(ByteBuffer.wrap(bytes, offset, size)).toString()

private class TarPayload(private val reader: TarReader, private var remaining: Long) {
    fun copyTo(output: OutputStream?) {
        reader.transfer(remaining, output)
        remaining = 0
    }
}

private class TarReader(private val input: InputStream) {
    private val buffer = ByteArray(64 * 1024)
    private var bytes = 0L

    fun readFully(data: ByteArray, length: Int = data.size) {
        charge(length)
        var offset = 0
        while (offset < length) {
            val n = input.read(data, offset, length - offset)
            checkArchive(n > 0, "truncated tar stream")
            offset += n
        }
    }

    fun transfer(length: Long, output: OutputStream?) {
        checkArchive(length <= MAX_TAR - bytes, "uncompressed tar size limit exceeded")
        var left = length
        while (left > 0) {
            val n = minOf(left, buffer.size.toLong()).toInt()
            readFully(buffer, n)
            output?.write(buffer, 0, n)
            left -= n
        }
    }

    fun finish() {
        // Drain gzip through its trailer (CRC), allowing only tar block padding.
        while (true) {
            val n = input.read(buffer)
            if (n == -1) break
            charge(n)
            for (i in 0 until n) checkArchive(buffer[i] == 0.toByte(), "nonzero data after tar end")
        }
    }

    private fun charge(size: Int) {
        bytes += size
        checkArchive(bytes <= MAX_TAR, "uncompressed tar size limit exceeded")
    }
}

private fun checkArchive(condition: Boolean, message: String) {
    if (!condition) throw IOException("Invalid runtime archive: $message")
}
