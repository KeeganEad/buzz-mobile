package xyz.block.buzz.mobile

import android.content.Context
import org.json.JSONObject
import java.io.File
import java.io.IOException
import java.util.UUID
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

/** Only fixed values cross into diagnostics, never the notification or a relay's error. */
internal enum class WakeOutcome(
    private val outcome: String,
    private val reason: String? = null,
    private val failure: String? = null,
) {
    SHOWN("shown"),
    NOTHING("nothing"),
    EXPIRED("generic", "expired"),
    NOT_QUERIED("generic", "notQueried"),
    UNSHOWABLE("generic", "unshowable"),
    TIMEOUT("generic", "relayFailed", "timeout"),
    AUTH_REFUSED("generic", "relayFailed", "authRefused"),
    OTHER("generic", "relayFailed", "other");

    fun record(receivedAt: Long, duration: Long): String = JSONObject()
        .put("v", 1)
        .put("received_at_ms", receivedAt)
        .put("duration_ms", duration)
        .put("outcome", outcome)
        .put("reason", reason)
        .put("failure", failure)
        .toString()

    companion object {
        fun fallback(result: Map<*, *>): WakeOutcome = when (result["failure"]) {
            "timeout" -> TIMEOUT
            "authRefused" -> AUTH_REFUSED
            "other" -> OTHER
            else -> NOT_QUERIED
        }
    }
}

/** One writer per process. Overload loses samples without delaying notifications. */
internal object WakeOutcomes {
    private const val LIMIT = 500

    private val writer = ThreadPoolExecutor(
        0, 1, 30, TimeUnit.SECONDS, ArrayBlockingQueue(LIMIT), ThreadPoolExecutor.DiscardPolicy(),
    )

    fun enqueue(context: Context, receivedAt: Long, duration: Long, outcome: WakeOutcome) {
        writer.execute { save(context.filesDir, receivedAt, duration, outcome) }
    }

    fun save(files: File, receivedAt: Long, duration: Long, outcome: WakeOutcome) {
        try {
            val directory = File(files, "push-wake-outcomes")
            if (!directory.isDirectory && !directory.mkdirs()) return
            val pending = File(directory, "pending")
            pending.writeText(outcome.record(receivedAt, duration))
            val name = receivedAt.toString().padStart(16, '0') + "-" + UUID.randomUUID() + ".json"
            // The app sees only complete files. The next write reuses any interrupted temp.
            val names = directory.list()?.filter { it.endsWith(".json") } ?: return
            if (names.size >= LIMIT) {
                for (old in names.sorted().take(names.size - LIMIT + 1)) {
                    val file = File(directory, old)
                    if (!file.delete() && file.exists()) return
                }
            }
            pending.renameTo(File(directory, name))
        } catch (_: IOException) {
            // Best effort, including when storage is full.
        } catch (_: SecurityException) {
            // A denied write must not fail delivery.
        }
    }
}
