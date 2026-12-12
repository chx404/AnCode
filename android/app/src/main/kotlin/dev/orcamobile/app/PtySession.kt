// SPDX-License-Identifier: MIT
package dev.orcamobile.app

import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.EOFException
import java.util.ArrayDeque
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread

internal class PtySession(private val spawn: () -> Process, private val onExit: () -> Unit) {
    private data class Frame(val kind: Char, val bytes: ByteArray = ByteArray(0))
    private data class Event(val seq: Long, val type: String, val payload: Any)
    private val commands = ArrayBlockingQueue<Frame>(64)
    private val events = ArrayDeque<Event>()
    private var retained = 0
    private var next = 1L
    private var closed = false
    private val stopping = AtomicBoolean(false)
    @Volatile private var process: Process? = null

    @Synchronized fun snapshot(after: Long): Map<String, Any> {
        val first = events.peekFirst()?.seq ?: next
        return mapOf("closed" to closed, "gap" to (after < first - 1), "events" to events.asSequence()
            .filter { it.seq > after }.take(16).map { mapOf("seq" to it.seq, "type" to it.type, "payload" to it.payload) }.toList())
    }

    @Synchronized private fun append(type: String, payload: Any) {
        events.addLast(Event(next++, type, payload))
        retained += (payload as? ByteArray)?.size ?: 0
        while (retained > 256 * 1024 || events.size > 256) {
            retained -= (events.removeFirst().payload as? ByteArray)?.size ?: 0
        }
    }

    @Synchronized fun live(): Boolean = !closed
    private fun send(frame: Frame) {
        if (!live() || stopping.get()) throw LaunchFailure("terminal_is_closed")
        if (!commands.offer(frame)) throw LaunchFailure("terminal_input_queue_full")
    }

    fun input(bytes: ByteArray) {
        if (bytes.size !in 1..16384) throw LaunchFailure("invalid_terminal_input")
        send(Frame('I', bytes))
    }

    fun resize(rows: Int, cols: Int) {
        if (rows !in 1..65535 || cols !in 1..65535) throw LaunchFailure("invalid_terminal_size")
        send(Frame('R', byteArrayOf((rows shr 8).toByte(), rows.toByte(), (cols shr 8).toByte(), cols.toByte())))
    }

    fun stop() {
        if (!stopping.compareAndSet(false, true)) return
        commands.clear()
        commands.offer(Frame('Q'))
        // An unconsumed slave input buffer can prevent Q from being read.
        // TERM to the broker itself triggers the same session shutdown path.
        process?.let(::armStopWatch)
    }

    private fun armStopWatch(child: Process) {
        thread(name = "orca-pty-stop", isDaemon = true) {
            if (!child.waitFor(2, TimeUnit.SECONDS)) child.destroy()
            if (!child.waitFor(2, TimeUnit.SECONDS)) child.destroyForcibly()
        }
    }

    fun start() {
        thread(name = "orca-pty-reader", isDaemon = true) {
            try {
                if (!stopping.get()) {
                    val child = spawn()
                    process = child
                    if (stopping.get()) armStopWatch(child)
                    run(child)
                } else append("exit", 143)
            } catch (_: Exception) {
                append("error", "terminal_transport_or_launch_failed")
            } finally {
                process?.let { child -> if (child.isAlive) armStopWatch(child) }
                synchronized(this) { closed = true }
                onExit()
            }
        }
    }

    private fun run(child: Process) {
        thread(name = "orca-pty-stderr", isDaemon = true) {
            try { child.errorStream.use { val buf = ByteArray(2048); while (it.read(buf) >= 0) { /* discard */ } } }
            catch (_: java.io.IOException) { /* closed */ }
        }
        val writer = thread(name = "orca-pty-writer", isDaemon = true) {
            try {
                DataOutputStream(BufferedOutputStream(child.outputStream)).use { out ->
                    while (!Thread.currentThread().isInterrupted) {
                        val frame = commands.take()
                        out.writeByte(frame.kind.code)
                        out.writeInt(frame.bytes.size)
                        out.write(frame.bytes)
                        out.flush()
                        if (frame.kind == 'Q') break
                    }
                }
            } catch (_: Exception) { /* reader reports final status or transport failure */ }
        }
        try {
            DataInputStream(BufferedInputStream(child.inputStream)).use { input ->
                while (true) {
                    val type = input.readUnsignedByte().toChar()
                    val length = input.readInt()
                    if (length !in 0..16384) throw EOFException("invalid PTY frame")
                    val bytes = ByteArray(length).also(input::readFully)
                    when {
                        type == 'O' && length > 0 -> append("output", bytes)
                        type == 'E' && length > 0 -> append("error", bytes.decodeToString())
                        type == 'X' && length == 4 -> {
                            append("exit", java.nio.ByteBuffer.wrap(bytes).int)
                            break
                        }
                        else -> throw EOFException("unknown PTY frame")
                    }
                }
            }
        } finally {
            writer.interrupt()
        }
    }
}
