package xyz.block.buzz.mobile

import android.Manifest
import android.os.Build
import android.os.SystemClock
import android.service.notification.StatusBarNotification
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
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
 * open and connected to it. A wake still running when the app takes its
 * card over posts it again for the communities the app did not report,
 * and for a message it lost track of. Only a generic alert from the same
 * wake silences its conversations; a later wake alerts.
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
        assertEquals(PendingGeneric(1_000, setOf(FIRST, SECOND)), pending.read())

        // A later wake reads the first and still can't read the second: the
        // card stays, waiting on the second alone.
        clock = 2_000
        assertTrue(notifier.cancelGeneric(setOf(SECOND)))
        drain()
        assertEquals(Generic.SHOWING, generic())
        assertEquals(PendingGeneric(1_000, setOf(SECOND)), pending.read())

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
            PendingGeneric(1_000, setOf(SECOND)),
            PendingGenericStore(context).read(),
        )

        // That wake's result then names what it could not read.
        notifier.genericWaitsOn(setOf(SECOND, THIRD))
        assertEquals(PendingGeneric(1_000, setOf(SECOND, THIRD)), pending.read())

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
        assertEquals(PendingGeneric(3_000, emptySet()), pending.read())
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
        assertEquals(PendingGeneric(4_000, setOf(SECOND)), pending.read())
        clock = 4_200
        assertFalse(notifier.seenInForeground(SECOND))
        awaitGeneric(Generic.NONE)
        assertNull(pending.read())

        // A card that can't say what it waits on goes once the app has been
        // open and connected to any community.
        notifier.postGeneric()
        awaitGeneric(Generic.SHOWING)
        assertFalse(notifier.seenInForeground(FIRST))
        awaitGeneric(Generic.NONE)
        assertNull(pending.read())

        // A wake posts its 2-second card, which can't say yet what it waits
        // on. The app is opened and connects to the first community before
        // the wake's result, and takes the card over. The result then says
        // the wake could read neither community: the card is posted again,
        // without a second alert, waiting on the second alone. The wake
        // is told that its first post alerted and that the second did
        // not. The new record waits on the second community alone.
        clock = 4_500
        assertEquals(
            GenericPost(posted = true, alerted = true),
            notifier.standIn(null, emptySet(), postedThisWake = false),
        )
        awaitGeneric(Generic.SHOWING)
        assertFalse(notifier.seenInForeground(FIRST))
        awaitGeneric(Generic.NONE)
        clock = 4_600
        assertEquals(
            GenericPost(posted = true, alerted = false),
            notifier.standIn(setOf(FIRST, SECOND), setOf(FIRST), postedThisWake = true),
        )
        val postedAgain = awaitGeneric(Generic.SHOWING)!!
        assertEquals(
            NotificationCompat.GROUP_ALERT_SUMMARY,
            NotificationCompat.getGroupAlertBehavior(postedAgain.notification),
        )
        assertEquals(PendingGeneric(4_600, setOf(SECOND)), pending.read())

        // The app connects to the second community as well while a wake is
        // running, and that wake can read neither again. The app has taken
        // over both, so nothing is posted and nothing is waited on.
        assertFalse(notifier.seenInForeground(SECOND))
        awaitGeneric(Generic.NONE)
        assertEquals(
            GenericPost(posted = false, alerted = false),
            notifier.standIn(setOf(FIRST, SECOND), setOf(FIRST, SECOND), postedThisWake = true),
        )
        drain()
        assertEquals(Generic.NONE, generic())
        assertNull(pending.read())

        // With no report from the app, a 2-second card that is gone at the
        // result was cleared by the user, and is not posted again. Its
        // record waits on what the wake could not read. Naming that posts
        // nothing, so it alerts for nothing, and the record keeps the time
        // the card first showed.
        clock = 4_700
        assertTrue(notifier.standIn(null, emptySet(), postedThisWake = false).posted)
        awaitGeneric(Generic.SHOWING)
        clearGeneric()
        awaitGeneric(Generic.NONE)
        assertEquals(
            GenericPost(posted = true, alerted = false),
            notifier.standIn(setOf(SECOND), emptySet(), postedThisWake = true),
        )
        drain()
        assertEquals(Generic.NONE, generic())
        assertEquals(PendingGeneric(4_700, setOf(SECOND)), pending.read())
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

        // The app is opened and connects to the first community while a
        // wake is running, and takes its 2-second card over. The result
        // then reports a lost message, which no later wake will show, and
        // says the wake could read neither community. The app removed the
        // card and the user did not, so it is posted again, marked,
        // without a second alert, waiting on the second community alone.
        val takenOver = clock + 1_000
        clock = takenOver
        assertTrue(notifier.postGeneric())
        awaitGeneric(Generic.SHOWING)
        assertFalse(notifier.seenInForeground(FIRST))
        awaitGeneric(Generic.NONE)
        assertNull(pending.read())
        clock = takenOver + 100
        assertEquals(
            GenericPost(posted = true, alerted = false),
            notifier.keepGeneric(
                shownThisWake = true,
                silent = false,
                failedCommunityIds = setOf(FIRST, SECOND),
                seenCommunityIds = setOf(FIRST),
            ),
        )
        val restored = awaitGeneric(Generic.LOST)!!
        assertEquals(
            NotificationCompat.GROUP_ALERT_SUMMARY,
            NotificationCompat.getGroupAlertBehavior(restored.notification),
        )
        assertEquals(PendingGeneric(takenOver + 100, setOf(SECOND)), pending.read())
        assertFalse(notifier.seenInForeground(SECOND))
        awaitGeneric(Generic.NONE)
        assertNull(pending.read())

        // Nothing posted this wake yet: the kept card is posted, and alerts.
        assertEquals(
            GenericPost(posted = true, alerted = true),
            notifier.keepGeneric(shownThisWake = false, silent = false),
        )
        awaitGeneric(Generic.LOST)

        // No wake removes a card kept for a lost message. The open app does,
        // once it is connected to the last community the card waits on.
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
            val genericAlerted = notifier.postGeneric(silent = row.genericSilent, failedCommunityIds = setOf(FIRST))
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
