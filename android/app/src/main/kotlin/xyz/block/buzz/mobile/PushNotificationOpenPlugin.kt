package xyz.block.buzz.mobile

import android.content.Context
import android.content.Intent
import androidx.core.app.NotificationManagerCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.ProcessLifecycleOwner
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * Hands the app a tapped push notification, through the channel iOS uses, so
 * it opens the conversation by the same deep-link handling.
 *
 * A tap that starts the app is held until Dart asks for it, since its handler
 * isn't installed yet. A tap while the app runs is delivered at once.
 *
 * The same channel carries the age gate's purge and restore, as on iOS, and
 * Dart's report that the app is on screen with a community's relay connected
 * (`communitySeenInForeground`), which hands the generic notification over to
 * the app and saves the time for later wakes (see
 * [WakeNotifier.seenInForeground]), and which a wake still
 * running hears of too (see [PushWake.seenInForeground]). Dart asks first
 * whether there is anything to hand over for that community
 * (`genericNotificationPending`, see [WakeNotifier.handsOverIn]), and when
 * there is not it neither reads the relay nor reports.
 *
 * [isForeground] says whether the app is on screen. Dart can't be trusted to
 * know: its lifecycle state reads as resumed until the platform says
 * otherwise, as it does on iOS after a launch in the background. While the
 * app is not on screen the question is answered with null and the report with
 * false, and Dart repeats both once the app is resumed.
 */
internal class PushNotificationOpenPlugin(
    context: Context,
    messenger: BinaryMessenger,
    private val isForeground: () -> Boolean = {
        ProcessLifecycleOwner.get().lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)
    },
) {
    private val notifications = NotificationManagerCompat.from(context.applicationContext)
    private val pendingGeneric = PendingGenericStore(context)
    private val wakeNotifier = WakeNotifier(context.applicationContext, pendingGeneric)
    private val channel = MethodChannel(messenger, "buzz/push")
    private var pending: Map<String, String>? = null

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "takePendingNotificationResponse" -> {
                    result.success(pending)
                    pending = null
                }
                "purgeAgeRestrictedNotifications" -> {
                    AgeRestriction.restrict {
                        notifications.cancelAll()
                        // The generic notification went too, with what it
                        // waited on and where the app took it over.
                        pendingGeneric.purge()
                    }
                    result.success(null)
                }
                "restoreAgeRestrictedNotifications" -> {
                    AgeRestriction.release()
                    result.success(null)
                }
                "genericNotificationPending" -> {
                    val communityId = (call.arguments as? Map<*, *>)?.get("communityId") as? String
                    when {
                        communityId.isNullOrEmpty() -> result.error(
                            "invalid_arguments",
                            "genericNotificationPending requires a communityId.",
                            null,
                        )
                        // Answers null, whatever is waiting: the app is
                        // showing nothing, so Dart must not record messages
                        // as shown. It asks again once the app is resumed.
                        !isForeground() -> result.success(null)
                        else -> result.success(wakeNotifier.handsOverIn(communityId))
                    }
                }
                "communitySeenInForeground" -> {
                    val communityId = (call.arguments as? Map<*, *>)?.get("communityId") as? String
                    when {
                        communityId.isNullOrEmpty() -> result.error(
                            "invalid_arguments",
                            "communitySeenInForeground requires a communityId.",
                            null,
                        )
                        // Answers false, having done nothing, so Dart
                        // reports again once the app is resumed.
                        !isForeground() -> result.success(false)
                        else -> {
                            // A wake still running is told first: this can
                            // remove the notification it posted, and its
                            // result has yet to say what it could not read.
                            PushWake.seenInForeground(communityId)
                            wakeNotifier.seenInForeground(communityId)
                            result.success(true)
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    /** The activity was started by [intent], which may be a notification tap. */
    fun onLaunch(intent: Intent?) {
        // Returning from recents replays the intent that first started the
        // activity, and that tap was already followed.
        if (intent != null && intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) return
        pending = NotificationOpen.arguments(intent) ?: pending
    }

    /** The running activity was brought forward by [intent]. */
    fun onNewIntent(intent: Intent) {
        val arguments = NotificationOpen.arguments(intent) ?: return
        channel.invokeMethod(
            "notificationOpened",
            arguments,
            object : MethodChannel.Result {
                override fun success(result: Any?) = Unit
                override fun error(code: String, message: String?, details: Any?) {
                    pending = arguments
                }
                override fun notImplemented() {
                    pending = arguments
                }
            },
        )
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
    }
}
