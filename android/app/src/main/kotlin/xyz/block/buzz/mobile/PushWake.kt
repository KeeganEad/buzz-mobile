package xyz.block.buzz.mobile

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import androidx.core.app.NotificationManagerCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.ProcessLifecycleOwner
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * Turns a push wake into notifications.
 *
 * A wake carries nothing about any message. When the app is in the foreground
 * the handler does nothing, since the running app already shows new messages.
 * Otherwise it starts the app's Dart code in a background engine, which reads
 * the relays and answers with every message worth a notification, and posts
 * them directly: the category, and so the channel the user may have silenced,
 * is known only after the fetch.
 *
 * If nothing has been posted after [GENERIC_AFTER_MS] the handler posts a
 * generic notification in the "Other" channel, which the result then replaces,
 * silently when that post alerted, or removes when it finds nothing. It does
 * not alert when the user has turned the "Other" channel off or down, and
 * the result's messages then alert as usual. It stays, beside any named ones,
 * when the result reports a message it lost track of, and while a community
 * it is waiting on still can't be read (see [PendingGenericStore]). A later
 * wake that reads the messages it was posted for posts them silently when
 * it alerted for them (see [WakeNotifier.postConversations]), or not at all
 * once the user has dismissed it (see [WakeNotifier.dismissedWakeArguments]).
 * Nor does a wake notify for a message the app was showing when it took the
 * notification over (see [WakeNotifier.seenWakeArguments]).
 * A wake that posts only such messages and could not read every community
 * posts the generic notification again, to alert: its push may be for a
 * message it could not read (see [PendingGeneric.standsInForWake]).
 * When the app is opened and takes the notification over while the wake is
 * still running, the wake waits again on the communities it could not read
 * and the app did not report, and posts the notification again for a
 * message it lost track of (see [seenInForeground]).
 * A watchdog ends the work at [WATCHDOG_MS] whatever Dart does, inside the
 * time FCM gives a handler, and leaves the generic notification when no
 * result came.
 *
 * One run exists per process. A wake that arrives while it runs is passed to
 * the Dart code, which folds it into the run in progress.
 */
internal object PushWake {
    private const val TAG = "BuzzPushWake"
    const val GENERIC_AFTER_MS = 2_000L
    const val WATCHDOG_MS = 8_000L

    /**
     * Watchdog time held back from Dart's lookup: its claim grace, the answer's
     * trip back and posting. A slow engine start then shortens the lookup
     * instead of letting the watchdog end it after messages were recorded as
     * shown but before they were posted.
     */
    const val RESULT_RESERVE_MS = 1_000L
    private const val ENTRYPOINT = "androidPushWakeMain"
    private const val CHANNEL = "buzz/push_wake"

    private val main = Handler(Looper.getMainLooper())

    // Main thread only.
    private var run: Run? = null

    /**
     * The app is on screen and connected to [communityId], and is taking the
     * generic notification over there (see [WakeNotifier.seenInForeground]).
     * That can remove the notification a wake posted before its result. A
     * wake still running remembers the community, and at its result waits
     * again on what it could not read and the app did not report (see
     * [WakeNotifier.standIn]), or posts the notification again when the
     * result reports a lost message (see [WakeNotifier.keepGeneric]). Call
     * it on the main thread.
     */
    fun seenInForeground(communityId: String) {
        run?.seenInForeground(communityId)
    }

    /**
     * Handles a wake and returns when it is handled, so the process stays
     * alive for it. Call it off the main thread, as FCM does.
     */
    fun handle(context: Context) {
        check(Looper.myLooper() != Looper.getMainLooper()) { "Handle a wake off the main thread" }
        val app = context.applicationContext
        val handled = CountDownLatch(1)
        main.post { begin(app, handled) }
        // The watchdog ends the run; the extra time covers only its own posting.
        handled.await(WATCHDOG_MS + 2_000, TimeUnit.MILLISECONDS)
    }

    private fun begin(context: Context, handled: CountDownLatch) {
        // Declined permission costs nothing else: nothing is fetched, the
        // app's own record of what it showed stays bounded, and a later grant
        // sees new messages.
        val foreground = ProcessLifecycleOwner.get().lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)
        // A confirmed age restriction skips the wake the same way, and also
        // keeps a run already going from posting (see WakeNotifier). The log
        // leaves it out: the system log must not reveal the age decision.
        if (foreground || AgeRestriction.isRestricted || !NotificationManagerCompat.from(context).areNotificationsEnabled()) {
            Log.i(TAG, "wake ignored foreground=$foreground")
            handled.countDown()
            return
        }
        val current = run
        if (current != null) {
            current.join(handled)
            return
        }
        Run(context).also {
            run = it
            it.join(handled)
            it.start()
        }
    }

    private class Run(private val context: Context) {
        private val startedAt = SystemClock.elapsedRealtime()
        private val notifier = WakeNotifier(context)
        private val waiting = mutableListOf<CountDownLatch>()
        private var engine: FlutterEngine? = null
        private var channel: MethodChannel? = null
        private var ready = false
        private var wakeQueued = true
        private var outstanding = 0
        private var answered = false
        private var genericShown = false
        // Whether a generic notification this wake posted alerted. One
        // posted silently, or in a channel the user has turned off or
        // down, did not, and then nothing this wake posts is silenced
        // for it.
        private var genericAlerted = false
        private var finished = false
        // The communities the app reported it was on screen and connected
        // to while this wake ran.
        private val seenCommunityIds = mutableSetOf<String>()
        // Uptime the generic notification is scheduled for; Dart is told the
        // time left until this same instant.
        private var genericAt = 0L
        private val genericCheck = Runnable {
            if (!answered) {
                log("generic_after_${GENERIC_AFTER_MS}ms")
                showGeneric()
            }
        }
        private val watchdog = Runnable { finish("watchdog") }

        private fun log(stage: String) =
            Log.i(TAG, "stage=$stage t=${SystemClock.elapsedRealtime() - startedAt}ms")

        fun seenInForeground(communityId: String) {
            seenCommunityIds += communityId
        }

        fun join(latch: CountDownLatch) {
            waiting += latch
            // Wakes before Dart is ready are covered by its first pass.
            if (ready) requestWake()
        }

        fun start() {
            log("wake")
            notifier.createChannels()
            genericAt = SystemClock.uptimeMillis() + GENERIC_AFTER_MS
            main.postAtTime(genericCheck, genericAt)
            main.postDelayed(watchdog, WATCHDOG_MS)
            try {
                val engine = FlutterEngine(context).also { engine = it }
                log("engine_created")
                channel = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL).also {
                    it.setMethodCallHandler { call, result ->
                        when (call.method) {
                            "ready" -> {
                                log("dart_ready")
                                ready = true
                                if (wakeQueued) {
                                    wakeQueued = false
                                    requestWake()
                                }
                                result.success(null)
                            }
                            else -> result.notImplemented()
                        }
                    }
                }
                engine.dartExecutor.executeDartEntrypoint(
                    DartExecutor.DartEntrypoint(
                        FlutterInjector.instance().flutterLoader().findAppBundlePath(),
                        ENTRYPOINT,
                    ),
                )
            } catch (error: Exception) {
                Log.e(TAG, "background engine failed to start", error)
                finish("engine_failed")
            }
        }

        private fun requestWake() {
            outstanding++
            val elapsed = SystemClock.elapsedRealtime() - startedAt
            val remaining = WATCHDOG_MS - RESULT_RESERVE_MS - elapsed
            val arguments = mutableMapOf<String, Any>("remainingMillis" to remaining.coerceAtLeast(0))
            // Dart keeps its avatar read inside the time before the generic
            // notification, while one is still to come.
            if (!answered && !genericShown) {
                arguments["genericMillis"] = (genericAt - SystemClock.uptimeMillis()).coerceAtLeast(0)
            }
            // Dart records the messages a dismissed generic notification
            // stood for, and leaves them out of its answer.
            arguments.putAll(notifier.dismissedWakeArguments())
            // And the messages the app was showing when it took a generic
            // notification over.
            arguments.putAll(notifier.seenWakeArguments())
            channel!!.invokeMethod(
                "wake",
                arguments,
                object : MethodChannel.Result {
                    override fun success(result: Any?) = answer { handleResult(result) }
                    override fun error(code: String, message: String?, details: Any?) =
                        answer {
                            Log.w(TAG, "dart wake failed: $code $message")
                            answered = true
                            showGeneric()
                        }
                    override fun notImplemented() = error("not_implemented", null, null)
                },
            )
        }

        private fun answer(handle: () -> Unit) {
            if (finished) return
            outstanding--
            try {
                handle()
            } catch (error: Exception) {
                // A result the handler can't read is a failed fetch, not a crash.
                Log.e(TAG, "unreadable wake result", error)
                answered = true
                if (!genericShown) showGeneric()
            }
            if (outstanding == 0) finish("done")
        }

        private fun handleResult(result: Any?) {
            val map = result as? Map<*, *> ?: throw IllegalArgumentException("Not a wake result")
            if (map["joined"] == true) return
            log("dart_result")
            val notifications = (map["notifications"] as List<*>).map { WakeNotification.fromDart(it) }
            val failed = failedCommunities(map)
            answered = true
            // Whether a conversation alerted. None does when each only shows
            // messages an earlier generic notification alerted for.
            var alerted = false
            if (notifications.isNotEmpty()) {
                val avatars = (map["avatars"] as? Map<*, *>).orEmpty().entries.mapNotNull { (key, png) ->
                    if (key is String && png is ByteArray) key to png else null
                }.toMap()
                alerted = notifier.postConversations(notifications, avatars, silent = genericAlerted)
                log("posted count=${notifications.size}")
            }
            when {
                // A message claimed but never returned can't be named, and no
                // later wake finds it, so the generic notification stands in
                // for it, beside any named ones, until the user clears it.
                // One this wake posted and the app has since taken over is
                // posted again for it.
                map["unreported"] == true -> {
                    val silent = genericAlerted || alerted
                    val kept = notifier.keepGeneric(genericShown, silent, failed, seenCommunityIds)
                    if (kept.posted) genericShown = true
                    if (kept.alerted) genericAlerted = true
                }
                // Nothing the wake found alerted and it could not read every
                // community, so the generic notification alerts for it,
                // whether or not one is showing already.
                PendingGeneric.standsInForWake(
                    incomplete = map["incomplete"] == true,
                    found = notifications.isNotEmpty(),
                    alerted = alerted,
                    postedThisWake = genericShown,
                ) -> showGeneric(failed)
                // A busy relay turned a community away, so it may have a
                // message no named notification covers. The generic stays,
                // silently, until a later wake reads that community.
                map["relayBusy"] == true -> showGeneric(failed, silent = true)
                else -> removeGeneric(failed)
            }
        }

        /**
         * The communities the result could not read, or null when it missed
         * some it can't name: a pass that failed before it looked anywhere
         * is incomplete and names none.
         */
        private fun failedCommunities(result: Map<*, *>): Set<String>? {
            val failed = (result["failedCommunityIds"] as List<*>).map { it as String }.toSet()
            return if (failed.isEmpty() && result["incomplete"] == true) null else failed
        }

        /**
         * [failed] are the communities the wake could not read, which the
         * generic notification then waits on, or null when the wake can't
         * say which it missed. It does not wait on one the app reported
         * while this wake ran, and is posted again when that report removed
         * it (see [WakeNotifier.standIn]).
         */
        private fun showGeneric(failed: Set<String>? = null, silent: Boolean = false) {
            val postedThisWake = genericShown
            // Set first, so a post that throws is not tried a second time.
            genericShown = true
            val standIn = notifier.standIn(failed, seenCommunityIds, postedThisWake, silent)
            if (!standIn.posted) genericShown = false
            if (standIn.alerted) genericAlerted = true
        }

        /**
         * Also clears the generic notification an earlier run left behind.
         * Either stays while a community it waits on is among [failed].
         */
        private fun removeGeneric(failed: Set<String>?) {
            if (!notifier.cancelGeneric(failed)) genericShown = false
        }

        private fun finish(why: String) {
            if (finished) return
            finished = true
            main.removeCallbacks(genericCheck)
            main.removeCallbacks(watchdog)
            // No result at all (watchdog, failed engine): the wake must not be silent.
            if (!answered) showGeneric()
            engine?.destroy()
            engine = null
            run = null
            waiting.forEach { it.countDown() }
            log("finished_$why")
        }
    }
}
