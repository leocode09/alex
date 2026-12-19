package com.example.alex

import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothServerSocket
import android.bluetooth.BluetoothSocket
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

/**
 * Bluetooth sync transport: RFCOMM byte streams between paired phones.
 *
 * Every phone listens (server) while sharing is on; a phone that syncs
 * connects (client) to a paired phone. Each connection gets an id; bytes
 * flow to Dart as "data" events and from Dart through "write". The Dart
 * side (BluetoothSyncService) does the shop check and the sync protocol,
 * keeps links open and picks which paired devices to dial (it gets each
 * device's Bluetooth class here). Events without an id: "adapter" (on/off)
 * and "server_closed". Only bonded (paired) phones can connect: secure
 * RFCOMM needs a bond.
 */
class BluetoothSync(
    private val context: Context,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    companion object {
        val SERVICE_UUID: UUID = UUID.fromString("6b1f3c2e-8f0a-4d7e-9a51-a1e5c0de5a11")
        const val SERVICE_NAME = "ALEX POS sync"
        const val READ_BUFFER = 16 * 1024
    }

    private val main = Handler(Looper.getMainLooper())
    private var sink: EventChannel.EventSink? = null
    @Volatile private var server: BluetoothServerSocket? = null
    private val sockets = ConcurrentHashMap<Int, BluetoothSocket>()
    private val writers = ConcurrentHashMap<Int, ExecutorService>()
    private val nextId = AtomicInteger(1)

    /** Tells Dart when Bluetooth is turned on or off, so sync restarts at once. */
    private val adapterReceiver = object : BroadcastReceiver() {
        override fun onReceive(c: Context?, intent: Intent?) {
            if (intent?.action != BluetoothAdapter.ACTION_STATE_CHANGED) return
            when (intent.getIntExtra(BluetoothAdapter.EXTRA_STATE, BluetoothAdapter.ERROR)) {
                BluetoothAdapter.STATE_ON -> emit(mapOf("type" to "adapter", "on" to true))
                BluetoothAdapter.STATE_OFF -> {
                    stopServer()
                    emit(mapOf("type" to "adapter", "on" to false))
                }
            }
        }
    }
    private var receiverRegistered = false

    init {
        MethodChannel(messenger, "alex/bt_sync").setMethodCallHandler(this)
        EventChannel(messenger, "alex/bt_sync/events").setStreamHandler(this)
        try {
            val filter = IntentFilter(BluetoothAdapter.ACTION_STATE_CHANGED)
            if (Build.VERSION.SDK_INT >= 33) {
                context.registerReceiver(adapterReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                context.registerReceiver(adapterReceiver, filter)
            }
            receiverRegistered = true
        } catch (_: Exception) {
        }
    }

    private fun adapter(): BluetoothAdapter? =
        (context.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)?.adapter

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        sink = events
    }

    override fun onCancel(arguments: Any?) {
        sink = null
    }

    private fun emit(event: Map<String, Any?>) {
        main.post { sink?.success(event) }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "state" -> {
                    val a = adapter()
                    result.success(
                        mapOf(
                            "available" to (a != null),
                            "enabled" to (a?.isEnabled == true),
                            "listening" to (server != null),
                        )
                    )
                }
                "bondedDevices" -> {
                    val a = adapter()
                    if (a == null || !a.isEnabled) {
                        result.success(emptyList<Map<String, Any>>())
                        return
                    }
                    // The class says what a device is (phone, computer,
                    // printer, keyboard...), so Dart only syncs with devices
                    // that can run ALEX. -1: the device gave no class.
                    result.success(a.bondedDevices.map {
                        mapOf(
                            "name" to (it.name ?: it.address),
                            "address" to it.address,
                            "major" to (it.bluetoothClass?.majorDeviceClass ?: -1),
                            "type" to it.type,
                        )
                    })
                }
                "startServer" -> result.success(startServer())
                "stopServer" -> {
                    stopServer()
                    result.success(null)
                }
                "connect" -> connect(call.argument<String>("address")!!, result)
                "write" -> write(call.argument<Int>("id")!!, call.argument<ByteArray>("data")!!, result)
                "close" -> {
                    close(call.argument<Int>("id")!!)
                    result.success(null)
                }
                "openSettings" -> {
                    val intent = Intent(Settings.ACTION_BLUETOOTH_SETTINGS)
                    intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    context.startActivity(intent)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (e: SecurityException) {
            result.error("permission", e.message, null)
        } catch (e: Exception) {
            result.error("error", e.message, null)
        }
    }

    private fun startServer(): Boolean {
        if (server != null) return true
        val a = adapter() ?: return false
        if (!a.isEnabled) return false
        val listening = a.listenUsingRfcommWithServiceRecord(SERVICE_NAME, SERVICE_UUID)
        server = listening
        Thread {
            while (true) {
                val socket = try {
                    listening.accept()
                } catch (_: Exception) {
                    break
                }
                register(socket, true)
            }
            if (server === listening) {
                server = null
                // Bluetooth went off or the socket died: Dart listens again.
                emit(mapOf("type" to "server_closed"))
            }
        }.apply { isDaemon = true; name = "alex-bt-accept" }.start()
        return true
    }

    private fun stopServer() {
        val s = server
        server = null
        try {
            s?.close()
        } catch (_: Exception) {
        }
        for (id in sockets.keys.toList()) close(id)
    }

    private fun connect(address: String, result: MethodChannel.Result) {
        Thread {
            try {
                val a = adapter() ?: throw IllegalStateException("Bluetooth is not available.")
                try {
                    a.cancelDiscovery()
                } catch (_: SecurityException) {
                }
                val device = a.getRemoteDevice(address)
                val socket = device.createRfcommSocketToServiceRecord(SERVICE_UUID)
                socket.connect()
                val id = register(socket, false)
                main.post { result.success(id) }
            } catch (e: Exception) {
                main.post { result.error("connect_failed", e.message ?: e.toString(), null) }
            }
        }.apply { isDaemon = true; name = "alex-bt-connect" }.start()
    }

    private fun register(socket: BluetoothSocket, incoming: Boolean): Int {
        val id = nextId.getAndIncrement()
        sockets[id] = socket
        writers[id] = Executors.newSingleThreadExecutor()
        val device = socket.remoteDevice
        val deviceName = try {
            device.name ?: device.address
        } catch (_: SecurityException) {
            device.address
        }
        emit(
            mapOf(
                "type" to "connected",
                "id" to id,
                "address" to device.address,
                "name" to deviceName,
                "incoming" to incoming,
            )
        )
        Thread {
            val buffer = ByteArray(READ_BUFFER)
            try {
                val input = socket.inputStream
                while (true) {
                    val n = input.read(buffer)
                    if (n < 0) break
                    if (n > 0) emit(mapOf("type" to "data", "id" to id, "data" to buffer.copyOf(n)))
                }
            } catch (_: Exception) {
            } finally {
                close(id)
            }
        }.apply { isDaemon = true; name = "alex-bt-read-$id" }.start()
        return id
    }

    private fun write(id: Int, bytes: ByteArray, result: MethodChannel.Result) {
        val socket = sockets[id]
        val writer = writers[id]
        if (socket == null || writer == null) {
            result.error("closed", "The Bluetooth connection is closed.", null)
            return
        }
        writer.execute {
            try {
                socket.outputStream.write(bytes)
                socket.outputStream.flush()
                main.post { result.success(true) }
            } catch (e: Exception) {
                close(id)
                main.post { result.error("write_failed", e.message ?: e.toString(), null) }
            }
        }
    }

    private fun close(id: Int) {
        val socket = sockets.remove(id) ?: return
        writers.remove(id)?.shutdown()
        try {
            socket.close()
        } catch (_: Exception) {
        }
        emit(mapOf("type" to "closed", "id" to id))
    }

    fun dispose() {
        if (receiverRegistered) {
            receiverRegistered = false
            try {
                context.unregisterReceiver(adapterReceiver)
            } catch (_: Exception) {
            }
        }
        stopServer()
    }
}
