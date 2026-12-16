package xyz.block.buzz.mobile

import android.app.PendingIntent
import android.os.Handler
import android.os.Looper
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import android.Manifest
import android.os.Build
import android.os.SystemClock
import android.service.notification.StatusBarNotification
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.StandardMethodCodec
import java.nio.ByteBuffer
import org.junit.After
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlin.test.fail

/**
 * The generic notification against the real notification manager and the
 * saved record of what it waits on: a card kept for a lost message survives
 * later wakes, one the user cleared stays cleared, one waiting on a
 * community stays until a wake reads that community or the app has been
 * open and connected to it. A report during a wake removes its own card
 * and suppresses further generic posts, even for failed communities or
 * a lost message. An earlier wake's card still waits on its failed
 * communities. Only a generic alert from the same wake silences its
 * conversations; a later wake alerts.
 */
@RunWith(AndroidJUnit4::class)
class WakeNotifierGenericTest {
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val manager = NotificationManagerCompat.from(context)
    private var clock = 1_000L
    private val pending = PendingGenericStore(context) { clock }
    private val notifier = WakeNotifier(context, pending)

    @Before fun setUp() {
        if (Build.VERSION.SDK_INT >= 33) {
            InstrumentationRegistry.getInstrumentation().uiAutomation
                .grantRuntimePermission(context.packageName, Manifest.permission.POST_NOTIFICATIONS)
        }
        notifier.createChannels()
        manager.cancelAll()
        pending.clear()
    }

    @After fun tearDown() {
        manager.cancelAll()
        pending.clear()
    }

    @Test fun lostGenericJourney() {
        // A clean wake clears an unmarked generic, as before.
        notifier.postGeneric()
        awaitGeneric(Generic.SHOWING)
        notifier.cancelGeneric()
        awaitGeneric(Generic.NONE)
        assertNull(pending.read())

        // A wake that could read neither of two communities leaves the card
        // waiting on both.
        notifier.postGeneric(failedCommunityIds = setOf(FIRST, SECOND))
        val waiting = awaitGeneric(Generic.SHOWING)
        assertEquals(expectedRecord(1_000, setOf(FIRST, SECOND)), pending.read())

        // A later wake reads the first and still can't read the second: the
        // card stays, waiting on the second alone.
        clock = 2_000
        assertTrue(notifier.cancelGeneric(setOf(SECOND)))
        drain()
        assertEquals(Generic.SHOWING, generic())
        assertEquals(expectedRecord(1_000, setOf(SECOND)), pending.read())

        // So does a wake that can't say which communities it missed.
        assertTrue(notifier.cancelGeneric(null))
        drain()
        assertEquals(Generic.SHOWING, generic())

        // A later wake's 2-second card re-posts it. A new store, as a new
        // process has, still knows what it waits on and when it first showed.
        paceUpdate()
        notifier.postGeneric()
        awaitRepost(waiting, Generic.SHOWING)
        assertEquals(
            expectedRecord(1_000, setOf(SECOND)),
            PendingGenericStore(context).read(),
        )

        // That wake's result then names what it could not read.
        notifier.genericWaitsOn(setOf(SECOND, THIRD))
        assertEquals(expectedRecord(1_000, setOf(SECOND, THIRD)), pending.read())

        // A wake that reads both removes the card, though it fails to read a
        // community the card was not waiting on.
        assertFalse(notifier.cancelGeneric(setOf(FIRST)))
        awaitGeneric(Generic.NONE)
        assertNull(pending.read())

        // The user opens the app from a card that is waiting, which removes
        // it, and the app does not connect. The next one is a new card: it
        // waits on nothing the earlier one did, from its own time.
        notifier.postGeneric(failedCommunityIds = setOf(FIRST))
        awaitGeneric(Generic.SHOWING)
        clearGeneric()
        awaitGeneric(Generic.NONE)
        clock = 3_000
        notifier.postGeneric()
        awaitGeneric(Generic.SHOWING)
        assertEquals(expectedRecord(3_000, emptySet()), pending.read())
        assertFalse(notifier.cancelGeneric(setOf(FIRST)))
        awaitGeneric(Generic.NONE)

        // The app is opened and connects to one of two communities a card
        // waits on: the card stays for the other. Connecting to a community
        // it does not wait on changes nothing. Connecting to the other
        // removes it.
        clock = 4_000
        notifier.postGeneric(failedCommunityIds = setOf(FIRST, SECOND))
        awaitGeneric(Generic.SHOWING)
        assertTrue(notifier.seenInForeground(FIRST))
        assertTrue(notifier.seenInForeground(THIRD))
        drain()
        assertEquals(Generic.SHOWING, generic())
        assertEquals(expectedRecord(4_000, setOf(SECOND)), pending.read())
        clock = 4_200
        assertFalse(notifier.seenInForeground(SECOND))
        awaitGeneric(Generic.NONE)
        assertNull(pending.read())

        // An earlier, finished wake's card waits on both communities. A
        // report for the first during a new wake leaves the second waiting,
        // even when that wake finishes without posting a card of its own.
        notifier.postGeneric(failedCommunityIds = setOf(FIRST, SECOND))
        awaitGeneric(Generic.SHOWING)
        assertTrue(notifier.seenInForeground(FIRST))
        notifier.finishForegroundWake(postedThisWake = false, failedCommunityIds = setOf(SECOND))
        drain()
        assertEquals(Generic.SHOWING, generic())
        assertEquals(expectedRecord(4_200, setOf(SECOND)), pending.read())
        assertFalse(notifier.seenInForeground(SECOND))
        awaitGeneric(Generic.NONE)
        assertNull(pending.read())

        // A card that can't name what it waits on goes on any report,
        // unlike a named card waiting on an unrelated community above.
        notifier.postGeneric()
        awaitGeneric(Generic.SHOWING)
        assertFalse(notifier.seenInForeground(THIRD))
        awaitGeneric(Generic.NONE)
        assertNull(pending.read())

        // Any report during a wake suppresses its own generic, whatever
        // communities the result failed to read or could not name. Exercise
        // both a wake's showing card and a result before its first post.
        for (postedThisWake in listOf(true, false)) {
            for (failed in listOf(setOf(FIRST, SECOND), setOf(SECOND), null)) {
                clock = 4_500
                if (postedThisWake) {
                    paceUpdate()
                    assertEquals(
                        GenericPost(
                            posted = true,
                            alerted = notifier.channelCanAlert(WakeNotifier.OTHER_CHANNEL),
                            created = true,
                        ),
                        notifier.standIn(failed, seenInForeground = false, postedThisWake = false),
                    )
                    awaitGeneric(Generic.SHOWING)
                }
                assertEquals(
                    postedThisWake && (failed?.contains(SECOND) == true),
                    notifier.seenInForeground(FIRST),
                )
                // Do not wait for Android to apply the cancel: the result
                // must not use a possibly stale visible card to post again.
                assertEquals(
                    GenericPost(posted = false, alerted = false),
                    notifier.standIn(failed, seenInForeground = true, postedThisWake = postedThisWake),
                )
                assertNull(pending.read())
                awaitGeneric(Generic.NONE)
                drain()
                assertEquals(Generic.NONE, generic())
            }
        }

        // With no report from the app, a 2-second card that is gone at the
        // result was cleared by the user, and is not posted again. Its
        // record waits on what the wake could not read. Naming that posts
        // nothing, so it alerts for nothing, and the record keeps the time
        // the card first showed.
        clock = 4_700
        assertTrue(notifier.standIn(null, seenInForeground = false, postedThisWake = false).posted)
        awaitGeneric(Generic.SHOWING)
        clearGeneric()
        awaitGeneric(Generic.NONE)
        assertEquals(
            GenericPost(posted = true, alerted = false),
            notifier.standIn(setOf(SECOND), seenInForeground = false, postedThisWake = true),
        )
        drain()
        assertEquals(Generic.NONE, generic())
        assertEquals(expectedRecord(4_700, setOf(SECOND)), pending.read())
        assertFalse(notifier.cancelGeneric())
        assertNull(pending.read())

        // The 2-second card is still up when the result reports a lost
        // message: it is kept, and later clean wakes leave it.
        notifier.postGeneric()
        val timerCard = awaitGeneric(Generic.SHOWING)
        paceUpdate()
        assertTrue(notifier.keepGeneric(shownThisWake = true, silent = true).posted)
        awaitRepost(timerCard, Generic.LOST)
        assertFalse(notifier.cancelGeneric())
        drain()
        assertEquals(Generic.LOST, generic())
        assertNull(pending.read())

        // A later wake's 2-second card re-posts it and keeps the mark.
        val kept = activeGeneric()!!
        paceUpdate()
        notifier.postGeneric()
        awaitRepost(kept, Generic.LOST)

        // The user clears it.
        clearGeneric()
        awaitGeneric(Generic.NONE)

        // The user clears the 2-second card before the result reports a lost
        // message: it is not posted again.
        notifier.postGeneric()
        awaitGeneric(Generic.SHOWING)
        clearGeneric()
        awaitGeneric(Generic.NONE)
        assertFalse(notifier.keepGeneric(shownThisWake = true, silent = true).posted)
        drain()
        assertEquals(Generic.NONE, generic())

        // A swipe's callback, unlike Android's visible list, is definitive.
        // Keep the old token and send it after a different-generation card exists.
        notifier.postGeneric(failedCommunityIds = setOf(FIRST))
        val firstCard = requireNotNull(awaitGeneric(Generic.SHOWING))
        val firstGeneration = requireNotNull(pending.read()).generation
        val oldDelete = requireNotNull(firstCard.notification.deleteIntent)
        sendDelete(oldDelete)
        assertNull(pending.read())
        // Sending a delete intent simulates the callback, not Android's swipe cancel.
        // Leave the card visible to exercise the stale-positive list path.
        assertEquals(GenericPost(false, false), notifier.keepGeneric(true, true, dismissed = true))
        assertEquals(
            GenericPost(false, false),
            notifier.standIn(setOf(SECOND), false, true, dismissed = true),
        )
        assertNull(pending.read())
        clearGeneric()
        awaitGeneric(Generic.NONE)
        notifier.postGeneric(failedCommunityIds = setOf(SECOND))
        awaitGeneric(Generic.SHOWING)
        val nextRecord = requireNotNull(pending.read())
        assertTrue(nextRecord.generation > firstGeneration)
        sendDelete(oldDelete)
        assertEquals(nextRecord, pending.read())
        // A later wake's messages and its own card are not suppressed.
        assertTrue(notifier.postConversations(listOf(message("after-swipe", "after-swipe", clock)), emptyMap(), false))
        assertFalse(postedSilently("after-swipe", messages = 1))
        notifier.cancelGeneric()
        awaitGeneric(Generic.NONE)

        // A report during the wake also suppresses a lost-message result,
        // even if another community failed. Named records may still have
        // a visible card after the report; unnamed ones may have a cancel
        // in flight. Neither is kept or restored, and a wake with no own
        // card posts nothing either.
        for (shownThisWake in listOf(true, false)) {
            for (failed in listOf(setOf(FIRST, SECOND), setOf(SECOND), null)) {
                clock += 100
                if (shownThisWake) {
                    paceUpdate()
                    assertTrue(notifier.postGeneric(failedCommunityIds = failed).created)
                    awaitGeneric(Generic.SHOWING)
                }
                assertEquals(
                    shownThisWake && (failed?.contains(SECOND) == true),
                    notifier.seenInForeground(FIRST),
                )
                // The result follows the report immediately, before waiting
                // for the notification service to apply any cancel.
                assertEquals(
                    GenericPost(posted = false, alerted = false),
                    notifier.keepGeneric(
                        shownThisWake = shownThisWake,
                        silent = false,
                        failedCommunityIds = failed,
                        seenInForeground = true,
                    ),
                )
                assertNull(pending.read())
                awaitGeneric(Generic.NONE)
                drain()
                assertEquals(Generic.NONE, generic())
            }
        }

        // Nothing posted this wake yet: the kept card is posted, and tries to alert.
        assertEquals(
            GenericPost(
                posted = true,
                alerted = notifier.channelCanAlert(WakeNotifier.OTHER_CHANNEL),
                created = true,
            ),
            notifier.keepGeneric(shownThisWake = false, silent = false),
        )
        awaitGeneric(Generic.LOST)

        // A named lost card stays on an unrelated report and goes once
        // the app connects to the last community its record waits on.
        paceUpdate()
        assertTrue(
            notifier.keepGeneric(shownThisWake = false, silent = true, failedCommunityIds = setOf(FIRST)).posted,
        )
        assertEquals(setOf(FIRST), pending.read()?.failedCommunityIds)
        assertTrue(notifier.seenInForeground(SECOND))
        drain()
        assertEquals(Generic.LOST, generic())
        assertFalse(notifier.seenInForeground(FIRST))
        awaitGeneric(Generic.NONE)
        assertNull(pending.read())

        // A clean later wake leaves the lost card but clears its record.
        // With no named record left, even an unrelated report removes it;
        // the original failed-community provenance is not retained.
        paceUpdate()
        assertTrue(
            notifier.keepGeneric(shownThisWake = false, silent = true, failedCommunityIds = setOf(FIRST)).posted,
        )
        awaitGeneric(Generic.LOST)
        assertFalse(notifier.cancelGeneric())
        drain()
        assertEquals(Generic.LOST, generic())
        assertNull(pending.read())
        assertFalse(notifier.seenInForeground(SECOND))
        awaitGeneric(Generic.NONE)
        assertNull(pending.read())

        // Keep these fresh posts after the last generic update: their burst
        // raises the package enqueue rate and can make Android drop updates.
        clearGeneric()
        awaitGeneric(Generic.NONE)
        pending.clear()
        assertNull(pending.read())

        // A wake's own generic alert, when allowed, silences its result. A card
        // that did not alert does not, and an earlier wake's card never does.
        // Alert expectations follow the device's current channel, permission
        // and DND settings; creating a channel does not reset user choices.
        // Timestamps do not affect that decision, including late delivery
        // and a sender whose clock is behind.
        data class Result(val why: String, val genericSilent: Boolean, val sameWake: Boolean)
        val rows = listOf(
            Result("this wake tries to alert", genericSilent = false, sameWake = true),
            Result("this wake posted silently", genericSilent = true, sameWake = true),
            Result("a later wake after an attempted alert", genericSilent = false, sameWake = false),
            Result("a later wake after a silent card", genericSilent = true, sameWake = false),
        )
        for ((index, row) in rows.withIndex()) {
            clock = System.currentTimeMillis()
            val postingWake = WakeGenericState()
            val genericCanAlert = notifier.channelCanAlert(WakeNotifier.OTHER_CHANNEL)
            val conversationCanAlert = notifier.channelCanAlert(WakeCategory.DIRECT_MESSAGE.channelId)
            val genericAlerted = notifier.postGeneric(silent = row.genericSilent, failedCommunityIds = setOf(FIRST)).alerted
            postingWake.posted(genericAlerted)
            awaitGeneric(Generic.SHOWING)
            assertEquals(!row.genericSilent && genericCanAlert, genericAlerted, row.why)
            val conversation = "result-$index"
            val resultWake = if (row.sameWake) postingWake else WakeGenericState()
            val silent = resultWake.alerted
            val alerted = notifier.postConversations(
                listOf(
                    message("$index-a", conversation, clock - 60_000),
                    message("$index-b", conversation, clock),
                    message("$index-c", conversation, clock + 1),
                ),
                emptyMap(),
                silent = silent,
                checkAlerts = true,
            )
            assertEquals(!silent && conversationCanAlert, alerted, row.why)
            // A blocked DM channel has no card to inspect. Silent but visible
            // DMs still exercise group behavior, including under DND.
            val conversationCanShow = manager.areNotificationsEnabled() &&
                (manager.getNotificationChannelCompat(WakeCategory.DIRECT_MESSAGE.channelId)?.importance
                    ?: NotificationManagerCompat.IMPORTANCE_NONE) > NotificationManagerCompat.IMPORTANCE_NONE
            if (conversationCanShow) {
                assertEquals(silent, postedSilently(conversation, messages = 3), row.why)
            }
            notifier.cancelGeneric()
            awaitGeneric(Generic.NONE)
        }
    }

    @Test fun refreshedCardStaysWithTheEarlierWakeThroughThePluginAndRun() {
        // Drive the real timer, plugin handler, result and finish on the main
        // thread. Reflection avoids starting a Flutter engine or waiting for
        // wall-clock timers; only the transport/engine boundary is omitted.
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val runClass = Class.forName("xyz.block.buzz.mobile.PushWake\$Run")
        val constructor = runClass.getDeclaredConstructor(android.content.Context::class.java).apply {
            isAccessible = true
        }
        val activeRun = PushWake::class.java.getDeclaredField("run").apply { isAccessible = true }
        val timer = runClass.getDeclaredField("genericCheck").apply { isAccessible = true }
        val result = runClass.getDeclaredMethod("handleResult", Any::class.java).apply { isAccessible = true }
        val finish = runClass.getDeclaredMethod("finish", String::class.java).apply { isAccessible = true }
        val messenger = ReportMessenger()
        lateinit var plugin: PushNotificationOpenPlugin
        instrumentation.runOnMainSync {
            plugin = PushNotificationOpenPlugin(context, messenger, isForeground = { true })
        }
        try {
            // Both ordinary and lost earlier cards survive A's report after
            // the timer, remain if B fails, and settle normally if B answers.
            // A lost card with no remaining record stays until another report.
            for (lost in listOf(false, true)) {
                for (bFails in listOf(true, false)) {
                    paceUpdate()
                    notifier.postGeneric(lost = lost, failedCommunityIds = setOf(SECOND))
                    val original = awaitGeneric(if (lost) Generic.LOST else Generic.SHOWING)!!
                    val record = pending.read()
                    lateinit var current: Any
                    instrumentation.runOnMainSync {
                        current = constructor.newInstance(context)
                        activeRun.set(null, current)
                    }
                    try {
                        paceUpdate()
                        instrumentation.runOnMainSync { (timer.get(current) as Runnable).run() }
                        awaitRepost(original, if (lost) Generic.LOST else Generic.SHOWING)
                        assertEquals(record, pending.read())
                        instrumentation.runOnMainSync { messenger.report(FIRST) }
                        drain()
                        assertEquals(if (lost) Generic.LOST else Generic.SHOWING, generic())
                        assertEquals(record, pending.read())
                        instrumentation.runOnMainSync {
                            result.invoke(current, mapOf(
                                "notifications" to emptyList<Any>(),
                                "failedCommunityIds" to if (bFails) listOf(SECOND) else emptyList<String>(),
                                "incomplete" to bFails,
                                "unreported" to lost,
                            ))
                            finish.invoke(current, "test_result")
                        }
                        drain()
                        assertEquals(if (bFails) record else null, pending.read())
                        assertEquals(if (bFails || lost) {
                            if (lost) Generic.LOST else Generic.SHOWING
                        } else Generic.NONE, generic())
                    } finally {
                        instrumentation.runOnMainSync { finish.invoke(current, "test_cleanup") }
                    }
                    instrumentation.runOnMainSync { messenger.report(SECOND) }
                    awaitGeneric(Generic.NONE)
                    assertNull(pending.read())
                }
            }
            // In contrast, a card actually created by this timer belongs to
            // this wake and goes immediately, even for an unrelated report.
            lateinit var current: Any
            instrumentation.runOnMainSync {
                current = constructor.newInstance(context)
                activeRun.set(null, current)
            }
            try {
                paceUpdate()
                instrumentation.runOnMainSync { (timer.get(current) as Runnable).run() }
                awaitGeneric(Generic.SHOWING)
                instrumentation.runOnMainSync {
                    messenger.report(FIRST)
                    result.invoke(current, mapOf(
                        "notifications" to emptyList<Any>(),
                        "failedCommunityIds" to listOf(SECOND),
                        "incomplete" to true,
                        "unreported" to true,
                    ))
                    finish.invoke(current, "test_result")
                }
                awaitGeneric(Generic.NONE)
                assertNull(pending.read())
            } finally {
                instrumentation.runOnMainSync { finish.invoke(current, "test_cleanup") }
            }
        } finally {
            instrumentation.runOnMainSync {
                plugin.dispose()
                activeRun.set(null, null)
            }
        }
    }

    private class ReportMessenger : BinaryMessenger {
        private var handler: BinaryMessenger.BinaryMessageHandler? = null

        fun report(communityId: String) {
            val message = StandardMethodCodec.INSTANCE.encodeMethodCall(
                MethodCall("communitySeenInForeground", mapOf("communityId" to communityId)),
            )
            message.flip()
            var replied = false
            handler!!.onMessage(message) { response ->
                response!!.flip()
                assertEquals(true, StandardMethodCodec.INSTANCE.decodeEnvelope(response))
                replied = true
            }
            assertTrue(replied)
        }

        override fun send(channel: String, message: ByteBuffer?) = Unit
        override fun send(channel: String, message: ByteBuffer?, callback: BinaryMessenger.BinaryReply?) = Unit
        override fun setMessageHandler(channel: String, handler: BinaryMessenger.BinaryMessageHandler?) {
            assertEquals("buzz/push", channel)
            this.handler = handler
        }
    }

    /** Existing journey assertions focus on waiting; the delete steps check identity. */
    private fun expectedRecord(time: Long, failed: Set<String>) =
        PendingGeneric(time, failed, generation = requireNotNull(pending.read()).generation)

    /** PendingIntent completion waits for the receiver, not the notification service. */
    private fun sendDelete(intent: PendingIntent) {
        val delivered = CountDownLatch(1)
        intent.send(
            context,
            0,
            null,
            { _, _, _, _, _ -> delivered.countDown() },
            Handler(Looper.getMainLooper()),
        )
        assertTrue(delivered.await(5, TimeUnit.SECONDS), "delete receiver completed")
    }

    private enum class Generic { NONE, SHOWING, LOST }

    private companion object {
        const val FIRST = "community-1"
        const val SECOND = "community-2"
        const val THIRD = "community-3"
    }

    private fun message(id: String, conversation: String, createdAtMillis: Long) = WakeNotification(
        eventId = id.padEnd(64, '0'),
        createdAtMillis = createdAtMillis,
        title = "Sender",
        body = "hello $id",
        conversationId = "$FIRST:$conversation",
        conversationTitle = null,
        category = WakeCategory.DIRECT_MESSAGE,
        target = mapOf("communityId" to FIRST, "channelId" to conversation, "eventId" to id.padEnd(64, '0')),
    )

    /**
     * Whether the conversation's notification was posted so as not to alert,
     * once it shows that many [messages]: the count tells a new post from the
     * one it replaced.
     */
    private fun postedSilently(conversation: String, messages: Int): Boolean {
        fun posted() = manager.activeNotifications.firstOrNull { it.tag == "conversation:$FIRST:$conversation" }
        fun shown(): Int? = posted()?.let {
            NotificationCompat.MessagingStyle.extractMessagingStyleFromNotification(it.notification)?.messages?.size
        }
        await("$conversation to show $messages messages") { shown() == messages }
        // Only a group's summary alerts, and conversations have none.
        return NotificationCompat.getGroupAlertBehavior(posted()!!.notification) ==
            NotificationCompat.GROUP_ALERT_SUMMARY
    }

    // As a swipe or tap does: the platform cancels the card, not the handler.
    private fun clearGeneric() = manager.cancel("generic", 2)

    // The notification service applies posts and cancels asynchronously, so
    // each step waits, within a bound, for the state it expects.
    private fun awaitGeneric(expected: Generic): StatusBarNotification? {
        await("generic $expected, was ${generic()}") { generic() == expected }
        return activeGeneric()
    }

    // Waits for a new post of the card and returns it, so the state read is
    // the re-post's and not the record it replaced.
    private fun awaitRepost(previous: StatusBarNotification?, expected: Generic): StatusBarNotification {
        var reposted: StatusBarNotification? = null
        await("a re-post of the generic") {
            reposted = activeGeneric()?.takeIf { it.postTime != previous?.postTime }
            reposted != null
        }
        assertEquals(expected, generic())
        return reposted!!
    }

    // Android silently drops an update to a showing card while the app
    // posts faster than max_notification_enqueue_rate (5 a second), and the
    // estimate carries over between runs. 700 ms with no post keeps the
    // rate under that, so quick reruns don't shed the test's updates.
    private fun paceUpdate() = SystemClock.sleep(700)

    // Before asserting that nothing changed: a barrier card posted and
    // cancelled after the step is applied after it too.
    private fun drain() {
        manager.notify(
            "barrier",
            3,
            NotificationCompat.Builder(context, WakeNotifier.OTHER_CHANNEL)
                .setSmallIcon(android.R.drawable.stat_notify_chat)
                .build(),
        )
        await("the barrier card") { manager.activeNotifications.any { it.tag == "barrier" } }
        manager.cancel("barrier", 3)
        await("the barrier card to clear") { manager.activeNotifications.none { it.tag == "barrier" } }
    }

    private fun await(what: String, condition: () -> Boolean) {
        val deadline = SystemClock.uptimeMillis() + 5_000
        while (!condition()) {
            if (SystemClock.uptimeMillis() > deadline) fail("timed out waiting for $what")
            Thread.sleep(20)
        }
    }

    private fun activeGeneric(): StatusBarNotification? {
        val active = manager.activeNotifications.filter { it.tag == "generic" && it.id == 2 }
        assertTrue(active.size <= 1)
        return active.firstOrNull()
    }

    private fun generic(): Generic {
        val card = activeGeneric() ?: return Generic.NONE
        return if (card.notification.extras.getBoolean("xyz.block.buzz.mobile.lost")) Generic.LOST else Generic.SHOWING
    }
}
