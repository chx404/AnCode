// SPDX-License-Identifier: MIT
package dev.orcamobile.app

import java.nio.charset.StandardCharsets
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

private fun waitForText(session: PtySession, text: String) {
    val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
    var cursor = 0L
    val output = StringBuilder()
    while (System.nanoTime() < deadline) {
        val frames = session.snapshot(cursor)["events"] as List<*>
        for (frame in frames) {
            val fields = frame as Map<*, *>
            cursor = fields["seq"] as Long
            if (fields["type"] == "output") output.append(String(fields["payload"] as ByteArray, StandardCharsets.UTF_8))
        }
        if (text in output) return
        Thread.sleep(20)
    }
    error("waiting for broker text: $output")
}

fun main(args: Array<String>) {
    val done = CountDownLatch(1)
    val broker = args.single()
    val session = PtySession({ ProcessBuilder(broker, "24", "80", "--", "/bin/sh", "-c",
        "printf 'READY\\n'; IFS= read -r value; printf 'VALUE=%s\\n' \"\$value\"; stty size; exit 19").start() }, done::countDown)
    session.start()
    try {
        waitForText(session, "READY")
        session.resize(31, 101)
        session.input("hello\n".encodeToByteArray())
        check(done.await(5, TimeUnit.SECONDS))
        waitForText(session, "VALUE=hello\r\n31 101")
        val snapshot = session.snapshot(0)
        check(snapshot["closed"] == true)
        check(snapshot["gap"] == false)
        val last = (snapshot["events"] as List<*>).last() as Map<*, *>
        check(last["type"] == "exit" && last["payload"] == 19)
        check((session.snapshot(last["seq"] as Long)["events"] as List<*>).isEmpty())
        check(runCatching { session.input(byteArrayOf(1)) }.exceptionOrNull() is LaunchFailure)
        println("Kotlin↔C PTY integration passed")
    } finally { session.stop() }
}
