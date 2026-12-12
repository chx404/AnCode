// SPDX-License-Identifier: MIT
package dev.orcamobile.app

import android.content.Context
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import kotlin.concurrent.thread

internal class Endpoint(val port: Int, val token: String)

internal class EngineRuntime(private val context: Context) : AutoCloseable {
    private val native = File(context.applicationInfo.nativeLibraryDir)
    private val data = File(context.filesDir, "data")
    private val engine = File(context.filesDir, "engine")
    private val active = AtomicReference<Process?>(null)
    private val closed = AtomicBoolean(false)
    private lateinit var rootfs: File

    private fun executable(name: String): File = File(native, name).also {
        if (!it.isFile || !it.canExecute()) throw LaunchFailure("missing_native_$name")
    }

    private fun File.ensureDir() {
        if ((!isDirectory && !mkdirs()) || !isDirectory) throw LaunchFailure("runtime_directory_unavailable")
    }

    private fun stageEngine() {
        engine.ensureDir()
        val sources = context.assets.list("engine").orEmpty().filter { it.matches(Regex("^[a-z][a-z0-9_-]*\\.ts$")) }
        if ("main.ts" !in sources) throw LaunchFailure("missing_engine_assets")
        for (name in sources) {
            val destination = android.util.AtomicFile(File(engine, name))
            val stream = destination.startWrite()
            try {
                context.assets.open("engine/$name").use { it.copyTo(stream) }
                destination.finishWrite(stream)
            } catch (error: Exception) {
                destination.failWrite(stream)
                throw error
            }
        }
        File(engine, "package.json").writeText("{\"type\":\"module\"}\n")
    }

    fun boot(): Endpoint {
        executable("libproot.so")
        executable("liborca_pty.so")
        rootfs = try {
            RuntimeInstaller(context).install()
        } catch (error: Exception) {
            // Surface the real reason: the UI shows the code, and the suffix tells us
            // exactly which check failed without needing adb.
            val detail = (error.message ?: error.javaClass.simpleName).replace('\n', ' ').take(200)
            val code = when {
                error is java.io.FileNotFoundException -> "runtime_asset_missing"
                detail.contains("free space") -> "runtime_insufficient_space"
                else -> "runtime_install_failed"
            }
            throw LaunchFailure("$code: $detail")
        }
        if (closed.get()) throw LaunchFailure("stopped")
        for (dir in listOf(data, File(data, "home"), File(data, "repositories"), File(data, "state"), File(data, "tmp"))) dir.ensureDir()
        stageEngine()
        val daemon = guest("/orca", listOf("/usr/local/bin/node", "/engine/main.ts")).start()
        active.set(daemon)
        val deadline = Executors.newSingleThreadScheduledExecutor()
        val timeout = AtomicBoolean(false)
        val watchdog = deadline.schedule({ timeout.set(true); daemon.destroyForcibly() }, 30, TimeUnit.SECONDS)
        try {
            if (closed.get()) throw LaunchFailure("stopped")
            daemon.outputStream.close()
            discard(daemon.errorStream, "orca-daemon-stderr")
            val json = JSONObject(bootstrapLine(daemon.inputStream))
            val token = json.getString("token")
            val port = json.getInt("port")
            if (json.getInt("version") != 1 || port !in 1..65535 || !token.matches(Regex("[0-9a-f]{64}"))) {
                throw LaunchFailure("invalid_daemon_endpoint")
            }
            if (!watchdog.cancel(false) || timeout.get() || !daemon.isAlive) throw LaunchFailure("daemon_boot_timeout_or_exit")
            discard(daemon.inputStream, "orca-daemon-stdout")
            return Endpoint(port, token)
        } catch (error: Exception) {
            daemon.destroyForcibly()
            throw if (timeout.get()) LaunchFailure("daemon_boot_timeout")
            else if (error is LaunchFailure) error else LaunchFailure("daemon_boot_failed")
        } finally {
            deadline.shutdownNow()
        }
    }

    /** Uses the same guest filesystem view as the daemon. Only the app chooses the program. */
    fun terminal(task: String, rows: Int, cols: Int): Process {
        if (closed.get() || active.get()?.isAlive != true) throw LaunchFailure("engine_not_running")
        if (!task.matches(Regex("[a-z0-9][a-z0-9-]{0,47}")) || rows !in 1..65535 || cols !in 1..65535) {
            throw LaunchFailure("invalid_terminal_request")
        }
        val host = File(context.filesDir.canonicalFile, "data/state/worktrees/$task")
        if (!host.isDirectory || host.canonicalFile != host) throw LaunchFailure("worktree_unavailable")
        val prefix = listOf(executable("liborca_pty.so").path, "$rows", "$cols", "--")
        return guest("/orca/state/worktrees/$task", listOf("/bin/bash", "--noprofile", "--norc", "-i"), prefix).start()
    }

    fun waitForExit(): Int = active.get()?.waitFor() ?: 125

    override fun close() {
        closed.set(true)
        active.get()?.destroy()
    }

    private fun guest(cwd: String, argv: List<String>, prefix: List<String> = emptyList()): ProcessBuilder {
        val binds = listOf(
            "/proc" to "/proc", "/dev/null" to "/dev/null", "/dev/zero" to "/dev/zero", "/dev/tty" to "/dev/tty",
            "/dev/pts" to "/dev/pts", "/dev/random" to "/dev/random", "/dev/urandom" to "/dev/urandom",
            data.path to "/orca", engine.path to "/engine",
        )
        val env = listOf(
            "HOME" to "/orca/home", "ORCA_HOME" to "/orca/state", "PATH" to "/usr/local/bin:/usr/bin:/bin",
            "TERM" to "xterm-256color", "LANG" to "C.UTF-8", "TMPDIR" to "/orca/tmp",
        )
        val loader = File(native, "libproot-loader.so").takeIf { it.isFile && it.canExecute() }?.path
        val arguments = guestArguments(GuestSpec(executable("libproot.so").path, rootfs.path, cwd, binds, env, argv), loader)
        return ProcessBuilder(prefix + arguments).directory(data).also { builder ->
            val environment = builder.environment()
            environment.clear()
            environment["PROOT_TMP_DIR"] = File(data, "tmp").path
            if (loader != null) environment["PROOT_LOADER"] = loader
            environment["PATH"] = "/system/bin:/usr/bin:/bin"
        }
    }

    private fun bootstrapLine(input: InputStream): String {
        val out = ByteArrayOutputStream()
        while (out.size() < 512) {
            val byte = input.read()
            if (byte < 0) break
            if (byte == 10) return out.toString("UTF-8")
            out.write(byte)
        }
        throw LaunchFailure("missing_daemon_endpoint")
    }

    private fun discard(input: InputStream, label: String) {
        thread(name = label, isDaemon = true) {
            // Drain without sending daemon output, paths, or secrets to Android logs.
            try { input.use { val buffer = ByteArray(4096); while (it.read(buffer) >= 0) { /* drain */ } } }
            catch (_: java.io.IOException) { /* process pipe closed */ }
        }
    }
}
