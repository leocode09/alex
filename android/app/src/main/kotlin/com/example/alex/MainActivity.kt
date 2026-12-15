package com.example.alex

import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.content.Intent
import android.net.wifi.WifiManager
import android.os.SystemClock
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val timeGuardChannelName = "alex/time_guard"
    private val lanChannelName = "alex/lan"

    private var multicastLock: WifiManager.MulticastLock? = null
    private var bluetoothSync: BluetoothSync? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        bluetoothSync = BluetoothSync(applicationContext, flutterEngine.dartExecutor.binaryMessenger)

        // Why the last runs ended (ANR stacks included), for FreezeWatch.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "alex/diag")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "exitReasons" -> readExitReasons(result)
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, timeGuardChannelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "elapsedRealtime" -> result.success(SystemClock.elapsedRealtime())
                    "openDateTimeSettings" -> {
                        startActivity(Intent(Settings.ACTION_DATE_SETTINGS))
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }

        // LAN sync discovery uses UDP broadcasts; many Android Wi-Fi drivers
        // filter them unless a multicast lock is held while sharing is on.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, lanChannelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "acquireLanMulticastLock" -> {
                        acquireLanMulticastLock()
                        result.success(null)
                    }
                    "releaseLanMulticastLock" -> {
                        releaseLanMulticastLock()
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    override fun onDestroy() {
        bluetoothSync?.dispose()
        bluetoothSync = null
        releaseLanMulticastLock()
        super.onDestroy()
    }

    private fun readExitReasons(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            result.success(emptyList<Map<String, Any?>>())
            return
        }
        val am = getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
        val main = Handler(Looper.getMainLooper())
        Thread {
            val out = try {
                am.getHistoricalProcessExitReasons(packageName, 0, 5).map { info ->
                    val trace = if (info.reason == ApplicationExitInfo.REASON_ANR) {
                        try {
                            info.traceInputStream?.bufferedReader()?.use { reader ->
                                val buffer = CharArray(400 * 1024)
                                var n = 0
                                while (n < buffer.size) {
                                    val r = reader.read(buffer, n, buffer.size - n)
                                    if (r < 0) break
                                    n += r
                                }
                                if (n > 0) String(buffer, 0, n) else null
                            }
                        } catch (_: Exception) {
                            null
                        }
                    } else {
                        null
                    }
                    mapOf(
                        "reason" to info.reason,
                        "timestamp" to info.timestamp,
                        "description" to info.description,
                        "pss" to info.pss,
                        "trace" to trace,
                    )
                }
            } catch (_: Exception) {
                emptyList()
            }
            main.post { result.success(out) }
        }.apply { isDaemon = true }.start()
    }

    private fun acquireLanMulticastLock() {
        if (multicastLock?.isHeld == true) {
            return
        }
        try {
            val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
            multicastLock = wifi.createMulticastLock("alex-lan").apply {
                setReferenceCounted(false)
                acquire()
            }
        } catch (_: Exception) {
            multicastLock = null
        }
    }

    private fun releaseLanMulticastLock() {
        try {
            if (multicastLock?.isHeld == true) {
                multicastLock?.release()
            }
        } catch (_: Exception) {
        }
        multicastLock = null
    }
}
