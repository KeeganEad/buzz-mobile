package xyz.block.buzz.mobile

import kotlin.test.Test
import kotlin.test.assertEquals

/**
 * What the generic notification waits on after each kind of wake and once
 * the app has been open and connected to a community, and which messages it
 * has already alerted for.
 */
class PendingGenericTest {
    private val waiting = PendingGeneric(firstPostedAtMillis = 1_000, failedCommunityIds = setOf("a", "b"))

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
                waiting.copy(dismissed = true),
                setOf("a"),
                PendingGeneric(1_000, setOf("a"), dismissed = true),
            ),
        )
        for (row in rows) {
            assertEquals(row.expected, PendingGeneric.afterFailure(row.current, row.failed, NOW), row.why)
        }
    }

    private class Wake(val why: String, val failed: Set<String>?, val expected: Set<String>)

    @Test
    fun theNotificationWaitsOnlyOnCommunitiesThatStillFail() {
        val rows = listOf(
            Wake("both still fail", setOf("a", "b"), setOf("a", "b")),
            Wake("one answered, and another failed that it was not waiting on", setOf("b", "c"), setOf("b")),
            Wake("only a community it was not waiting on failed", setOf("c"), emptySet()),
            Wake("every community answered", emptySet(), emptySet()),
            Wake("the wake can't say which communities it missed", null, setOf("a", "b")),
        )
        for (row in rows) {
            assertEquals(row.expected, waiting.stillFailing(row.failed), row.why)
        }
    }

    private class Seen(val why: String, val current: PendingGeneric, val communityId: String, val expected: Set<String>)

    @Test
    fun theNotificationStopsWaitingOnACommunityTheAppHasBeenOpenAndConnectedTo() {
        val rows = listOf(
            Seen("one of the two it waits on", waiting, "a", setOf("b")),
            Seen("the only one it waits on", waiting.copy(failedCommunityIds = setOf("b")), "b", emptySet()),
            Seen("one it was not waiting on", waiting, "c", setOf("a", "b")),
            Seen("it waits on nothing", waiting.copy(failedCommunityIds = emptySet()), "a", emptySet()),
        )
        for (row in rows) {
            assertEquals(row.expected, row.current.afterSeenInForeground(row.communityId), row.why)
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
