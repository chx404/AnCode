// SPDX-License-Identifier: MIT
package dev.orcamobile.app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import kotlin.concurrent.thread

internal data class EngineState(val phase: String, val error: String? = null, val endpoint: Endpoint? = null) {
    fun wire(): Map<String, Any> = buildMap {
        put("phase", phase)
        error?.let { put("error", it) }
        endpoint?.let { put("port", it.port); put("token", it.token) }
    }
}

class EngineService : Service() {
    companion object {
        private const val START = "dev.orcamobile.app.engine.START"
        private const val STOP = "dev.orcamobile.app.engine.STOP"
        private const val CHANNEL = "orca_engine"
        private const val NOTIFICATION = 41
        @Volatile private var state = EngineState("idle")
        // Owner and all service callbacks are serialized on Android main.
        private var owner: EngineService? = null

        internal fun snapshot(): EngineState = state
        internal fun current(): EngineService = owner ?: throw LaunchFailure("engine_not_running")
        internal fun start(context: Context) = context.startForegroundService(Intent(context, EngineService::class.java).setAction(START))
        internal fun stop(context: Context) {
            owner?.shutdown()
            context.stopService(Intent(context, EngineService::class.java))
        }
    }

    private val main = Handler(Looper.getMainLooper())
    private var runtime: EngineRuntime? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private val terminals = LinkedHashMap<String, PtySession>()
    private val refreshLock = Runnable { updateTerminalWakeLock() }

    internal fun startTerminal(task: String, rows: Int, cols: Int) {
        val instance = runtime ?: throw LaunchFailure("engine_not_running")
        if (state.phase != "ready") throw LaunchFailure("engine_not_ready")
        if (!task.matches(Regex("[a-z0-9][a-z0-9-]{0,47}")) || rows !in 1..65535 || cols !in 1..65535) {
            throw LaunchFailure("invalid_terminal_request")
        }
        if (terminals[task]?.live() == true) throw LaunchFailure("terminal_already_running")
        if (terminals.values.count { it.live() } >= 4) throw LaunchFailure("terminal_limit_reached")
        terminals.remove(task)
        while (terminals.size >= 12) {
            val expired = terminals.entries.firstOrNull { !it.value.live() } ?: break
            terminals.remove(expired.key)
        }
        val session = PtySession({ instance.terminal(task, rows, cols) }) {
            main.post { if (owner === this) updateTerminalWakeLock() }
        }
        terminals[task] = session
        session.start()
        updateTerminalWakeLock()
    }

    internal fun terminal(task: String): PtySession = terminals[task] ?: throw LaunchFailure("unknown_terminal")

    private fun newWakeLock() = getSystemService(PowerManager::class.java)
        .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "$packageName:engine").apply { setReferenceCounted(false) }

    private fun updateTerminalWakeLock() {
        main.removeCallbacks(refreshLock)
        if (terminals.values.none { it.live() }) { releaseWakeLock(); return }
        // Renew a time-bounded lock, so a bug in lifecycle handling still expires it.
        releaseWakeLock()
        wakeLock = newWakeLock().apply { acquire(10 * 60 * 1000L) }
        main.postDelayed(refreshLock, 9 * 60 * 1000L)
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == STOP) {
            shutdown()
            return START_NOT_STICKY
        }
        if (intent?.action != START) {
            stopSelf()
            return START_NOT_STICKY
        }
        if (runtime != null) return START_NOT_STICKY
        owner = this
        state = EngineState("starting")
        val nm = getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(NotificationChannel(CHANNEL, "Local workspace", NotificationManager.IMPORTANCE_LOW))
        try {
            if (Build.VERSION.SDK_INT >= 34) {
                startForeground(NOTIFICATION, notification("Preparing the local runtime"), ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
            } else {
                startForeground(NOTIFICATION, notification("Preparing the local runtime"))
            }
        } catch (_: RuntimeException) {
            finish(EngineState("failed", "foreground_service_unavailable"))
            return START_NOT_STICKY
        }
        wakeLock = newWakeLock().apply { acquire(10 * 60 * 1000L) }
        val instance = EngineRuntime(applicationContext)
        runtime = instance
        thread(name = "orca-engine-lifecycle", isDaemon = true) {
            try {
                val endpoint = instance.boot()
                main.post {
                    if (owner === this && runtime === instance) {
                        releaseWakeLock()
                        state = EngineState("ready", endpoint = endpoint)
                        nm.notify(NOTIFICATION, notification("Local workspace is ready"))
                    }
                }
                val code = instance.waitForExit()
                main.post {
                    if (owner === this && runtime === instance) finish(EngineState("interrupted", "daemon_exit_$code"))
                }
            } catch (error: Exception) {
                val reason = (error as? LaunchFailure)?.reason ?: "runtime_install_or_start_failed"
                main.post {
                    if (owner === this && runtime === instance) finish(EngineState("failed", reason))
                }
            }
        }
        return START_NOT_STICKY
    }

    private fun notification(message: String): Notification {
        val open = PendingIntent.getActivity(this, 1, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        val stop = PendingIntent.getService(this, 2, Intent(this, EngineService::class.java).setAction(STOP), PendingIntent.FLAG_IMMUTABLE)
        return Notification.Builder(this, CHANNEL).setSmallIcon(R.drawable.ic_orca_service)
            .setContentTitle("Orca Mobile").setContentText(message).setContentIntent(open)
            .setOnlyAlertOnce(true).setOngoing(true)
            .addAction(Notification.Action.Builder(null, "Stop", stop).build()).build()
    }

    private fun releaseWakeLock() {
        wakeLock?.let { if (it.isHeld) it.release() }
        wakeLock = null
    }

    private fun teardown() {
        val old = runtime
        runtime = null
        main.removeCallbacks(refreshLock)
        terminals.values.filter { it.live() }.forEach { it.stop() }
        terminals.clear()
        old?.close()
        releaseWakeLock()
        stopForeground(STOP_FOREGROUND_REMOVE)
    }

    private fun finish(next: EngineState) {
        teardown()
        if (owner === this) { state = next; owner = null }
        stopSelf()
    }

    private fun shutdown() = finish(EngineState("idle"))

    override fun onDestroy() {
        teardown()
        if (owner === this) { state = EngineState("interrupted", "service_destroyed"); owner = null }
        super.onDestroy()
    }
}
