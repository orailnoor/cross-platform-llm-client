package com.orailnoor.privatelm

import android.app.Activity
import android.content.pm.PackageManager
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import moe.shizuku.server.IShizukuService
import rikka.shizuku.Shizuku
import kotlin.concurrent.thread

/**
 * Bridges Shizuku (shell privileges via ADB/root) to Flutter.
 *
 * Channel: privatelm/shizuku
 *   isInstalled       -> bool  (Shizuku app present)
 *   isRunning         -> bool  (binder alive)
 *   hasPermission     -> bool  (this app may use the binder)
 *   getVersion        -> int   (Shizuku service version, -1 when not running)
 *   packageName       -> string
 *   requestPermission -> true | false | "rationale"
 *   runCommand        -> {exitCode, stdout, stderr, timedOut}
 *   getBinderState    -> {running, hasPermission}
 *
 * Binder state changes are pushed back as "onBinderState" {running}.
 *
 * Everything degrades to false/-1/no-op when Shizuku is not installed or
 * not running; the channel never crashes the app because of it.
 */
class ShizukuChannel(
    private val activity: Activity,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler {

    companion object {
        const val CHANNEL = "privatelm/shizuku"
        private const val TAG = "ShizukuChannel"
        private const val PERMISSION_REQUEST_CODE = 4301
        private const val DEFAULT_TIMEOUT_MS = 15_000L
        private const val PERMISSION_TIMEOUT_MS = 120_000L
    }

    private val channel = MethodChannel(messenger, CHANNEL)
    private val mainHandler = Handler(Looper.getMainLooper())
    private var pendingPermissionResult: MethodChannel.Result? = null

    private val permissionTimeout = Runnable {
        val pending = pendingPermissionResult ?: return@Runnable
        pendingPermissionResult = null
        Log.w(TAG, "Shizuku permission request timed out")
        pending.success(false)
    }

    private val permissionListener =
        Shizuku.OnRequestPermissionResultListener { requestCode, grantResult ->
            if (requestCode != PERMISSION_REQUEST_CODE) return@OnRequestPermissionResultListener
            val pending = pendingPermissionResult ?: return@OnRequestPermissionResultListener
            pendingPermissionResult = null
            mainHandler.removeCallbacks(permissionTimeout)
            mainHandler.post {
                pending.success(grantResult == PackageManager.PERMISSION_GRANTED)
                // Lets Dart refresh hasPermission and re-arm the watchdog.
                notifyBinderState(true)
            }
        }

    private val binderReceivedListener = Shizuku.OnBinderReceivedListener {
        notifyBinderState(true)
    }

    private val binderDeadListener = Shizuku.OnBinderDeadListener {
        notifyBinderState(false)
    }

    init {
        channel.setMethodCallHandler(this)
        Shizuku.addRequestPermissionResultListener(permissionListener)
        // Sticky: reports immediately when the binder is already available.
        Shizuku.addBinderReceivedListenerSticky(binderReceivedListener)
        Shizuku.addBinderDeadListener(binderDeadListener)
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        mainHandler.removeCallbacks(permissionTimeout)
        pendingPermissionResult = null
        try {
            Shizuku.removeRequestPermissionResultListener(permissionListener)
            Shizuku.removeBinderReceivedListener(binderReceivedListener)
            Shizuku.removeBinderDeadListener(binderDeadListener)
        } catch (e: Exception) {
            Log.w(TAG, "Failed to remove Shizuku listeners: ${e.message}")
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "isInstalled" -> result.success(isShizukuInstalled())
            "isRunning" -> result.success(isRunning())
            "hasPermission" -> result.success(hasPermission())
            "getVersion" -> result.success(if (isRunning()) Shizuku.getVersion() else -1)
            "packageName" -> result.success(activity.packageName)
            "getBinderState" -> result.success(
                mapOf("running" to isRunning(), "hasPermission" to hasPermission())
            )
            "requestPermission" -> requestPermission(result)
            "runCommand" -> runCommand(call, result)
            else -> result.notImplemented()
        }
    }

    private fun isRunning(): Boolean = try {
        Shizuku.pingBinder()
    } catch (e: Exception) {
        false
    }

    private fun hasPermission(): Boolean = try {
        isRunning() && Shizuku.checkSelfPermission() == PackageManager.PERMISSION_GRANTED
    } catch (e: Exception) {
        false
    }

    private fun isShizukuInstalled(): Boolean = try {
        activity.packageManager.getPackageInfo("moe.shizuku.privileged.api", 0)
        true
    } catch (e: PackageManager.NameNotFoundException) {
        false
    } catch (e: Exception) {
        false
    }

    private fun notifyBinderState(running: Boolean) {
        mainHandler.post {
            channel.invokeMethod("onBinderState", mapOf("running" to running))
        }
    }

    private fun requestPermission(result: MethodChannel.Result) {
        if (!isRunning()) {
            result.success(false)
            return
        }
        try {
            if (hasPermission()) {
                result.success(true)
                return
            }
            if (pendingPermissionResult != null) {
                result.error(
                    "REQUEST_PENDING",
                    "A Shizuku permission request is already open.",
                    null
                )
                return
            }
            // Pre-v11 has no permission dialog managed by the Shizuku app.
            // The API docs call it unsupported; the most we can do is let the
            // UI explain why before giving up.
            if (Shizuku.isPreV11()) {
                if (Shizuku.shouldShowRequestPermissionRationale()) {
                    result.success("rationale")
                } else {
                    Log.w(TAG, "Shizuku pre-v11: permission requests are unsupported")
                    result.success(false)
                }
                return
            }
            pendingPermissionResult = result
            mainHandler.postDelayed(permissionTimeout, PERMISSION_TIMEOUT_MS)
            Shizuku.requestPermission(PERMISSION_REQUEST_CODE)
        } catch (e: Exception) {
            pendingPermissionResult = null
            mainHandler.removeCallbacks(permissionTimeout)
            result.error("REQUEST_FAILED", e.message ?: e.toString(), null)
        }
    }

    /**
     * Runs `sh -c <command>` as the Shizuku user (shell/root).
     *
     * Shizuku#newProcess was removed in 13.1.5, so this goes through the
     * public IShizukuService AIDL interface directly - exactly what the old
     * helper did internally.
     */
    private fun runCommand(call: MethodCall, result: MethodChannel.Result) {
        val command = call.argument<String>("command")
        val timeoutMs =
            (call.argument<Number>("timeoutMs")?.toLong() ?: DEFAULT_TIMEOUT_MS).coerceAtLeast(500L)
        if (command.isNullOrBlank()) {
            result.error("INVALID_ARGS", "command is required", null)
            return
        }
        if (!isRunning()) {
            result.error("SHIZUKU_NOT_RUNNING", "Shizuku is not running.", null)
            return
        }
        if (!hasPermission()) {
            result.error("SHIZUKU_NO_PERMISSION", "Shizuku permission has not been granted.", null)
            return
        }
        thread(name = "shizuku-command") {
            val stdout = StringBuilder()
            val stderr = StringBuilder()
            try {
                val binder = Shizuku.getBinder()
                    ?: throw IllegalStateException("Shizuku binder is not available")
                val service = IShizukuService.Stub.asInterface(binder)
                val process = service.newProcess(arrayOf("sh", "-c", command), null, null)
                val outReader = thread(name = "shizuku-stdout") {
                    readDescriptor(runCatching { process.inputStream }.getOrNull(), stdout)
                }
                val errReader = thread(name = "shizuku-stderr") {
                    readDescriptor(runCatching { process.errorStream }.getOrNull(), stderr)
                }

                var timedOut = false
                val deadline = System.currentTimeMillis() + timeoutMs
                while (process.alive() && System.currentTimeMillis() < deadline) {
                    Thread.sleep(100)
                }
                if (process.alive()) {
                    timedOut = true
                    runCatching { process.destroy() }
                }
                val exitCode = runCatching { process.waitFor() }.getOrDefault(-1)
                outReader.join(2_000)
                errReader.join(2_000)

                val payload = mapOf(
                    "exitCode" to exitCode,
                    "stdout" to synchronized(stdout) { stdout.toString() },
                    "stderr" to synchronized(stderr) { stderr.toString() },
                    "timedOut" to timedOut,
                )
                mainHandler.post { result.success(payload) }
            } catch (e: Exception) {
                Log.w(TAG, "Command failed: ${e.message}", e)
                mainHandler.post {
                    result.error("COMMAND_FAILED", e.message ?: e.toString(), null)
                }
            }
        }
    }

    private fun readDescriptor(descriptor: ParcelFileDescriptor?, sink: StringBuilder) {
        if (descriptor == null) return
        try {
            ParcelFileDescriptor.AutoCloseInputStream(descriptor).bufferedReader().use { reader ->
                val buffer = CharArray(4096)
                while (true) {
                    val read = reader.read(buffer)
                    if (read <= 0) break
                    synchronized(sink) { sink.append(buffer, 0, read) }
                }
            }
        } catch (e: Exception) {
            // The process died or the pipe closed: keep what we already read.
            Log.d(TAG, "Stream closed: ${e.message}")
        }
    }
}
