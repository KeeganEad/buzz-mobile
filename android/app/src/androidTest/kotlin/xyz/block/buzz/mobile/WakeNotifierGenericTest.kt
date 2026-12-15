package xyz.block.buzz.mobile

import android.Manifest
import android.app.Notification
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
import kotlin.test.assertNotEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlin.test.fail

/**
 * The generic notification against the real notification manager and the
 * saved record of what it waits on: a card kept for a lost message survives
 * later wakes, one the user cleared stays cleared, one waiting on a
 * community stays until a wake reads that community, the messages it
 * alerted for are posted without a second alert, one posted silently
 * alerted for none until a later post of it alerts, and a wake that posts
 * only those and still can't read a community posts it again to alert.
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
        // Its post alerted, which the record keeps the time of.
        assertEquals(PendingGeneric(1_000, setOf(FIRST, SECOND), alertedAtMillis = 1_000), pending.read())

        // A later wake reads the first and still can't read the second: the
        // card stays, waiting on the second alone.
        clock = 2_000
        assertTrue(notifier.cancelGeneric(setOf(SECOND)))
        drain()
        assertEquals(Generic.SHOWING, generic())
        assertEquals(PendingGeneric(1_000, setOf(SECOND), alertedAtMillis = 1_000), pending.read())

        // So does a wake that can't say which communities it missed.
        assertTrue(notifier.cancelGeneric(null))
        drain()
        assertEquals(Generic.SHOWING, generic())

        // A later wake's 2-second card re-posts it. A new store, as a new
        // process has, still knows what it waits on and when it first showed.
        // The re-post alerts too, and the time it first alerted is kept.
        paceUpdate()
        assertTrue(notifier.postGeneric())
        awaitRepost(waiting, Generic.SHOWING)
        assertEquals(
            PendingGeneric(1_000, setOf(SECOND), alertedAtMillis = 1_000),
            PendingGenericStore(context).read(),
        )

        // That wake's result then names what it could not read.
        notifier.genericWaitsOn(setOf(SECOND, THIRD))
        assertEquals(PendingGeneric(1_000, setOf(SECOND, THIRD), alertedAtMillis = 1_000), pending.read())

        // A wake that reads both removes the card, though it fails to read a
        // community the card was not waiting on.
        assertFalse(notifier.cancelGeneric(setOf(FIRST)))
        awaitGeneric(Generic.NONE)
        assertNull(pending.read())

        // The user opens the app from a card that is waiting, which removes
        // it. The next one is a new card: it waits on nothing the earlier
        // one did, from its own time.
        notifier.postGeneric(failedCommunityIds = setOf(FIRST))
        awaitGeneric(Generic.SHOWING)
        clearGeneric()
        awaitGeneric(Generic.NONE)
        clock = 3_000
        notifier.postGeneric()
        awaitGeneric(Generic.SHOWING)
        assertEquals(PendingGeneric(3_000, emptySet(), alertedAtMillis = 3_000), pending.read())
        assertFalse(notifier.cancelGeneric(setOf(FIRST)))
        awaitGeneric(Generic.NONE)

        // A card alerts for the messages its wake could not read. The wake
        // that reads them posts a conversation silently when every message
        // is from before the card was first posted, and with an alert when
        // one is from after. The times are real ones: the platform ignores a
        // notification with an old time.
        val firstPost = System.currentTimeMillis()
        clock = firstPost
        notifier.postGeneric(failedCommunityIds = setOf(FIRST))
        val alertedCard = awaitGeneric(Generic.SHOWING)
        assertTrue(
            post(
                message("a", MISSED, firstPost - 2_000),
                message("b", MISSED, firstPost),
                message("c", MIXED, firstPost - 1_000),
                message("d", MIXED, firstPost + 1),
            ),
        )
        assertTrue(postedSilently(MISSED, messages = 2))
        assertFalse(postedSilently(MIXED, messages = 2))

        // Only the messages a post adds count: an earlier one, added to a
        // conversation that shows a later one, is posted silently.
        paceUpdate()
        assertFalse(post(message("e", MIXED, firstPost - 3_000)))
        assertTrue(postedSilently(MIXED, messages = 3))

        // That wake alerted for nothing and could not read the second
        // community, where the message its push was sent for may be. So it
        // posts the card again, to alert, waiting on the second community
        // from its first post time.
        assertTrue(
            PendingGeneric.standsInForWake(incomplete = true, found = true, alerted = false, postedThisWake = false),
        )
        paceUpdate()
        notifier.postGeneric(failedCommunityIds = setOf(SECOND))
        // The first post alerted too, so the card that was showing would
        // pass these checks. They are made on the re-post itself: without
        // one the wait fails, and one that is silent, or that alerts only
        // the first time, fails a check.
        val again = awaitRepost(alertedCard, Generic.SHOWING)
        assertNotEquals(alertedCard!!.postTime, again.postTime)
        assertEquals(
            NotificationCompat.GROUP_ALERT_ALL,
            NotificationCompat.getGroupAlertBehavior(again.notification),
        )
        assertEquals(0, again.notification.flags and Notification.FLAG_ONLY_ALERT_ONCE)
        assertEquals(PendingGeneric(firstPost, setOf(SECOND), alertedAtMillis = firstPost), pending.read())

        // Once a wake has read the community the card is gone, and a message
        // as old alerts.
        assertFalse(notifier.cancelGeneric())
        awaitGeneric(Generic.NONE)
        assertTrue(post(message("f", UNRELATED, firstPost - 2_000)))
        assertFalse(postedSilently(UNRELATED, messages = 1))

        // A card posted silently, beside a message that alerted, has
        // alerted for nothing. The wake that reads its community posts a
        // message from before it with an alert.
        val silentPost = System.currentTimeMillis()
        clock = silentPost
        assertFalse(notifier.postGeneric(silent = true, failedCommunityIds = setOf(FIRST)))
        val silentCard = awaitGeneric(Generic.SHOWING)
        assertEquals(PendingGeneric(silentPost, setOf(FIRST)), pending.read())
        assertTrue(post(message("g", QUIET, silentPost - 2_000)))
        assertFalse(postedSilently(QUIET, messages = 1))

        // A later wake posts the card again, with an alert, which is when
        // it first alerted. From then a message created by that time is
        // posted silently.
        val alertedAt = silentPost + 60_000
        clock = alertedAt
        paceUpdate()
        assertTrue(notifier.postGeneric(failedCommunityIds = setOf(FIRST)))
        awaitRepost(silentCard, Generic.SHOWING)
        assertEquals(PendingGeneric(silentPost, setOf(FIRST), alertedAtMillis = alertedAt), pending.read())
        paceUpdate()
        assertFalse(post(message("h", QUIET, silentPost - 1_000)))
        assertTrue(postedSilently(QUIET, messages = 2))
        assertFalse(notifier.cancelGeneric())
        awaitGeneric(Generic.NONE)
        assertNull(pending.read())

        // The 2-second card is still up when the result reports a lost
        // message: it is kept, and later clean wakes leave it.
        notifier.postGeneric()
        val timerCard = awaitGeneric(Generic.SHOWING)
        paceUpdate()
        assertEquals(
            GenericPost(posted = true, alerted = false),
            notifier.keepGeneric(shownThisWake = true, silent = true),
        )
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
        assertEquals(
            GenericPost(posted = false, alerted = false),
            notifier.keepGeneric(shownThisWake = true, silent = true),
        )
        drain()
        assertEquals(Generic.NONE, generic())

        // Nothing posted this wake yet: the kept card is posted, and alerts.
        assertEquals(
            GenericPost(posted = true, alerted = true),
            notifier.keepGeneric(shownThisWake = false, silent = false),
        )
        awaitGeneric(Generic.LOST)

        // A card kept for a lost message waits on what the wake could not read.
        paceUpdate()
        assertTrue(
            notifier.keepGeneric(shownThisWake = false, silent = true, failedCommunityIds = setOf(FIRST)).posted,
        )
        assertEquals(setOf(FIRST), pending.read()?.failedCommunityIds)
    }

    private enum class Generic { NONE, SHOWING, LOST }

    private companion object {
        const val FIRST = "community-1"
        const val SECOND = "community-2"
        const val THIRD = "community-3"
        const val MISSED = "missed"
        const val MIXED = "mixed"
        const val UNRELATED = "unrelated"
        const val QUIET = "quiet"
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

    /** Posts a wake's [messages] as a wake does, and returns whether any conversation alerted. */
    private fun post(vararg messages: WakeNotification): Boolean =
        notifier.postConversations(messages.toList(), emptyMap(), silent = false)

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
