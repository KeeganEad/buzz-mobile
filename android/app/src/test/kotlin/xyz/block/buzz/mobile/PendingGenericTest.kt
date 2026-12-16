package xyz.block.buzz.mobile

import kotlin.test.Test
import kotlin.test.assertEquals

/**
 * What the generic notification waits on after each kind of wake and once
 * the app has been open and connected to a community, and what a wake does
 * with it once the app has taken it over while the wake ran. Named records
 * keep waiting on other communities; unnamed records save no distinction
 * between an unknown failure and a lost message.
 */
class PendingGenericTest {
    private val waiting = PendingGeneric(firstPostedAtMillis = 1_000, failedCommunityIds = setOf("a", "b"))

    // The same unnamed record represents an unknown failure or a lost message.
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
            Seen("unnamed unknown failure: any community report removes it", namesNone, "a", null),
            Seen("unnamed lost message: any community report removes it too", namesNone, "c", null),
        )
        for (row in rows) {
            assertEquals(row.expected, row.current.afterSeenInForeground(row.communityId), row.why)
        }
    }

    private class StandIn(
        val why: String,
        val seenInForeground: Boolean,
        val postedThisWake: Boolean,
        val expected: WakeStandIn,
    )

    @Test
    fun anyForegroundReportPreventsTheWakeFromPostingOrNamingItsCard() {
        val rows = listOf(
            StandIn("no report and no own post: post", false, false, WakeStandIn.POST),
            StandIn("no report and an own post: name", false, true, WakeStandIn.NAME),
            StandIn("a report before any own post: remove", true, false, WakeStandIn.REMOVE),
            StandIn("a report after an own post: remove", true, true, WakeStandIn.REMOVE),
        )
        for (row in rows) {
            assertEquals(
                row.expected,
                PendingGeneric.standInAfter(row.seenInForeground, row.postedThisWake),
                row.why,
            )
        }
    }

    @Test
    fun aDeleteBelongsOnlyToItsGenerationNotItsCommunitiesOrPostTime() {
        data class Dismissal(
            val why: String,
            val current: PendingGeneric,
            val deletedGeneration: Long,
            val expected: PendingGeneric?,
        )

        val old = waiting.copy(generation = 1)
        val newer = old.copy(failedCommunityIds = setOf("c"), generation = 2)
        val legacy = waiting.copy(generation = 0)
        val rows = listOf(
            Dismissal("the matching card is cleared", old, 1, null),
            Dismissal("a late delete for different communities leaves the newer card", newer, 1, newer),
            Dismissal("the newer card's own delete clears it", newer, 2, null),
            Dismissal("an unknown newer delete leaves the old card", old, 2, old),
            Dismissal("zero cannot delete a generated card", old, 0, old),
            Dismissal("a legacy zero generation cannot match even zero", legacy, 0, legacy),
            Dismissal("a generated delete cannot match a legacy record", legacy, 1, legacy),
        )
        for (row in rows) {
            assertEquals(row.expected, row.current.afterDismissal(row.deletedGeneration), row.why)
        }
        assertEquals(old, old.afterWake(setOf("a", "b")))
        assertEquals(old.copy(failedCommunityIds = setOf("b")), old.afterSeenInForeground("a"))
        assertEquals(old.copy(failedCommunityIds = setOf("c")), PendingGeneric.afterFailure(old, setOf("c"), NOW))
    }

    @Test
    fun generationsAdvanceWithoutAClock() {
        for ((previous, expected) in listOf(0L to 1L, 1L to 2L, 41L to 42L, (Long.MAX_VALUE - 1) to Long.MAX_VALUE)) {
            assertEquals(expected, PendingGeneric.nextGeneration(previous))
        }
    }

    @Test
    fun swipingDuringAWakeLeavesTheCardGoneWithOrWithoutALostMessage() {
        // A delete wins over both foreground hand-off and failure naming.
        // A lost-message callback in the same run must not recreate it either.
        for (seen in listOf(false, true)) {
            for (posted in listOf(false, true)) {
                for (lost in listOf(false, true)) {
                    val why = "seen=$seen, posted=$posted, lost=$lost"
                    assertEquals(
                        WakeStandIn.LEAVE,
                        PendingGeneric.standInAfter(seen, posted, dismissed = true),
                        why,
                    )
                    if (lost) assertEquals(false, PendingGeneric.lostStandInAfter(dismissed = true), why)
                }
            }
        }

        // The flag belongs to that run, not to subsequent messages or wakes.
        assertEquals(WakeStandIn.POST, PendingGeneric.standInAfter(false, false))
        assertEquals(WakeStandIn.NAME, PendingGeneric.standInAfter(false, true))
        assertEquals(true, PendingGeneric.lostStandInAfter(dismissed = false))
        assertEquals(PendingGeneric(NOW, setOf("a")), PendingGeneric.afterFailure(null, setOf("a"), NOW))
    }

    private class ForegroundWake(
        val why: String,
        val current: PendingGeneric?,
        val postedThisWake: Boolean,
        val failed: Set<String>?,
        val expected: PendingGeneric?,
    )

    @Test
    fun aForegroundWakeRemovesItsOwnCardButSettlesAnEarlierRecordNormally() {
        // An earlier B card survives A's unrelated report, even after the
        // running wake refreshed it. Only a card it created belongs to it.
        // A later wake's 2-second refresh preserves the earlier record. It
        // did not create the card, so A's report must not erase B at result.
        val original = waiting.copy(failedCommunityIds = setOf("b"))
        val refreshed = PendingGeneric.afterFailure(original, null, NOW)
        assertEquals(original, refreshed)
        val earlier = refreshed.afterSeenInForeground("a")
        assertEquals(PendingGeneric(1_000, setOf("b")), earlier)
        val b = setOf("b")
        val c = setOf("c")
        val none = emptySet<String>()
        val rows = listOf(
            ForegroundWake("earlier B still fails after A's report", earlier, false, b, earlier),
            ForegroundWake("earlier B answered; only C fails", earlier, false, c, null),
            ForegroundWake("unknown failures keep earlier B", earlier, false, null, earlier),
            ForegroundWake("every community answered: earlier B ends", earlier, false, none, null),
            ForegroundWake("own post ends even when B fails", earlier, true, b, null),
            ForegroundWake("own post ends even when C fails", earlier, true, c, null),
            ForegroundWake("own post ends even with unknown failures", earlier, true, null, null),
            ForegroundWake("own post ends when all answered", earlier, true, none, null),
            ForegroundWake("no record and own post: B fails", null, true, b, null),
            ForegroundWake("no record and own post: C fails", null, true, c, null),
            ForegroundWake("no record and own post: unknown failures", null, true, null, null),
            ForegroundWake("no record and own post: all answered", null, true, none, null),
            ForegroundWake("no record and no own post: B fails", null, false, b, null),
            ForegroundWake("no record and no own post: C fails", null, false, c, null),
            ForegroundWake("no record and no own post: unknown failures", null, false, null, null),
            ForegroundWake("no record and no own post: all answered", null, false, none, null),
        )
        for (row in rows) {
            assertEquals(
                row.expected,
                PendingGeneric.afterForegroundWake(row.current, row.postedThisWake, row.failed),
                row.why,
            )
        }
    }

    private companion object {
        const val NOW = 5_000L
    }
}
