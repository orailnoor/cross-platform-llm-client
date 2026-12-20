package com.orailnoor.privatelm

import android.content.Context
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Flutter bridge for the local Tarkh engine.
 *
 * Channel: com.orailnoor.privatelm/tarkh_engine
 *   start  {modelPath, port?, threads?} -> {port, binary}
 *   stop                                -> true
 *   status                              -> {running, port, output}
 */
class TarkhEngineChannel(
    private val context: Context,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler {

    companion object {
        const val CHANNEL = "com.orailnoor.privatelm/tarkh_engine"
    }

    private val channel = MethodChannel(messenger, CHANNEL)

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "start" -> {
                try {
                    result.success(
                        TarkhEngineProcess.start(
                            context,
                            call.argument<String>("modelPath"),
                            call.argument<String>("plePath"),
                            call.argument<String>("draftPath"),
                            call.argument<Int>("port") ?: 8080,
                            call.argument<Int>("threads") ?: defaultThreads(),
                        ),
                    )
                } catch (e: Exception) {
                    result.error("tarkh_start_failed", e.message, null)
                }
            }

            "stop" -> {
                TarkhEngineProcess.stop(context)
                result.success(true)
            }

            "status" -> result.success(TarkhEngineProcess.status())
            else -> result.notImplemented()
        }
    }

    private fun defaultThreads(): Int =
        Runtime.getRuntime().availableProcessors().coerceIn(2, 6)
}
