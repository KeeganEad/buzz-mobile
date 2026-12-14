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
 * community stays until a wake reads that community or the app has been open
 * and connected to it, a wake still running when the app takes its card
 * over posts it again for the communities the app did not report, and for
 * a message it lost track of, in both cases unless the user dismissed the
 * card, whose dismissal then covers the communities the wake could not
 * read, the messages it alerted for are posted without a
 * second alert, one posted silently alerted for none until a later post of
 * it alerts, a wake that posts only those and still can't read a
 * community posts it again to alert, and one the user dismissed tells later
 * wakes which messages it stood for, in the communities it waited on when
 * it was dismissed and no other, in every community when it could not say
 * which and however old it is, while the app's report removes a card
 * posted since that dismissal, even when a tap has removed it first, and
 * leaves the dismissal. The app's report never ends a dismissal that names
 * its communities either: the record goes on waiting on a community it
 * covers, also through the result of a wake that was running when the app
 * reported, until a wake reads that community.
 * A card that names communities, and that a wake then posts without saying
 * what it missed, stands for some it can't name until the app has been
 * open in any community, and its dismissal covers every one.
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
        // That wake has not said what it missed, so until it does the card
        // also stands for communities it can't name.
        paceUpdate()
        assertTrue(notifier.postGeneric())
        awaitRepost(waiting, Generic.SHOWING)
        assertEquals(
            PendingGeneric(1_000, setOf(SECOND), alertedAtMillis = 1_000, unnamed = true),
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
        // it, and the app does not connect. The next one is a new card: it
        // waits on nothing the earlier one did, from its own time.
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
        assertEquals(PendingGeneric(4_000, setOf(SECOND), alertedAtMillis = 4_000), pending.read())
        clock = 4_200
        assertFalse(notifier.seenInForeground(SECOND))
        awaitGeneric(Generic.NONE)
        assertNull(pending.read())
        // Nothing of the app's reports is left for a wake: it is told of
        // no dismissal, and notifies for what it finds in either community.
        assertEquals(emptyMap(), notifier.dismissedWakeArguments())

        // A card waits on the first community, and a later wake posts it
        // again without a result, so it can't say which communities it
        // missed. The message that wake's push was for may be in any of
        // them. The app's report in the third, which the card does not
        // name, ends that part, and the card stays for the first.
        clock = 4_300
        notifier.postGeneric(failedCommunityIds = setOf(FIRST))
        val named = awaitGeneric(Generic.SHOWING)
        paceUpdate()
        notifier.postGeneric()
        awaitRepost(named, Generic.SHOWING)
        assertEquals(
            PendingGeneric(4_300, setOf(FIRST), alertedAtMillis = 4_300, unnamed = true),
            pending.read(),
        )
        clock = 4_400
        assertTrue(notifier.seenInForeground(THIRD))
        drain()
        assertEquals(Generic.SHOWING, generic())
        assertEquals(PendingGeneric(4_300, setOf(FIRST), alertedAtMillis = 4_300), pending.read())
        assertFalse(notifier.cancelGeneric())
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
        // not, and the record of the second says it has alerted for
        // nothing.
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
        // the card first alerted.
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
        assertEquals(PendingGeneric(4_700, setOf(SECOND), alertedAtMillis = 4_700), pending.read())
        assertFalse(notifier.cancelGeneric())
        assertNull(pending.read())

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

        // The app is opened and connects to the first community while a
        // wake is running, and takes its 2-second card over. The result
        // then reports a lost message, which no later wake will show, and
        // says the wake could read neither community. The app removed the
        // card and the user did not, so it is posted again, marked,
        // without a second alert, waiting on the second community alone.
        val takenOver = alertedAt + 1_000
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

        // The user dismisses the 2-second card, and the app then connects
        // to the first community. A card the user dismissed is not posted
        // again for the lost message, whatever the app reported since.
        clock = takenOver + 200
        notifier.postGeneric()
        awaitGeneric(Generic.SHOWING)
        dismissGeneric()
        assertFalse(notifier.seenInForeground(FIRST))
        assertEquals(
            GenericPost(posted = false, alerted = false),
            notifier.keepGeneric(
                shownThisWake = true,
                silent = true,
                failedCommunityIds = setOf(SECOND),
                seenCommunityIds = setOf(FIRST),
            ),
        )
        drain()
        assertEquals(Generic.NONE, generic())
        assertFalse(notifier.cancelGeneric())
        assertNull(pending.read())

        // The user dismisses a wake's 2-second card, which covers every
        // community, and the app then connects to the first. The result
        // says the wake could not read the second. A card the user
        // dismissed is not posted again, though the app reported since,
        // and its dismissal now covers the second community.
        val swiped = takenOver + 300
        clock = swiped
        assertTrue(notifier.standIn(null, emptySet(), postedThisWake = false).posted)
        awaitGeneric(Generic.SHOWING)
        dismissGeneric()
        assertFalse(notifier.seenInForeground(FIRST))
        assertEquals(dismissedThrough(swiped), notifier.dismissedWakeArguments())
        assertEquals(
            GenericPost(posted = true, alerted = false),
            notifier.standIn(setOf(SECOND), setOf(FIRST), postedThisWake = true),
        )
        drain()
        assertEquals(Generic.NONE, generic())
        assertEquals(dismissedThrough(swiped, SECOND), notifier.dismissedWakeArguments())
        assertFalse(notifier.cancelGeneric())
        assertNull(pending.read())

        // The same, and the result says the wake could not read the first
        // community alone, where the app was open. The wake is not taken
        // to have read it, which would forget the dismissal: the record
        // waits on the first, and the next wake is told the dismissal
        // covers it.
        clock = swiped + 100
        assertTrue(notifier.standIn(null, emptySet(), postedThisWake = false).posted)
        awaitGeneric(Generic.SHOWING)
        dismissGeneric()
        assertFalse(notifier.seenInForeground(FIRST))
        assertEquals(
            GenericPost(posted = true, alerted = false),
            notifier.standIn(setOf(FIRST), setOf(FIRST), postedThisWake = true),
        )
        drain()
        assertEquals(Generic.NONE, generic())
        assertEquals(
            PendingGeneric(swiped + 100, setOf(FIRST), swiped + 100, setOf(FIRST), alertedAtMillis = swiped + 100),
            pending.read(),
        )
        assertEquals(dismissedThrough(swiped + 100, FIRST), notifier.dismissedWakeArguments())
        assertFalse(notifier.cancelGeneric())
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

        // The user dismisses a card that is waiting. Nothing shows, and the
        // record stays to tell the next wake which messages the card stood
        // for: those created by its first post, in the communities it
        // waited on.
        clock = 5_000
        notifier.postGeneric(failedCommunityIds = setOf(FIRST, SECOND))
        awaitGeneric(Generic.SHOWING)
        assertEquals(emptyMap(), notifier.dismissedWakeArguments())
        dismissGeneric()
        assertEquals(
            PendingGeneric(5_000, setOf(FIRST, SECOND), 5_000, setOf(FIRST, SECOND), alertedAtMillis = 5_000),
            pending.read(),
        )
        assertEquals(dismissedThrough(5_000, FIRST, SECOND), notifier.dismissedWakeArguments())

        // A wake that alerts for a message in the first community and can't
        // read the second leaves the record waiting on the second. It posts
        // no card, having alerted. One that alerted for nothing would post
        // the card again, as above.
        assertTrue(notifier.cancelGeneric(setOf(SECOND)))
        drain()
        assertEquals(Generic.NONE, generic())
        assertEquals(dismissedThrough(5_000, SECOND), notifier.dismissedWakeArguments())

        // A later wake's 2-second card is a new card, from its own time. It
        // still waits on the second community, and the wake after it is
        // still told what the user dismissed. That wake ends with no
        // result, so the card also stands for communities it can't name,
        // where the message its push was for may be.
        clock = 6_000
        notifier.postGeneric()
        awaitGeneric(Generic.SHOWING)
        assertEquals(
            PendingGeneric(6_000, setOf(SECOND), 5_000, setOf(SECOND), alertedAtMillis = 6_000, unnamed = true),
            pending.read(),
        )
        assertEquals(dismissedThrough(5_000, SECOND), notifier.dismissedWakeArguments())

        // The user dismisses that one as well, which moves the time on. It
        // could not name every community it stood for, so the dismissal
        // covers every one: the next wake is told so, and withholds that
        // message wherever it is.
        dismissGeneric()
        assertEquals(dismissedThrough(6_000), notifier.dismissedWakeArguments())
        assertEquals(
            PendingGeneric(6_000, emptySet(), dismissedThroughMillis = 6_000, alertedAtMillis = 6_000),
            pending.read(),
        )

        // A wake that reads every community leaves nothing to tell the
        // wake after it.
        assertFalse(notifier.cancelGeneric())
        assertNull(pending.read())
        assertEquals(emptyMap(), notifier.dismissedWakeArguments())

        // A dismissal covers the communities its card waited on and no
        // other. The user dismisses a card that waits on the first
        // community. The next wake posts its 2-second card, which keeps
        // the dismissal, and then reads the first community and can't read
        // the second. The second was read when the user dismissed, so the
        // card waits on it with nothing dismissed there, and the wake
        // after it is told of no dismissal.
        clock = 6_500
        notifier.postGeneric(failedCommunityIds = setOf(FIRST))
        awaitGeneric(Generic.SHOWING)
        dismissGeneric()
        assertEquals(dismissedThrough(6_500, FIRST), notifier.dismissedWakeArguments())
        clock = 6_600
        notifier.postGeneric()
        awaitGeneric(Generic.SHOWING)
        assertEquals(
            PendingGeneric(6_600, setOf(FIRST), 6_500, setOf(FIRST), alertedAtMillis = 6_600, unnamed = true),
            pending.read(),
        )
        notifier.genericWaitsOn(setOf(SECOND))
        assertEquals(PendingGeneric(6_600, setOf(SECOND), alertedAtMillis = 6_600), pending.read())
        assertEquals(emptyMap(), notifier.dismissedWakeArguments())
        assertFalse(notifier.cancelGeneric())
        awaitGeneric(Generic.NONE)
        assertNull(pending.read())

        // The app's report never ends a dismissal. The user dismisses a
        // card that waits on the first community, and the app is then
        // opened and connects to it. Nothing is showing, the record still
        // waits on the first, and the next wake is still told of the
        // dismissal.
        clock = 6_700
        notifier.postGeneric(failedCommunityIds = setOf(FIRST))
        awaitGeneric(Generic.SHOWING)
        dismissGeneric()
        val covered = PendingGeneric(6_700, setOf(FIRST), 6_700, setOf(FIRST), alertedAtMillis = 6_700)
        assertTrue(notifier.seenInForeground(FIRST))
        assertEquals(covered, pending.read())
        assertEquals(dismissedThrough(6_700, FIRST), notifier.dismissedWakeArguments())

        // The next wake, which has a notifier of its own, posts its
        // 2-second card, and the app connects to the first community
        // again while it runs. The report takes over what the card could
        // not name and no more: the card stays, waiting on the first.
        val wake = WakeNotifier(context, pending)
        clock = 6_800
        assertTrue(wake.standIn(null, emptySet(), postedThisWake = false).posted)
        awaitGeneric(Generic.SHOWING)
        assertTrue(notifier.seenInForeground(FIRST))
        drain()
        assertEquals(Generic.SHOWING, generic())
        val since = PendingGeneric(6_800, setOf(FIRST), 6_700, setOf(FIRST), alertedAtMillis = 6_800)
        assertEquals(since, pending.read())

        // The result says the wake could not read the first community
        // alone, where the app was open. Nothing more is posted, and the
        // wake is not taken to have read it: the record is as it was, and
        // the next wake is still told the dismissal covers the first.
        assertEquals(
            GenericPost(posted = true, alerted = false),
            wake.standIn(setOf(FIRST), setOf(FIRST), postedThisWake = true),
        )
        drain()
        assertEquals(Generic.SHOWING, generic())
        assertEquals(since, pending.read())
        assertEquals(dismissedThrough(6_700, FIRST), notifier.dismissedWakeArguments())

        // A result that says the wake could read neither community names
        // both, the one the app reported among them, and the dismissal
        // still covers the first.
        assertEquals(
            GenericPost(posted = true, alerted = false),
            wake.standIn(setOf(FIRST, SECOND), setOf(FIRST), postedThisWake = true),
        )
        assertEquals(since.copy(failedCommunityIds = setOf(FIRST, SECOND)), pending.read())
        assertEquals(dismissedThrough(6_700, FIRST), notifier.dismissedWakeArguments())

        // A wake that reads the first community is what ends the
        // dismissal there. The card stays for the second, until a wake
        // reads that too.
        assertTrue(notifier.cancelGeneric(setOf(SECOND)))
        assertEquals(emptyMap(), notifier.dismissedWakeArguments())
        drain()
        assertEquals(Generic.SHOWING, generic())
        assertFalse(notifier.cancelGeneric())
        awaitGeneric(Generic.NONE)
        assertNull(pending.read())

        // The user dismisses a card that could not say what it waited on,
        // which covers every community.
        clock = 7_000
        notifier.postGeneric()
        awaitGeneric(Generic.SHOWING)
        dismissGeneric()
        assertEquals(dismissedThrough(7_000), notifier.dismissedWakeArguments())

        // The app is opened and connects to one community. No card is
        // showing, and a wake withholds what was dismissed. Its report,
        // which it makes on every connection, is for one community and
        // not every one, so the next wake is still told of the dismissal.
        // So is the wake after one that can't say which communities it
        // missed.
        assertFalse(notifier.seenInForeground(FIRST))
        assertEquals(dismissedThrough(7_000), notifier.dismissedWakeArguments())
        assertTrue(notifier.cancelGeneric(null))
        assertEquals(dismissedThrough(7_000), notifier.dismissedWakeArguments())

        // A wake that alerts for a message in the first community and can't
        // read the second leaves the dismissal covering the second. Having
        // alerted, it posts no card.
        assertTrue(notifier.cancelGeneric(setOf(SECOND)))
        drain()
        assertEquals(Generic.NONE, generic())
        assertEquals(dismissedThrough(7_000, SECOND), notifier.dismissedWakeArguments())

        // A wake that reads the second community forgets it.
        assertFalse(notifier.cancelGeneric())
        assertNull(pending.read())

        // A dismissal that covers every community waits for a wake however
        // long that takes, and with notifications turned off none is
        // handled. The record is kept meanwhile, at once or long after,
        // and a wake is still told of the dismissal.
        clock = 8_000
        notifier.postGeneric()
        awaitGeneric(Generic.SHOWING)
        dismissGeneric()
        val later = 8_000 + 90 * 24 * 60 * 60 * 1000L
        clock = later
        assertEquals(
            PendingGeneric(8_000, emptySet(), dismissedThroughMillis = 8_000, alertedAtMillis = 8_000),
            pending.read(),
        )
        assertEquals(dismissedThrough(8_000), notifier.dismissedWakeArguments())

        // A card posted after that, by a wake that can't say what it
        // missed, names no community either. The user opens the app by
        // tapping it, which removes it before the app reports. The report
        // takes the record back to the dismissed card's, and the dismissal
        // stays.
        notifier.postGeneric()
        awaitGeneric(Generic.SHOWING)
        assertEquals(
            PendingGeneric(later, emptySet(), dismissedThroughMillis = 8_000, alertedAtMillis = later),
            pending.read(),
        )
        clearGeneric()
        awaitGeneric(Generic.NONE)
        assertFalse(notifier.seenInForeground(FIRST))
        assertEquals(
            PendingGeneric(8_000, emptySet(), dismissedThroughMillis = 8_000, alertedAtMillis = 8_000),
            pending.read(),
        )
        assertEquals(dismissedThrough(8_000), notifier.dismissedWakeArguments())

        // The next such card is still showing when the app is opened some
        // other way. The app's report removes it, and again the dismissal
        // stays.
        clock = later + 1_000
        notifier.postGeneric()
        awaitGeneric(Generic.SHOWING)
        assertFalse(notifier.seenInForeground(FIRST))
        awaitGeneric(Generic.NONE)
        assertEquals(dismissedThrough(8_000), notifier.dismissedWakeArguments())

        // One the user dismisses, long after it was posted, is not taken
        // over. The dismissal moves on to it, so the next wake is told, and
        // the messages it stood for are not posted.
        val posted = later + 2_000
        clock = posted
        notifier.postGeneric()
        awaitGeneric(Generic.SHOWING)
        clock = posted + 90 * 24 * 60 * 60 * 1000L
        dismissGeneric()
        assertEquals(dismissedThrough(posted), notifier.dismissedWakeArguments())

        // A wake that reads every community forgets it.
        assertFalse(notifier.cancelGeneric())
        assertNull(pending.read())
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

    // As a tap does: the platform removes the card and tells the app nothing.
    private fun clearGeneric() = manager.cancel("generic", 2)

    // As a swipe or Clear all does: the platform sends the card's delete
    // intent, which tells the app, and removes the card. Only the platform
    // can dismiss a card as the user, so the test sends the intent itself.
    private fun dismissGeneric() {
        val before = pending.read()
        activeGeneric()!!.notification.deleteIntent.send()
        await("the dismissal to be recorded") { pending.read() != before }
        manager.cancel("generic", 2)
        awaitGeneric(Generic.NONE)
    }

    /** What a wake tells Dart once the user dismissed a card first posted at [millis]. */
    private fun dismissedThrough(millis: Long, vararg communities: String): Map<String, Any> =
        mapOf("dismissedThroughMillis" to millis, "dismissedCommunityIds" to communities.toList())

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
