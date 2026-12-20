package com.orailnoor.privatelm

import android.content.Context
import android.util.Log
import java.io.File
import java.net.InetAddress
import java.net.ServerSocket
import java.util.ArrayDeque
import java.util.concurrent.TimeUnit

/**
 * Owns the local Tarkh (quanta_core) child process.
 *
 * quanta_core ships as an executable named libquanta_core.so inside
 * jniLibs, so Android installs it in nativeLibraryDir where it is allowed to
 * execute. It serves the OpenAI-compatible API on 127.0.0.1 only; other
 * devices reach it through the app's Tarkh server URL when the user points
 * them at this device's LAN address (see TarkhEngineChannel).
 */
internal object TarkhEngineProcess {
    private const val TAG = "TarkhEngine"

    private var process: Process? = null
    private var port: Int? = null
    private var reader: Thread? = null
    private val output = ArrayDeque<String>()

    @Synchronized
    fun start(
        context: Context,
        modelPath: String?,
        plePath: String?,
        draftPath: String?,
        requestedPort: Int,
        threads: Int,
    ): Map<String, Any?> {
        require(!modelPath.isNullOrBlank()) { "modelPath fehlt" }
        val model = File(modelPath)
        require(model.isFile) { "Modell nicht gefunden: $modelPath" }
        stop(context, stopService = false)

        val libDir = File(context.applicationInfo.nativeLibraryDir)
        val binary = engineBinary(libDir)
        val actualPort = freePort(requestedPort)
        val command = mutableListOf(
            binary.absolutePath,
            "--model", model.absolutePath,
            "--server",
            "--host", "127.0.0.1",
            "--port", actualPort.toString(),
            "--threads", threads.toString(),
        )
        if (!plePath.isNullOrBlank() && File(plePath).isFile) {
            command += listOf("--ple-file", plePath)
        }
        if (!draftPath.isNullOrBlank() && File(draftPath).isFile) {
            val flag = if (File(draftPath).name.lowercase().contains("eagle3")) {
                "--eagle3"
            } else {
                "--dflash2"
            }
            command += listOf(flag, draftPath)
        }
        val builder = ProcessBuilder(command)
            .directory(context.filesDir)
            .redirectErrorStream(true)
        builder.environment()["LD_LIBRARY_PATH"] = libDir.absolutePath
        val started = builder.start()
        process = started
        port = actualPort
        synchronized(output) { output.clear() }
        reader = Thread {
            runCatching {
                started.inputStream.bufferedReader().forEachLine { line ->
                    Log.d(TAG, line)
                    synchronized(output) {
                        output.addLast(line)
                        while (output.size > 80) output.removeFirst()
                    }
                }
            }
        }.apply {
            isDaemon = true
            start()
        }
        TarkhForegroundService.start(context)
        Log.i(TAG, "quanta_core started on 127.0.0.1:$actualPort")
        return mapOf("port" to actualPort, "binary" to binary.name)
    }

    @Synchronized
    fun stop(context: Context, stopService: Boolean = true) {
        val running = process
        process = null
        port = null
        if (running != null) {
            runCatching { running.destroy() }
            runCatching {
                if (!running.waitFor(3, TimeUnit.SECONDS)) running.destroyForcibly()
            }
        }
        reader?.interrupt()
        reader = null
        if (stopService) TarkhForegroundService.stop(context)
    }

    @Synchronized
    fun status(): Map<String, Any?> {
        val running = process
        val alive = running?.isAlive == true
        val tail = synchronized(output) { output.joinToString("\n") }
        return mapOf(
            "running" to alive,
            "port" to if (alive) port else null,
            "output" to tail,
        )
    }

    private fun engineBinary(libDir: File): File {
        val names = if (supportsI8mm()) {
            listOf("libquanta_core_i8mm.so", "libquanta_core.so")
        } else {
            listOf("libquanta_core.so")
        }
        return names.map { File(libDir, it) }.firstOrNull { it.canExecute() }
            ?: error("quanta_core ist nicht installiert (tool/build_tarkh_android.sh).")
    }

    private fun supportsI8mm(): Boolean = runCatching {
        File("/proc/cpuinfo").useLines { lines ->
            val features = lines
                .firstOrNull { it.substringBefore(':').trim() == "Features" }
                ?.substringAfter(':')?.trim()?.split(Regex("\\s+"))?.toSet()
                ?: return@useLines false
            features.containsAll(setOf("i8mm", "asimddp", "asimdhp"))
        }
    }.getOrDefault(false)

    private fun freePort(preferred: Int): Int {
        for (candidate in preferred..(preferred + 10)) {
            try {
                ServerSocket(candidate, 1, InetAddress.getByName("127.0.0.1")).close()
                return candidate
            } catch (_: Exception) {
                // Port belegt → nächsten versuchen.
            }
        }
        ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { return it.localPort }
    }
}
