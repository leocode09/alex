package com.example.alex

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream

/**
 * Installs a downloaded ALEX build through Android's PackageInstaller, so
 * the update replaces the app without the "Do you want to install?"
 * screen where Android allows it: Android 12+ lets an app update itself
 * without asking ([PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED],
 * permission UPDATE_PACKAGES_WITHOUT_USER_ACTION) once it may install
 * apps ("Install unknown apps" granted). Elsewhere Android shows its
 * confirmation as before.
 *
 * Channel `alex/installer`:
 * - `canInstallSilently` -> Boolean
 * - `install` {path, silentOnly} -> "committed"; the outcome comes back as
 *   `installStatus` {status, message} (status: PackageInstaller.STATUS_*).
 *   With silentOnly, an install that needs the user's confirmation is
 *   dropped instead of showing it (the app is in the background).
 */
class AppInstaller(private val context: Context, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "alex/installer")
    private val main = Handler(Looper.getMainLooper())

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "canInstallSilently" -> result.success(canInstallSilently())
                "install" -> {
                    val path = call.argument<String>("path")
                    val silentOnly = call.argument<Boolean>("silentOnly") ?: false
                    if (path == null) {
                        result.error("bad_args", "No path", null)
                        return@setMethodCallHandler
                    }
                    // Copying ~70 MB into the session stays off the main thread.
                    Thread {
                        try {
                            install(File(path), silentOnly)
                            main.post { result.success("committed") }
                        } catch (e: Exception) {
                            main.post { result.error("install_failed", e.message, null) }
                        }
                    }.start()
                }
                else -> result.notImplemented()
            }
        }
        listener = { status, message ->
            main.post {
                try {
                    channel.invokeMethod(
                        "installStatus",
                        mapOf("status" to status, "message" to message)
                    )
                } catch (_: Exception) {
                }
            }
        }
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        listener = null
    }

    private fun canInstallSilently(): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            context.packageManager.canRequestPackageInstalls()

    private fun install(apk: File, silentOnly: Boolean) {
        val installer = context.packageManager.packageInstaller
        val params = PackageInstaller.SessionParams(
            PackageInstaller.SessionParams.MODE_FULL_INSTALL
        ).apply {
            setAppPackageName(context.packageName)
            setSize(apk.length())
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                setRequireUserAction(
                    PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED
                )
            }
        }
        val sessionId = installer.createSession(params)
        try {
            installer.openSession(sessionId).use { session ->
                FileInputStream(apk).use { input ->
                    session.openWrite("alex.apk", 0, apk.length()).use { out ->
                        input.copyTo(out, 1 shl 16)
                        session.fsync(out)
                    }
                }
                val intent = Intent(context, InstallResultReceiver::class.java)
                    .putExtra(EXTRA_SILENT_ONLY, silentOnly)
                var flags = PendingIntent.FLAG_UPDATE_CURRENT
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    // The installer adds the status extras to it.
                    flags = flags or PendingIntent.FLAG_MUTABLE
                }
                val pending = PendingIntent.getBroadcast(context, sessionId, intent, flags)
                session.commit(pending.intentSender)
            }
        } catch (e: Exception) {
            try {
                installer.abandonSession(sessionId)
            } catch (_: Exception) {
            }
            throw e
        }
    }

    companion object {
        const val EXTRA_SILENT_ONLY = "alex.silentOnly"

        /** Set while the engine is up; reports install outcomes to Dart. */
        @Volatile
        var listener: ((Int, String?) -> Unit)? = null
    }
}

/** Receives the outcome of an [AppInstaller] session. */
class InstallResultReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val status = intent.getIntExtra(
            PackageInstaller.EXTRA_STATUS,
            PackageInstaller.STATUS_FAILURE
        )
        val message = intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE)
        if (status == PackageInstaller.STATUS_PENDING_USER_ACTION) {
            val silentOnly = intent.getBooleanExtra(AppInstaller.EXTRA_SILENT_ONLY, false)
            if (silentOnly) {
                val sessionId = intent.getIntExtra(PackageInstaller.EXTRA_SESSION_ID, -1)
                if (sessionId >= 0) {
                    try {
                        context.packageManager.packageInstaller.abandonSession(sessionId)
                    } catch (_: Exception) {
                    }
                }
            } else {
                val confirm: Intent? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(Intent.EXTRA_INTENT, Intent::class.java)
                } else {
                    @Suppress("DEPRECATION")
                    intent.getParcelableExtra(Intent.EXTRA_INTENT)
                }
                if (confirm != null) {
                    confirm.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    try {
                        context.startActivity(confirm)
                    } catch (_: Exception) {
                    }
                }
            }
        }
        AppInstaller.listener?.invoke(status, message)
    }
}
