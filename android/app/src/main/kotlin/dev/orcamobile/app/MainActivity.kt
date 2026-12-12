// SPDX-License-Identifier: MIT
package dev.orcamobile.app

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var channel: MethodChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.orcamobile.app/engine/v1").also { bridge ->
            bridge.setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "status" -> result.success(EngineService.snapshot().wire())
                        "start" -> { EngineService.start(this); result.success(null) }
                        "stop" -> { EngineService.stop(this); result.success(null) }
                        "terminalStart" -> {
                            EngineService.current().startTerminal(call.task(), call.int("rows"), call.int("cols"))
                            result.success(null)
                        }
                        "terminalRead" -> {
                            val after = call.argument<Number>("after")?.toLong() ?: 0L
                            if (after < 0L) throw LaunchFailure("invalid_terminal_cursor")
                            result.success(EngineService.current().terminal(call.task()).snapshot(after))
                        }
                        "terminalWrite" -> {
                            val bytes = call.argument<ByteArray>("bytes") ?: throw LaunchFailure("missing_terminal_input")
                            EngineService.current().terminal(call.task()).input(bytes)
                            result.success(null)
                        }
                        "terminalResize" -> {
                            EngineService.current().terminal(call.task()).resize(call.int("rows"), call.int("cols"))
                            result.success(null)
                        }
                        "terminalStop" -> {
                            EngineService.current().terminal(call.task()).stop()
                            result.success(null)
                        }
                        else -> result.notImplemented()
                    }
                } catch (error: LaunchFailure) {
                    result.error(error.reason, null, null)
                } catch (_: RuntimeException) {
                    result.error("android_operation_failed", null, null)
                }
            }
        }
    }

    private fun MethodCall.task(): String = argument<String>("task") ?: throw LaunchFailure("missing_task_slug")
    private fun MethodCall.int(key: String): Int = argument<Int>(key) ?: throw LaunchFailure("missing_terminal_dimension")

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        channel?.setMethodCallHandler(null)
        channel = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
