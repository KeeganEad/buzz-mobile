package xyz.block.buzz.mobile

import kotlin.test.Test
import kotlin.test.assertEquals

/**
 * What the generic notification waits on after each kind of wake, which
 * messages it has already alerted for, which is none unless a post of it
 * alerted, and when it alerts for a wake that would otherwise be silent.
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

    private class Result(
        val why: String,
        val incomplete: Boolean,
        val found: Boolean,
        val alerted: Boolean,
        val postedThisWake: Boolean,
        val expected: Boolean,
    )

    @Test
    fun theNotificationAlertsForAWakeThatCouldNotReadEverythingAndAlertedForNothing() {
        val rows = listOf(
            Result("nothing found, and a community could not be read", true, false, false, false, true),
            Result("the same after this wake's own 2-second post, which it then names", true, false, false, true, true),
            Result("nothing found, and every community answered", false, false, false, false, false),
            Result("a message that alerted, though a community could not be read", true, true, true, false, false),
            Result(
                "only messages an earlier notification alerted for, and a community could not be read",
                true,
                true,
                false,
                false,
                true,
            ),
            Result("the same, with every community read", false, true, false, false, false),
            Result(
                "messages posted silently after this wake's own 2-second post, which alerted",
                true,
                true,
                false,
                true,
                false,
            ),
        )
        for (row in rows) {
            assertEquals(
                row.expected,
                PendingGeneric.standsInForWake(row.incomplete, row.found, row.alerted, row.postedThisWake),
                row.why,
            )
        }
    }

    private class Post(
        val why: String,
        val record: PendingGeneric,
        val createdAtMillis: List<Long>,
        val expected: Boolean,
    )

    @Test
    fun theNotificationAlertedForMessagesCreatedByTheFirstPostThatAlerted() {
        // One whose first post alerted, and one that was posted without an
        // alert and posted again, with one, at 3 seconds.
        val alerted = waiting.copy(alertedAtMillis = 1_000)
        val alertedLater = waiting.copy(alertedAtMillis = 3_000)
        val rows = listOf(
            Post("every message was created before it was posted", alerted, listOf(400, 999), true),
            Post("a message was created as it was posted", alerted, listOf(1_000), true),
            Post("one of the messages was created since", alerted, listOf(999, 1_001), false),
            Post("every message was created since", alerted, listOf(1_001, 2_000), false),
            Post("the post adds no message", alerted, emptyList(), false),
            Post(
                "it never alerted, posted silently or in a channel turned off: a message from before alerts",
                waiting,
                listOf(400, 999),
                false,
            ),
            Post("and so does one created as it was posted", waiting, listOf(1_000), false),
            Post(
                "it first alerted on a re-post: every message created by then",
                alertedLater,
                listOf(999, 1_001, 3_000),
                true,
            ),
            Post("and not one created since", alertedLater, listOf(999, 3_001), false),
        )
        for (row in rows) {
            assertEquals(row.expected, row.record.alertedFor(row.createdAtMillis), row.why)
        }
    }

    private class Alert(val why: String, val record: PendingGeneric?, val expectedAlertedAt: Long?)

    @Test
    fun theNotificationAlertedOnlyAtTheFirstPostThatDid() {
        val alerted = waiting.copy(alertedAtMillis = 1_000)
        val a = setOf("a")
        val rows = listOf(
            // A notification posted while none is showing.
            Alert("a new one that alerts", PendingGeneric.afterNewPost(null, a, NOW, alerts = true), NOW),
            Alert("a new one posted silently, or in a channel turned off", PendingGeneric.afterNewPost(null, a, NOW), null),

            // A post while one is showing, and a wake that posts nothing.
            Alert(
                "one kept for a lost message, with no record, posted again with an alert",
                PendingGeneric.afterFailure(null, a, NOW, alerts = true),
                NOW,
            ),
            Alert("and without one", PendingGeneric.afterFailure(null, a, NOW), null),
            Alert("a silent re-post of one that never alerted", PendingGeneric.afterFailure(waiting, a, NOW), null),
            Alert(
                "a re-post that alerts, of one that never did",
                PendingGeneric.afterFailure(waiting, a, NOW, alerts = true),
                NOW,
            ),
            Alert(
                "the same by a wake that can't say what it missed",
                PendingGeneric.afterFailure(waiting, null, NOW, alerts = true),
                NOW,
            ),
            Alert(
                "a re-post that alerts, of one that already had: the first time is kept",
                PendingGeneric.afterFailure(alerted, a, NOW, alerts = true),
                1_000,
            ),
            Alert("a silent re-post of one that alerted", PendingGeneric.afterFailure(alerted, a, NOW), 1_000),
            Alert("a wake that names what it waits on", PendingGeneric.afterFailure(alerted, null, NOW), 1_000),

            // What does not post it leaves the time as it is.
            Alert("a wake that reads one of its communities", alerted.afterWake(setOf("b")), 1_000),
        )
        for (row in rows) {
            assertEquals(row.expectedAlertedAt, row.record?.alertedAtMillis, row.why)
        }

        // Nothing else of the record changes with the alert.
        assertEquals(
            PendingGeneric(1_000, setOf("b", "c"), alertedAtMillis = NOW),
            PendingGeneric.afterFailure(waiting, setOf("b", "c"), NOW, alerts = true),
        )
    }

    private companion object {
        const val NOW = 5_000L
    }
}
