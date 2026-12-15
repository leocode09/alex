package com.example.alex

import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.Context
import android.os.Build
import android.os.Debug
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.UUID
import java.util.concurrent.Executors

/**
 * The native half of FreezeWatch (`lib/services/diag/freeze_watch.dart`),
 * which reports why a phone froze ("ALEX isn't responding").
 *
 * On Android the Flutter UI isolate runs on the main thread, so while Dart
 * work (or a big platform-channel reply) holds that thread the app neither
 * draws nor answers touches, and Dart can report nothing until it is free
 * again: often never, because the app is closed, reinstalled or its data
 * cleared first. This watchdog runs on its own thread, so it sees the main
 * thread stop and reports while it is still stopped:
 *
 *  - It posts a beat to the main thread every [BEAT_MS]. Once no beat has
 *    run for [STUCK_MS] it sends a report at once (FreezeWatch's step trail,
 *    which Dart writes to `diag/trail.txt` on every step; the main thread's
 *    Java stack and the busy threads; heap sizes; phone model), samples the
 *    main stack every [SAMPLE_MS], and sends a second report when the main
 *    thread is free again (or after [GIVE_UP_MS]) with how long it lasted.
 *    A main stack sitting in `MessageQueue.nativePollOnce` means Dart (or
 *    engine) work holds the thread, and the trail's last step says which;
 *    any other top frames mean Java or plugin code is running on it.
 *  - On start it sends what the last run could not: Android's record of an
 *    ANR or crash since the last report (Android 11+, ANRs with the trace's
 *    main-thread section) or a stall of 2 s or more in the previous trail,
 *    plus reports still waiting on disk.
 *
 * Every report is written to `diag/outbox/` before it is posted and deleted
 * once the server has it, so reports made offline go out later. Only step
 * names, counts and stacks are recorded, never shop data.
 */
class FreezeReporter private constructor(private val app: Context) {
    companion object {
        private const val ENDPOINT = "https://alex-pos.dimerw.workers.dev/diag"

        const val BEAT_MS = 500L
        const val STUCK_MS = 4_000L
        const val SAMPLE_MS = 3_000L
        const val GIVE_UP_MS = 60_000L
        private const val MAX_SAMPLES = 12
        private const val MAX_STALLS_PER_RUN = 10
        private const val OUTBOX_MAX = 10
        private const val TRAIL_MAX_CHARS = 32 * 1024
        private const val ANR_MAIN_MAX_CHARS = 24 * 1024

        private const val PREFS = "alex_freeze_reporter"
        private const val KEY_REPORTED_EXIT = "reported_exit_ms"
        private const val KEY_ID = "report_id"

        // ApplicationExitInfo reasons worth a report on their own.
        private val REPORTED_REASONS = setOf(4, 5, 6, 7, 9)
        private val STALL_LINE = Regex("""STALL (\d+)ms""")

        private var instance: FreezeReporter? = null

        /**
         * Starts the watchdog once per process. Call before the Dart
         * entrypoint runs (Activity.onCreate), so the previous run's trail is
         * read before FreezeWatch starts a new one.
         */
        @Synchronized
        fun start(context: Context) {
            if (instance != null) return
            instance = FreezeReporter(context.applicationContext).also { it.begin() }
        }

        private fun reasonName(reason: Int): String = when (reason) {
            1 -> "exit self"
            2 -> "signaled"
            3 -> "low memory"
            4 -> "crash"
            5 -> "native crash"
            6 -> "ANR"
            7 -> "initialization failure"
            8 -> "permission change"
            9 -> "excessive resource usage"
            10 -> "user requested"
            11 -> "user stopped"
            12 -> "dependency died"
            13 -> "other"
            14 -> "freezer"
            15 -> "package state change"
            16 -> "package updated"
            else -> "unknown"
        }
    }

    private val main = Handler(Looper.getMainLooper())
    private val sender = Executors.newSingleThreadExecutor { r ->
        Thread(r, "alex-freeze-send").apply { isDaemon = true }
    }
    private val prefs = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    // Same path as FreezeWatch: getApplicationSupportDirectory() is filesDir.
    private val diagDir = File(app.filesDir, "diag")
    private val trailFile = File(diagDir, "trail.txt")
    private val outbox = File(diagDir, "outbox")

    @Volatile private var lastBeat = SystemClock.uptimeMillis()
    @Volatile private var beatQueued = false
    private val beat = Runnable {
        lastBeat = SystemClock.uptimeMillis()
        beatQueued = false
    }

    private val startedAt = SystemClock.uptimeMillis()
    @Volatile private var reportId = "?"

    private fun begin() {
        // Small (a few KB), and it must be read before Dart rewrites it.
        val previousTrail = readTail(trailFile, TRAIL_MAX_CHARS)
        sender.execute {
            reportId = loadReportId()
            reportPreviousRun(previousTrail)
            flushOutbox()
        }
        Thread({ watch() }, "alex-freeze-watch").apply {
            isDaemon = true
            start()
        }
    }

    // ---- live stalls -------------------------------------------------------

    private fun watch() {
        var stalls = 0
        var stallStart = 0L // last beat before the current stall; 0 = none
        var stallId = ""
        var samples = JSONArray()
        var nextSample = 0L
        var gaveUp = false
        while (true) {
            if (!beatQueued) {
                beatQueued = true
                main.post(beat)
            }
            try {
                Thread.sleep(BEAT_MS)
            } catch (_: InterruptedException) {
                return
            }
            try {
                val now = SystemClock.uptimeMillis()
                val since = now - lastBeat
                if (stallStart == 0L) {
                    if (since >= STUCK_MS && stalls < MAX_STALLS_PER_RUN) {
                        stalls++
                        stallStart = lastBeat
                        stallId = UUID.randomUUID().toString().substring(0, 8)
                        samples = JSONArray().put(sample(since))
                        nextSample = now + SAMPLE_MS
                        gaveUp = false
                        queue(stallReport(stallId, "stuck", since, samples, withThreads = true))
                    }
                } else if (lastBeat > stallStart) {
                    if (!gaveUp) {
                        queue(stallReport(stallId, "over", lastBeat - stallStart, samples, withThreads = false))
                    }
                    stallStart = 0L
                } else if (!gaveUp) {
                    if (now >= nextSample && samples.length() < MAX_SAMPLES) {
                        samples.put(sample(since))
                        nextSample = now + SAMPLE_MS
                    }
                    if (since >= GIVE_UP_MS) {
                        queue(stallReport(stallId, "still stuck", since, samples, withThreads = true))
                        gaveUp = true
                    }
                }
            } catch (_: Throwable) {
                // Never let the watchdog die; the next beat tries again.
            }
        }
    }

    private fun sample(stuckMs: Long): JSONObject = JSONObject()
        .put("stuckMs", stuckMs)
        .put("stack", stackText(Looper.getMainLooper().thread.stackTrace, 40))

    private fun stallReport(
        stallId: String,
        state: String,
        stuckMs: Long,
        samples: JSONArray,
        withThreads: Boolean,
    ): JSONObject {
        val runtime = Runtime.getRuntime()
        val report = baseReport("stall")
            .put("stall", stallId)
            .put("state", state)
            .put("stuckMs", stuckMs)
            .put("runMs", SystemClock.uptimeMillis() - startedAt)
            .put("importance", importance())
            .put("javaHeapMb", (runtime.totalMemory() - runtime.freeMemory()) / (1024 * 1024))
            .put("nativeHeapMb", Debug.getNativeHeapAllocatedSize() / (1024 * 1024))
            .put("trail", readTail(trailFile, TRAIL_MAX_CHARS))
            .put("samples", JSONArray(samples.toString()))
        if (withThreads) report.put("busyThreads", busyThreads())
        return report
    }

    /** Running threads other than main, with their top frames. */
    private fun busyThreads(): JSONArray {
        val out = JSONArray()
        val mainThread = Looper.getMainLooper().thread
        val self = Thread.currentThread()
        for ((thread, stack) in Thread.getAllStackTraces()) {
            if (thread == mainThread || thread == self) continue
            if (thread.state != Thread.State.RUNNABLE) continue
            // Idle loopers sit RUNNABLE in nativePollOnce: not busy.
            if (stack.isEmpty() || stack[0].methodName == "nativePollOnce") continue
            out.put(JSONObject().put("name", thread.name).put("stack", stackText(stack, 8)))
            if (out.length() >= 16) break
        }
        return out
    }

    private fun importance(): Int = try {
        val info = ActivityManager.RunningAppProcessInfo()
        ActivityManager.getMyMemoryState(info)
        info.importance
    } catch (_: Throwable) {
        -1
    }

    // ---- the previous run ---------------------------------------------------

    private fun reportPreviousRun(previousTrail: String) {
        try {
            val exits = exitReasons()
            val reported = reportedExitMs()
            val newExits = exits.filter { it.optLong("timestamp") > reported }
            val trigger = newExits.any { it.optInt("reason") in REPORTED_REASONS }
            val stalled = STALL_LINE.findAll(previousTrail)
                .any { (it.groupValues[1].toLongOrNull() ?: 0L) >= 2_000L }
            if (trigger || stalled) {
                val list = JSONArray()
                for (e in exits) list.put(exitJson(e))
                queue(
                    baseReport("previous run")
                        .put("previousTrail", previousTrail)
                        .put("exits", list),
                    sendNow = false,
                )
            }
            val newest = exits.maxOfOrNull { it.optLong("timestamp") } ?: 0L
            if (newest > reported) {
                prefs.edit().putLong(KEY_REPORTED_EXIT, newest).apply()
            }
        } catch (_: Throwable) {
        }
    }

    /** The marker FreezeWatch kept in 1.0.26, then ours. */
    private fun reportedExitMs(): Long {
        if (prefs.contains(KEY_REPORTED_EXIT)) return prefs.getLong(KEY_REPORTED_EXIT, 0L)
        return try {
            app.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
                .getLong("flutter.freeze_watch_reported_exit_ms", 0L)
        } catch (_: Throwable) {
            0L
        }
    }

    private fun exitReasons(): List<JSONObject> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return emptyList()
        val am = app.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
        return am.getHistoricalProcessExitReasons(app.packageName, 0, 5).map { info ->
            val e = JSONObject()
                .put("reason", info.reason)
                .put("timestamp", info.timestamp)
                .put("description", info.description ?: JSONObject.NULL)
                .put("pssKb", info.pss)
                .put("rssKb", info.rss)
                .put("importance", info.importance)
            if (info.reason == ApplicationExitInfo.REASON_ANR) {
                readAnrTrace(info)?.let { e.put("trace", it) }
            }
            e
        }
    }

    private fun exitJson(e: JSONObject): JSONObject {
        val out = JSONObject()
            .put("reason", e.optInt("reason"))
            .put("reasonName", reasonName(e.optInt("reason")))
            .put("at", iso(e.optLong("timestamp")))
            .put("description", e.opt("description") ?: JSONObject.NULL)
            .put("pssKb", e.optLong("pssKb"))
            .put("rssKb", e.optLong("rssKb"))
            .put("importance", e.optInt("importance"))
        val trace = e.optString("trace", "")
        if (trace.isNotEmpty()) out.put("mainThread", mainThreadSection(trace))
        return out
    }

    private fun readAnrTrace(info: ApplicationExitInfo): String? = try {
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
    } catch (_: Throwable) {
        null
    }

    /** The trace's header and its `"main"` thread section, capped. */
    private fun mainThreadSection(trace: String): String {
        val start = trace.indexOf("\n\"main\"")
        if (start < 0) return trace.take(ANR_MAIN_MAX_CHARS)
        var end = trace.indexOf("\n\n\"", start + 1)
        if (end < 0) end = trace.length
        val header = trace.substring(0, minOf(1500, start))
        val section = trace.substring(start, minOf(end, start + ANR_MAIN_MAX_CHARS))
        return "$header\n...\n$section"
    }

    // ---- sending --------------------------------------------------------------

    private fun baseReport(kind: String): JSONObject = JSONObject()
        .put("kind", kind)
        .put("id", reportId)
        .put("package", app.packageName)
        .put("app", appVersion())
        .put("model", "${Build.MANUFACTURER} ${Build.MODEL}")
        .put("android", Build.VERSION.RELEASE)
        .put("sdk", Build.VERSION.SDK_INT)
        .put("sentAt", iso(System.currentTimeMillis()))

    /** Saves [report] to the outbox, then posts it (unless [sendNow] is off). */
    private fun queue(report: JSONObject, sendNow: Boolean = true) {
        val file = try {
            outbox.mkdirs()
            File(outbox, "${System.currentTimeMillis()}-${UUID.randomUUID().toString().take(6)}.json").also {
                it.writeText(JSONObject().put("reports", JSONArray().put(report)).toString())
            }
        } catch (_: Throwable) {
            null
        }
        trimOutbox()
        if (!sendNow) return
        sender.execute {
            if (file != null) {
                // Oldest first, so reports made offline go out with this one.
                flushOutbox()
            } else {
                post(JSONObject().put("reports", JSONArray().put(report)).toString())
            }
        }
    }

    private fun trimOutbox() {
        val files = outbox.listFiles()?.sortedBy { it.name } ?: return
        for (f in files.dropLast(OUTBOX_MAX)) f.delete()
    }

    /**
     * Sends everything waiting, oldest first: 1.0.26's `diag/pending.json`,
     * then the outbox. Stops at the first failure (offline: one timeout,
     * not one per file); the rest waits for the next report or start.
     */
    private fun flushOutbox() {
        val legacy = File(diagDir, "pending.json")
        if (legacy.exists()) {
            val body = try {
                JSONObject().put("reports", JSONArray(legacy.readText())).toString()
            } catch (_: Throwable) {
                null
            }
            if (body == null) {
                legacy.delete()
            } else if (post(body) != null) {
                legacy.delete()
            } else {
                return
            }
        }
        for (f in outbox.listFiles()?.sortedBy { it.name } ?: emptyList()) {
            if (!send(f)) return
        }
    }

    /** True when [file] is done with: delivered, refused for good, or unreadable. */
    private fun send(file: File): Boolean {
        if (!file.exists()) return true
        val body = try {
            file.readText()
        } catch (_: Throwable) {
            file.delete()
            return true
        }
        if (post(body) == null) return false
        file.delete()
        return true
    }

    /**
     * POSTs [body]; returns the status when the server answered for good
     * (2xx, or 4xx: a report it refuses would be refused again), else null.
     */
    private fun post(body: String): Int? = try {
        val conn = URL(ENDPOINT).openConnection() as HttpURLConnection
        try {
            conn.requestMethod = "POST"
            conn.connectTimeout = 15_000
            conn.readTimeout = 15_000
            conn.doOutput = true
            conn.setRequestProperty("content-type", "application/json")
            val bytes = body.toByteArray(Charsets.UTF_8)
            conn.setFixedLengthStreamingMode(bytes.size)
            conn.outputStream.use { it.write(bytes) }
            val code = conn.responseCode
            if (code in 200..499) code else null
        } finally {
            conn.disconnect()
        }
    } catch (_: Throwable) {
        null
    }

    // ---- helpers ----------------------------------------------------------------

    private fun loadReportId(): String {
        prefs.getString(KEY_ID, null)?.let { return it }
        val fromDart = try {
            app.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
                .getString("flutter.freeze_watch_id", null)
        } catch (_: Throwable) {
            null
        }
        val id = fromDart ?: "${System.currentTimeMillis()}-${UUID.randomUUID().toString().take(8)}"
        prefs.edit().putString(KEY_ID, id).apply()
        return id
    }

    private fun appVersion(): String = try {
        val info = app.packageManager.getPackageInfo(app.packageName, 0)
        val code = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            info.longVersionCode
        } else {
            @Suppress("DEPRECATION")
            info.versionCode.toLong()
        }
        "${info.versionName}+$code"
    } catch (_: Throwable) {
        "?"
    }

    private fun readTail(file: File, maxChars: Int): String = try {
        if (file.exists()) file.readText().takeLast(maxChars) else ""
    } catch (_: Throwable) {
        ""
    }

    private fun stackText(stack: Array<StackTraceElement>, maxFrames: Int): String =
        stack.take(maxFrames).joinToString("\n") { "at $it" }

    private fun iso(ms: Long): String {
        val format = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US)
        format.timeZone = TimeZone.getTimeZone("UTC")
        return format.format(Date(ms))
    }
}
