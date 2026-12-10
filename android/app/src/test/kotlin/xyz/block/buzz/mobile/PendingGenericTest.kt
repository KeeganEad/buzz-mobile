package xyz.block.buzz.mobile

import kotlin.test.Test
import kotlin.test.assertEquals

/**
 * What the generic notification waits on after each kind of wake and once
 * the app has been open and connected to a community, which messages it has
 * already alerted for, when it alerts for a wake that would otherwise be
 * silent, what a wake is told once the user dismisses it, and when a
 * dismissal that covers every community is too old to keep.
 */
class PendingGenericTest {
    private val waiting = PendingGeneric(firstPostedAtMillis = 1_000, failedCommunityIds = setOf("a", "b"))

    // One that could not say which communities it waited on, and the same
    // once the user has dismissed it, which covers every community.
    private val unnamed = waiting.copy(failedCommunityIds = emptySet())
    private val dismissedEverywhere = unnamed.copy(dismissedThroughMillis = 1_000)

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
            Failure("a wake that can't say what it missed changes nothing", waiting, null, waiting),
            Failure(
                "a dismissed notification stays dismissed",
                waiting.copy(dismissedThroughMillis = 1_000),
                setOf("a"),
                PendingGeneric(1_000, setOf("a"), dismissedThroughMillis = 1_000),
            ),
        )
        for (row in rows) {
            assertEquals(row.expected, PendingGeneric.afterFailure(row.current, row.failed, NOW), row.why)
        }
    }

    private class Dismissal(
        val why: String,
        val current: PendingGeneric,
        val postedAtMillis: Long,
        val expectedThrough: Long,
        val expectedCommunities: List<String>,
    )

    @Test
    fun aDismissedNotificationTellsAWakeWhichMessagesItStoodFor() {
        assertEquals(emptyMap(), waiting.wakeArguments(), "nothing was dismissed")
        val rows = listOf(
            Dismissal(
                "the notification on record, with its communities in order",
                waiting.copy(failedCommunityIds = setOf("b", "a")),
                1_000,
                1_000,
                listOf("a", "b"),
            ),
            Dismissal(
                "one that could not say what it waited on names no community",
                waiting.copy(failedCommunityIds = emptySet()),
                1_000,
                1_000,
                emptyList(),
            ),
            Dismissal(
                "an earlier one, heard of after the one on record was posted",
                waiting.copy(firstPostedAtMillis = 3_000),
                1_000,
                1_000,
                listOf("a", "b"),
            ),
            Dismissal(
                "a later one moves the time on",
                PendingGeneric(3_000, setOf("b"), dismissedThroughMillis = 1_000),
                3_000,
                3_000,
                listOf("b"),
            ),
            Dismissal(
                "an earlier one does not move it back",
                PendingGeneric(3_000, setOf("b"), dismissedThroughMillis = 3_000),
                1_000,
                3_000,
                listOf("b"),
            ),
        )
        for (row in rows) {
            val dismissed = row.current.afterDismissal(row.postedAtMillis)
            assertEquals(row.current.copy(dismissedThroughMillis = row.expectedThrough), dismissed, row.why)
            assertEquals(
                mapOf(
                    "dismissedThroughMillis" to row.expectedThrough,
                    "dismissedCommunityIds" to row.expectedCommunities,
                ),
                dismissed.wakeArguments(),
                row.why,
            )
        }
    }

    private class NewPost(
        val why: String,
        val previous: PendingGeneric?,
        val failed: Set<String>?,
        val expected: PendingGeneric,
    )

    @Test
    fun aNotificationPostedWhileNoneIsShowingKeepsOnlyWhatTheUserDismissed() {
        val dismissed = waiting.copy(dismissedThroughMillis = 1_000)
        val rows = listOf(
            NewPost("the first one", null, setOf("a"), PendingGeneric(NOW, setOf("a"))),
            NewPost(
                "after one the user opened the app from, nothing it waited on is kept",
                waiting,
                null,
                PendingGeneric(NOW, emptySet()),
            ),
            NewPost(
                "after one the user dismissed, by a wake that names what it missed",
                dismissed,
                setOf("b", "c"),
                PendingGeneric(NOW, setOf("b", "c"), dismissedThroughMillis = 1_000),
            ),
            NewPost(
                "after one the user dismissed, by a wake that can't say what it missed",
                dismissed,
                null,
                PendingGeneric(NOW, setOf("a", "b"), dismissedThroughMillis = 1_000),
            ),
            NewPost(
                "after one the user dismissed, by a wake that read every community, and so what was dismissed",
                dismissed,
                emptySet(),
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
            Wake("one that can't say what it waits on goes when a wake reads some", unnamed, setOf("a"), null),
            Wake("and when a wake can't say which it missed", unnamed, null, null),
            Wake(
                "a dismissal that covers every community waits on the ones a wake could not read",
                dismissedEverywhere,
                setOf("b", "c"),
                dismissedEverywhere.copy(failedCommunityIds = setOf("b", "c")),
            ),
            Wake(
                "and stays as it is when a wake can't say which it missed",
                dismissedEverywhere,
                null,
                dismissedEverywhere,
            ),
            Wake("and is forgotten once a wake reads every community", dismissedEverywhere, emptySet(), null),
            Wake(
                "a dismissal that names its communities waits only on those",
                waiting.copy(dismissedThroughMillis = 1_000),
                setOf("b", "c"),
                PendingGeneric(1_000, setOf("b"), dismissedThroughMillis = 1_000),
            ),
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
        val handsOver: Boolean,
    )

    @Test
    fun theNotificationStopsWaitingOnACommunityTheAppHasBeenOpenAndConnectedTo() {
        val rows = listOf(
            Seen("one of the two it waits on", waiting, "a", waiting.copy(failedCommunityIds = setOf("b")), true),
            Seen("the only one it waits on", waiting.copy(failedCommunityIds = setOf("b")), "b", null, true),
            Seen("one it was not waiting on, where the app has nothing to take over", waiting, "c", waiting, false),
            Seen("it can't say what it waits on, so any community takes it over", unnamed, "a", null, true),
            Seen(
                "a dismissal that covers every community is kept: this is only one of them",
                dismissedEverywhere,
                "a",
                dismissedEverywhere,
                true,
            ),
            Seen(
                "a dismissal that names its communities is forgotten once the app has been in each",
                PendingGeneric(1_000, setOf("b"), dismissedThroughMillis = 1_000),
                "b",
                null,
                true,
            ),
        )
        for (row in rows) {
            assertEquals(row.expected, row.current.afterSeenInForeground(row.communityId), row.why)
            assertEquals(row.handsOver, row.current.handsOverIn(row.communityId), row.why)
        }
    }

    private class Age(
        val why: String,
        val current: PendingGeneric,
        val ageMillis: Long,
        val expected: PendingGeneric?,
    )

    @Test
    fun aDismissalThatCoversEveryCommunityIsForgottenWithAge() {
        val limit = PendingGeneric.DISMISSAL_LIFETIME_MILLIS
        assertEquals(75 * 60 * 1000L, limit, "the wake's hour and the 15 minutes a message's time may be off")
        // A notification posted since the dismissal, which can't say what
        // it waits on either, so the dismissal still covers every community.
        val postedSince = PendingGeneric(3_000, emptySet(), dismissedThroughMillis = 1_000)
        val rows = listOf(
            Age("it is kept up to the limit", dismissedEverywhere, limit, dismissedEverywhere),
            Age(
                "and forgotten after it, with the record of the notification it was for",
                dismissedEverywhere,
                limit + 1,
                null,
            ),
            Age("a clock set back forgets nothing", dismissedEverywhere, -limit - 1, dismissedEverywhere),
            Age("a notification posted since is kept up to the limit too", postedSince, limit, postedSince),
            Age(
                "and keeps its record after it, without the dismissal",
                postedSince,
                limit + 1,
                PendingGeneric(3_000, emptySet()),
            ),
            Age(
                "a dismissal that names its communities has no limit",
                waiting.copy(dismissedThroughMillis = 1_000),
                limit + 1,
                waiting.copy(dismissedThroughMillis = 1_000),
            ),
            Age("nor has a notification the user did not dismiss", unnamed, limit + 1, unnamed),
        )
        for (row in rows) {
            // The age is counted from the first post of the notification
            // the user dismissed.
            assertEquals(row.expected, row.current.unexpired(nowMillis = 1_000 + row.ageMillis), row.why)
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

    private class Post(val why: String, val createdAtMillis: List<Long>, val expected: Boolean)

    @Test
    fun theNotificationAlertedForMessagesCreatedByItsFirstPost() {
        val rows = listOf(
            Post("every message was created before it was posted", listOf(400, 999), true),
            Post("a message was created as it was posted", listOf(1_000), true),
            Post("one of the messages was created since", listOf(999, 1_001), false),
            Post("every message was created since", listOf(1_001, 2_000), false),
            Post("the post adds no message", emptyList(), false),
        )
        for (row in rows) {
            assertEquals(row.expected, waiting.alertedFor(row.createdAtMillis), row.why)
        }
    }

    private companion object {
        const val NOW = 5_000L
    }
}
