package xyz.block.buzz.mobile

import kotlin.test.Test
import kotlin.test.assertEquals

/**
 * What the generic notification waits on after each kind of wake and once
 * the app has been open and connected to a community, and what a wake does
 * with it once the app has taken it over while the wake ran, including when
 * the wake lost track of a message.
 */
class PendingGenericTest {
    private val waiting = PendingGeneric(firstPostedAtMillis = 1_000, failedCommunityIds = setOf("a", "b"))

    // One that could not say which communities it waited on.
    private val namesNone = waiting.copy(failedCommunityIds = emptySet())

    private class Failure(
        val why: String,
        val current: PendingGeneric?,
        val failed: Set<String>?,
        val expected: PendingGeneric,
    )

    @Test
    fun aWakeThatLeavesTheNotificationSaysWhatItWaitsOn() {
        val rows = listOf(
            Failure("a new notification starts now", null, setOf("a"), PendingGeneric(NOW, setOf("a"))),
            Failure(
                "a new one that can't say what it missed waits on nothing",
                null,
                null,
                PendingGeneric(NOW, emptySet()),
            ),
            Failure(
                "a community that answered is dropped and one that failed is added, at the first post time",
                waiting,
                setOf("b", "c"),
                PendingGeneric(1_000, setOf("b", "c")),
            ),
            Failure(
                "a wake that can't say what it missed leaves them",
                waiting,
                null,
                waiting,
            ),
            Failure("a record that names none already can't say", namesNone, null, namesNone),
        )
        for (row in rows) {
            assertEquals(row.expected, PendingGeneric.afterFailure(row.current, row.failed, NOW), row.why)
        }
    }

    private class NewPost(
        val why: String,
        val previous: PendingGeneric?,
        val failed: Set<String>?,
        val expected: PendingGeneric,
    )

    @Test
    fun aNotificationPostedWhileNoneIsShowingStartsANewRecord() {
        val rows = listOf(
            NewPost("the first one", null, setOf("a"), PendingGeneric(NOW, setOf("a"))),
            NewPost(
                "after one the user opened the app from, nothing it waited on is kept",
                waiting,
                null,
                PendingGeneric(NOW, emptySet()),
            ),
        )
        for (row in rows) {
            assertEquals(row.expected, PendingGeneric.afterNewPost(row.previous, row.failed, NOW), row.why)
        }
    }

    private class Wake(
        val why: String,
        val current: PendingGeneric,
        val failed: Set<String>?,
        val expected: PendingGeneric?,
    )

    @Test
    fun theNotificationWaitsOnlyOnCommunitiesThatStillFail() {
        val rows = listOf(
            Wake("both still fail", waiting, setOf("a", "b"), waiting),
            Wake(
                "one answered, and another failed that it was not waiting on",
                waiting,
                setOf("b", "c"),
                waiting.copy(failedCommunityIds = setOf("b")),
            ),
            Wake("only a community it was not waiting on failed", waiting, setOf("c"), null),
            Wake("every community answered", waiting, emptySet(), null),
            Wake("the wake can't say which communities it missed", waiting, null, waiting),
            Wake("one that can't say what it waits on goes when a wake reads some", namesNone, setOf("a"), null),
            Wake("and when a wake can't say which it missed", namesNone, null, null),
        )
        for (row in rows) {
            assertEquals(row.expected, row.current.afterWake(row.failed), row.why)
        }
    }

    private class Seen(
        val why: String,
        val current: PendingGeneric,
        val communityId: String,
        val expected: PendingGeneric?,
    )

    @Test
    fun theNotificationStopsWaitingOnACommunityTheAppHasBeenOpenAndConnectedTo() {
        val rows = listOf(
            Seen("one of the two it waits on", waiting, "a", waiting.copy(failedCommunityIds = setOf("b"))),
            Seen("the only one it waits on", waiting.copy(failedCommunityIds = setOf("b")), "b", null),
            Seen("one it was not waiting on", waiting, "c", waiting),
            Seen("it can't say what it waits on, so any community takes it over", namesNone, "a", null),
        )
        for (row in rows) {
            assertEquals(row.expected, row.current.afterSeenInForeground(row.communityId), row.why)
        }
    }

    private class HandOff(
        val why: String,
        val failed: Set<String>?,
        val seen: Set<String>,
        val postedThisWake: Boolean,
        val showing: Boolean,
        val step: WakeStandIn.Step,
        val unread: Set<String>?,
    )

    @Test
    fun aWakeWaitsAgainOnWhatItCouldNotReadOnceTheAppHasTakenItsNotificationOver() {
        val a = setOf("a")
        val b = setOf("b")
        val both = setOf("a", "b")
        val none = emptySet<String>()
        val post = WakeStandIn.Step.POST
        val name = WakeStandIn.Step.NAME
        val postAgain = WakeStandIn.Step.POST_AGAIN
        val settle = WakeStandIn.Step.SETTLE
        val rows = listOf(
            // The app reported nothing while the wake ran: a wake posts
            // the notification, or names what the one it posted waits on.
            HandOff("a wake that has not posted it posts it", b, none, false, false, post, b),
            HandOff("so does one that can't say what it missed", null, none, false, false, post, null),
            HandOff("a wake that posted it names what it waits on", b, none, true, true, name, b),
            HandOff("one that can't say what it missed names nothing", null, none, true, true, name, null),
            HandOff("one the user cleared stays cleared", b, none, true, false, name, b),
            HandOff("a wake that read everything names none", none, none, false, false, post, none),

            // The app reported the first community while the wake ran.
            HandOff(
                "its report removed the wake's notification, and the wake could not read another community",
                b,
                a,
                true,
                false,
                postAgain,
                b,
            ),
            HandOff("the same when the wake could not read the app's either", both, a, true, false, postAgain, b),
            HandOff("a notification the report left showing waits on the rest", both, a, true, true, name, b),
            HandOff("a wake that has not posted it posts it for the rest", both, a, false, false, post, b),
            HandOff("the wake could not read only what the app took over", a, a, true, false, settle, none),
            HandOff("the same with a notification still showing", a, a, true, true, settle, none),
            HandOff("and for a wake that has not posted it", a, a, false, false, settle, none),
            HandOff("a wake that can't say what it missed posts nothing again", null, a, true, false, name, null),
            HandOff("and posts as usual when it has not posted", null, a, false, false, post, null),
            HandOff("a wake that read everything posts nothing again", none, a, true, false, name, none),
        )
        for (row in rows) {
            assertEquals(
                WakeStandIn(row.step, row.unread),
                PendingGeneric.standInAfter(row.failed, row.seen, row.postedThisWake, row.showing),
                row.why,
            )
        }

        // The record through that first case. The wake's own notification
        // names no community, so the app's report in the first community
        // ends it. The one posted again waits on the second, from its own
        // time, until the app has been open there too.
        val own = PendingGeneric.afterNewPost(null, null, 1_000)
        assertEquals(null, own.afterSeenInForeground("a"))
        val again = PendingGeneric.afterNewPost(null, b, NOW)
        assertEquals(PendingGeneric(NOW, b), again)
        assertEquals(again, again.afterSeenInForeground("a"))
        assertEquals(null, again.afterSeenInForeground("b"))
    }

    private class Lost(
        val why: String,
        val failed: Set<String>?,
        val seen: Set<String>,
        val postedThisWake: Boolean,
        val showing: Boolean,
        val step: LostStandIn.Step,
        val waiting: Set<String>?,
    )

    @Test
    fun aLostMessagesNotificationIsPostedAgainWhenTheAppAndNotTheUserRemovedIt() {
        val a = setOf("a")
        val b = setOf("b")
        val both = setOf("a", "b")
        val none = emptySet<String>()
        val post = LostStandIn.Step.POST
        val postAgain = LostStandIn.Step.POST_AGAIN
        val leave = LostStandIn.Step.LEAVE
        val rows = listOf(
            // The wake has not posted the notification, or the one it
            // posted is still showing: it is posted with the mark, waiting
            // on what the wake could not read.
            Lost("a wake that has not posted it posts it", b, none, false, false, post, b),
            Lost("so does one that can't say what it missed", null, none, false, false, post, null),
            Lost("and one the app reported to", both, a, false, false, post, both),
            Lost("one still showing is posted with the mark", b, none, true, true, post, b),
            Lost("so is one a report left showing", both, a, true, true, post, both),

            // The one the wake posted is gone.
            Lost("no report: the user cleared it", b, none, true, false, leave, b),
            Lost("a report: the app removed it, and it waits on the rest", both, a, true, false, postAgain, b),
            Lost("a report, and the wake read every other community", a, a, true, false, postAgain, none),
            Lost("a report, and the wake read everything", none, a, true, false, postAgain, none),
            Lost("a report, and the wake can't say what it missed", null, a, true, false, postAgain, null),
        )
        for (row in rows) {
            assertEquals(
                LostStandIn(row.step, row.waiting),
                PendingGeneric.lostStandInAfter(row.failed, row.seen, row.postedThisWake, row.showing),
                row.why,
            )
        }
    }

    private companion object {
        const val NOW = 5_000L
    }
}
