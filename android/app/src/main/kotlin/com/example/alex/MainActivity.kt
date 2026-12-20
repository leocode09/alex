package com.example.alex

import android.content.Context
import android.content.Intent
import android.net.wifi.WifiManager
import android.os.Bundle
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
    private var appInstaller: AppInstaller? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        // Before the engine and the Dart entrypoint: it reads the last run's
        // trail before FreezeWatch starts a new one, and watches start-up too.
        FreezeReporter.start(this)
        super.onCreate(savedInstanceState)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        bluetoothSync = BluetoothSync(applicationContext, flutterEngine.dartExecutor.binaryMessenger)
        appInstaller = AppInstaller(applicationContext, flutterEngine.dartExecutor.binaryMessenger)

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
        appInstaller?.dispose()
        appInstaller = null
        releaseLanMulticastLock()
        super.onDestroy()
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
