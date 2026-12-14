package xyz.block.buzz.mobile

import kotlin.test.Test
import kotlin.test.assertEquals

/**
 * What the generic notification waits on after each kind of wake and once
 * the app has been open and connected to a community, which messages it has
 * already alerted for, which is none unless a post of it alerted, when it
 * alerts for a wake that would otherwise be
 * silent, what a wake does with it once the app has taken it over while
 * the wake ran, also when the wake lost track of a message and unless the
 * user dismissed it, what a wake is told once the user dismisses it, which
 * communities that dismissal goes on covering, what the open app takes
 * over when a dismissal covers every community, and what a notification
 * stands for once a wake could not say which communities it missed: the
 * app takes it over in any community and its dismissal covers every one.
 */
class PendingGenericTest {
    private val waiting = PendingGeneric(firstPostedAtMillis = 1_000, failedCommunityIds = setOf("a", "b"))

    // The same once the user has dismissed it, which covers both, and one
    // that waited on the first alone when the user dismissed it.
    private val dismissed = waiting.copy(dismissedThroughMillis = 1_000, dismissedCommunityIds = setOf("a", "b"))
    private val dismissedInA = PendingGeneric(1_000, setOf("a"), 1_000, setOf("a"))

    // One that could not say which communities it waited on, and the same
    // once the user has dismissed it, which covers every community.
    private val namesNone = waiting.copy(failedCommunityIds = emptySet())
    private val dismissedEverywhere = namesNone.copy(dismissedThroughMillis = 1_000)

    // A notification posted since that dismissal, which can't say what it
    // waits on either, so the dismissal still covers every community.
    private val postedSince = dismissedEverywhere.copy(firstPostedAtMillis = 3_000)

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
                "a wake that can't say what it missed leaves them, beside some it can't name",
                waiting,
                null,
                waiting.copy(unnamed = true),
            ),
            Failure("a record that names none already can't say", namesNone, null, namesNone),
            Failure(
                "a dismissed notification stays dismissed where it still fails",
                dismissed,
                setOf("a"),
                PendingGeneric(1_000, setOf("a"), 1_000, setOf("a")),
            ),
            Failure(
                "and covers what it covered after a wake that can't say what it missed",
                dismissed,
                null,
                dismissed.copy(unnamed = true),
            ),
            Failure(
                "a dismissal that covers every community is as it was after such a wake",
                dismissedEverywhere,
                null,
                dismissedEverywhere,
            ),
            Failure(
                "a dismissal that covers every community covers what the wake could not read",
                dismissedEverywhere,
                setOf("b"),
                PendingGeneric(1_000, setOf("b"), 1_000, setOf("b")),
            ),
            Failure(
                "and is dropped by a wake that read them all and keeps the notification for a lost message",
                dismissedEverywhere,
                emptySet(),
                namesNone,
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
                PendingGeneric(3_000, setOf("b"), 1_000, setOf("b")),
                3_000,
                3_000,
                listOf("b"),
            ),
            Dismissal(
                "and covers a community that has failed since the earlier one",
                PendingGeneric(3_000, setOf("a", "b"), 1_000, setOf("a")),
                3_000,
                3_000,
                listOf("a", "b"),
            ),
            Dismissal(
                "an earlier one does not move it back",
                PendingGeneric(3_000, setOf("b"), 3_000, setOf("b")),
                1_000,
                3_000,
                listOf("b"),
            ),
            Dismissal(
                "or cover a community that has failed since",
                PendingGeneric(3_000, setOf("a", "b"), 3_000, setOf("a")),
                1_000,
                3_000,
                listOf("a"),
            ),
            Dismissal(
                "and neither does a second word of the same one",
                PendingGeneric(3_000, setOf("a", "b"), 3_000, setOf("a")),
                3_000,
                3_000,
                listOf("a"),
            ),
        )
        for (row in rows) {
            val dismissed = row.current.afterDismissal(row.postedAtMillis)
            assertEquals(
                row.current.copy(
                    dismissedThroughMillis = row.expectedThrough,
                    dismissedCommunityIds = row.expectedCommunities.toSet(),
                ),
                dismissed,
                row.why,
            )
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

    private class Scope(
        val why: String,
        val record: PendingGeneric?,
        val expected: PendingGeneric?,
        /** The communities a wake is told the dismissal covers, or null when it is told of none. */
        val expectedCommunities: List<String>?,
    )

    @Test
    fun aDismissalCoversOnlyTheCommunitiesItsNotificationWaitedOn() {
        // A notification that waited on the first community was dismissed.
        // The wake after it posts its own notification at 2 seconds, before
        // it knows what it missed.
        val posted = PendingGeneric.afterNewPost(dismissedInA, null, NOW)
        assertEquals(PendingGeneric(NOW, setOf("a"), 1_000, setOf("a"), unnamed = true), posted)
        // Both communities fail, so the second is waited on and not covered.
        val both = PendingGeneric(NOW, setOf("a", "b"), 1_000, setOf("a"))
        val rows = listOf(
            Scope(
                "a wake reads the first and can't read the second, which was read when the user dismissed",
                PendingGeneric.afterNewPost(dismissedInA, setOf("b"), NOW),
                PendingGeneric(NOW, setOf("b")),
                null,
            ),
            Scope(
                "the same, named after that wake's own notification",
                PendingGeneric.afterFailure(posted, setOf("b"), NOW),
                PendingGeneric(NOW, setOf("b")),
                null,
            ),
            Scope(
                "a wake can't read either: only the first is covered",
                PendingGeneric.afterNewPost(dismissedInA, setOf("a", "b"), NOW),
                both,
                listOf("a"),
            ),
            Scope(
                "the same, named after that wake's own notification",
                PendingGeneric.afterFailure(posted, setOf("a", "b"), NOW),
                both,
                listOf("a"),
            ),
            Scope(
                "a later wake then reads the first: nothing is left covered",
                both.afterWake(setOf("b")),
                PendingGeneric(NOW, setOf("b")),
                null,
            ),
            Scope(
                "or the second",
                both.afterWake(setOf("a")),
                PendingGeneric(NOW, setOf("a"), 1_000, setOf("a")),
                listOf("a"),
            ),
            Scope("a wake that can't say what it missed leaves it", both.afterWake(null), both, listOf("a")),
            Scope(
                "the app is open in the first: nothing is left covered",
                both.afterSeenInForeground("a"),
                PendingGeneric(NOW, setOf("b")),
                null,
            ),
            Scope(
                "or in the second",
                both.afterSeenInForeground("b"),
                PendingGeneric(NOW, setOf("a"), 1_000, setOf("a")),
                listOf("a"),
            ),
            Scope(
                "a wake that read every community keeps its own notification for a lost message",
                PendingGeneric.afterFailure(posted, emptySet(), NOW),
                PendingGeneric(NOW, emptySet()),
                null,
            ),
            Scope(
                "a record no change leaves, which names communities and covers none, withholds nothing",
                waiting.copy(dismissedThroughMillis = 1_000),
                waiting.copy(dismissedThroughMillis = 1_000),
                null,
            ),
        )
        for (row in rows) {
            assertEquals(row.expected, row.record, row.why)
            val arguments = row.expectedCommunities?.let {
                mapOf("dismissedThroughMillis" to 1_000L, "dismissedCommunityIds" to it)
            }
            assertEquals(arguments.orEmpty(), row.record?.wakeArguments(), row.why)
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
        val rows = listOf(
            NewPost("the first one", null, setOf("a"), PendingGeneric(NOW, setOf("a"))),
            NewPost(
                "after one the user opened the app from, nothing it waited on is kept",
                waiting,
                null,
                PendingGeneric(NOW, emptySet()),
            ),
            NewPost(
                "after one the user dismissed, by a wake that names what it missed, one of them only now",
                dismissed,
                setOf("b", "c"),
                PendingGeneric(NOW, setOf("b", "c"), 1_000, setOf("b")),
            ),
            NewPost(
                "after one the user dismissed, by a wake that can't say what it missed",
                dismissed,
                null,
                PendingGeneric(NOW, setOf("a", "b"), 1_000, setOf("a", "b"), unnamed = true),
            ),
            NewPost(
                "after a dismissal that covers every community, by a wake that names what it missed",
                dismissedEverywhere,
                setOf("b"),
                PendingGeneric(NOW, setOf("b"), 1_000, setOf("b")),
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
            Wake("one that can't say what it waits on goes when a wake reads some", namesNone, setOf("a"), null),
            Wake("and when a wake can't say which it missed", namesNone, null, null),
            Wake(
                "a dismissal that covers every community waits on the ones a wake could not read",
                dismissedEverywhere,
                setOf("b", "c"),
                PendingGeneric(1_000, setOf("b", "c"), 1_000, setOf("b", "c")),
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
                dismissed,
                setOf("b", "c"),
                PendingGeneric(1_000, setOf("b"), 1_000, setOf("b")),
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
            Seen("it can't say what it waits on, so any community takes it over", namesNone, "a", null, true),
            Seen(
                "a dismissal that covers every community is kept: this is only one of them",
                dismissedEverywhere,
                "a",
                dismissedEverywhere,
                false,
            ),
            Seen(
                "and so is one with a notification posted since, which is now handed over",
                postedSince,
                "a",
                dismissedEverywhere,
                true,
            ),
            Seen(
                "a dismissal that names its communities is forgotten once the app has been in each",
                PendingGeneric(1_000, setOf("b"), 1_000, setOf("b")),
                "b",
                null,
                true,
            ),
        )
        for (row in rows) {
            assertEquals(row.expected, row.current.afterSeenInForeground(row.communityId), row.why)
            // Whether that report takes something over, with no
            // notification showing.
            assertEquals(
                row.handsOver,
                PendingGeneric.handsOverIn(row.current, row.communityId, showing = false),
                row.why,
            )
        }
    }

    private class HandOver(
        val why: String,
        val record: PendingGeneric?,
        val showing: Boolean,
        val expected: Boolean,
    )

    @Test
    fun theAppTakesOverOnceFromANotificationPostedSinceADismissalThatCoversEveryCommunity() {
        val rows = listOf(
            HandOver("the dismissed notification leaves nothing to take over", dismissedEverywhere, false, false),
            HandOver("the record answers, whatever is showing", dismissedEverywhere, true, false),
            HandOver("a notification posted since is taken over", postedSince, true, true),
            HandOver("also once a tap has removed it", postedSince, false, true),
            HandOver("once only: the app's report ends it", postedSince.afterSeenInForeground("b"), false, false),
            HandOver("the user dismissing it ends it too", postedSince.afterDismissal(3_000), false, false),
            HandOver(
                "and so does a dismissal of it that arrives after the app's report",
                postedSince.afterSeenInForeground("b")?.afterDismissal(3_000),
                false,
                false,
            ),
            HandOver(
                "a notification posted on a clock set back since the dismissal is taken over",
                PendingGeneric.afterNewPost(dismissedEverywhere, null, 500),
                false,
                true,
            ),
            HandOver(
                "a dismissal that names its communities is taken over in each",
                dismissed,
                false,
                true,
            ),
            HandOver("so is a notification the user did not dismiss", namesNone, false, true),
            HandOver("with no record, a notification kept for a lost message is taken over", null, true, true),
            HandOver("with no record and nothing showing there is nothing to take over", null, false, false),
        )
        for (row in rows) {
            assertEquals(row.expected, PendingGeneric.handsOverIn(row.record, "a", row.showing), row.why)
        }

        // What ends the app's part leaves the dismissal as it was, or moves
        // it on, and a wake is told of it.
        assertEquals(dismissedEverywhere, postedSince.afterSeenInForeground("b"))
        assertEquals(
            PendingGeneric(3_000, emptySet(), dismissedThroughMillis = 3_000),
            postedSince.afterDismissal(3_000),
        )
        assertEquals(
            PendingGeneric(1_000, emptySet(), dismissedThroughMillis = 3_000),
            postedSince.afterSeenInForeground("b")?.afterDismissal(3_000),
        )

        // A notification posted on a clock set back is given the first time
        // after the dismissal. One posted years later keeps the dismissal
        // like any other, and a wake is still told of it.
        assertEquals(
            PendingGeneric(1_001, emptySet(), dismissedThroughMillis = 1_000),
            PendingGeneric.afterNewPost(dismissedEverywhere, null, 500),
        )
        val late = 1_000 + 3 * 365 * 24 * 60 * 60 * 1000L
        val postedLate = PendingGeneric.afterNewPost(dismissedEverywhere, null, late)
        assertEquals(PendingGeneric(late, emptySet(), dismissedThroughMillis = 1_000), postedLate)
        assertEquals(
            mapOf("dismissedThroughMillis" to 1_000L, "dismissedCommunityIds" to emptyList<String>()),
            postedLate.wakeArguments(),
        )
    }

    private class Unnamed(
        val why: String,
        val record: PendingGeneric?,
        val expected: PendingGeneric?,
        /** Whether the app then has something to take over in a community the record does not name. */
        val handsOverElsewhere: Boolean,
    )

    @Test
    fun aNotificationThatCantNameEveryCommunityIsTakenOverInAnyAndItsDismissalCoversEveryOne() {
        // A card that waits on the first community, which a later wake
        // posted again, or left standing, without saying what it missed.
        val inA = PendingGeneric(1_000, setOf("a"), alertedAtMillis = 1_000)
        val more = inA.copy(unnamed = true)
        // The card a wake that can't say what it missed posts after one
        // that waited on the first community was dismissed.
        val since = PendingGeneric(NOW, setOf("a"), 1_000, setOf("a"), unnamed = true)
        val everywhere = PendingGeneric(NOW, emptySet(), dismissedThroughMillis = NOW)
        val rows = listOf(
            Unnamed("a card that names what it waits on", inA, inA, false),
            Unnamed(
                "a wake that can't say what it missed leaves it standing",
                PendingGeneric.afterFailure(inA, null, NOW),
                more,
                true,
            ),
            Unnamed("a second such wake changes nothing", PendingGeneric.afterFailure(more, null, NOW), more, true),
            Unnamed("nor does one that alerted with messages of its own", more.afterWake(null), more, true),

            // What ends it: a wake that names what it could not read, and
            // the app open in any community.
            Unnamed(
                "the wake's result names what it could not read",
                PendingGeneric.afterFailure(more, setOf("a", "b"), NOW),
                inA.copy(failedCommunityIds = setOf("a", "b")),
                false,
            ),
            Unnamed("a later wake still can't read the first", more.afterWake(setOf("a", "b")), inA, false),
            Unnamed(
                "a later wake reads the first: what it can't name is not waited on",
                more.afterWake(setOf("b")),
                null,
                false,
            ),
            Unnamed("a later wake reads every community", more.afterWake(emptySet()), null, false),
            Unnamed(
                "the app is open in a community it does not name, which takes that part over",
                more.afterSeenInForeground("c"),
                inA,
                false,
            ),
            Unnamed(
                "the app is open in the one it names, which takes all of it over",
                more.afterSeenInForeground("a"),
                null,
                false,
            ),

            // The user dismisses it: the dismissal covers every community,
            // from its first post, and the app has nothing to take over.
            Unnamed(
                "the user dismisses it",
                more.afterDismissal(1_000),
                PendingGeneric(1_000, emptySet(), dismissedThroughMillis = 1_000, alertedAtMillis = 1_000),
                false,
            ),
            Unnamed(
                "the same once its wake's result names what it could not read: only those",
                PendingGeneric.afterFailure(more, setOf("a", "b"), NOW).afterDismissal(1_000),
                PendingGeneric(1_000, setOf("a", "b"), 1_000, setOf("a", "b"), alertedAtMillis = 1_000),
                false,
            ),
            Unnamed(
                "and once the app has been open in a community it does not name: only the first",
                more.afterSeenInForeground("c")?.afterDismissal(1_000),
                PendingGeneric(1_000, setOf("a"), 1_000, setOf("a"), alertedAtMillis = 1_000),
                false,
            ),

            // After a dismissal in the first community, a wake for a
            // message in the second ends with no result and posts a card.
            Unnamed(
                "a card posted since a dismissal, by a wake that can't say what it missed",
                PendingGeneric.afterNewPost(dismissedInA, null, NOW),
                since,
                true,
            ),
            Unnamed(
                "the user dismisses that one too: every community is covered",
                since.afterDismissal(NOW),
                everywhere,
                false,
            ),
            Unnamed("a second word of the first dismissal changes nothing", since.afterDismissal(1_000), since, true),
            Unnamed(
                "the wake's result names the second: the first dismissal covered only the first",
                PendingGeneric.afterFailure(since, setOf("b"), NOW),
                PendingGeneric(NOW, setOf("b")),
                false,
            ),
            Unnamed(
                "the app is open in the second, and the first stays covered",
                since.afterSeenInForeground("b"),
                PendingGeneric(NOW, setOf("a"), 1_000, setOf("a")),
                false,
            ),
            Unnamed(
                "the card after that one was dismissed too, by a wake that names what it missed",
                PendingGeneric.afterNewPost(since.afterDismissal(NOW), setOf("b"), NOW + 1_000),
                PendingGeneric(NOW + 1_000, setOf("b"), NOW, setOf("b")),
                false,
            ),

            // A record that names no community has rules of its own.
            Unnamed(
                "a new card that can't say what it waits on",
                PendingGeneric.afterNewPost(null, null, NOW),
                PendingGeneric(NOW, emptySet()),
                true,
            ),
            Unnamed(
                "a card posted after one the user opened the app from",
                PendingGeneric.afterNewPost(more, null, NOW),
                PendingGeneric(NOW, emptySet()),
                true,
            ),
        )
        for (row in rows) {
            assertEquals(row.expected, row.record, row.why)
            assertEquals(
                row.handsOverElsewhere,
                PendingGeneric.handsOverIn(row.record, "c", showing = false),
                row.why,
            )
        }

        // Before the second dismissal a wake is told of the first, which
        // covers the first community. After it a wake is told that every
        // community is covered, through the newer card's first post, so
        // the message that card was posted for is withheld wherever it is.
        assertEquals(
            mapOf("dismissedThroughMillis" to 1_000L, "dismissedCommunityIds" to listOf("a")),
            since.wakeArguments(),
        )
        assertEquals(
            mapOf("dismissedThroughMillis" to NOW, "dismissedCommunityIds" to emptyList<String>()),
            since.afterDismissal(NOW).wakeArguments(),
        )
        // A card that was not dismissed tells a wake nothing.
        assertEquals(emptyMap(), more.wakeArguments())
        // The app takes over in the community it names as before.
        assertEquals(true, PendingGeneric.handsOverIn(more, "a", showing = false))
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
        // time, and the app can take that over too.
        val own = PendingGeneric.afterNewPost(null, null, 1_000)
        assertEquals(null, own.afterSeenInForeground("a"))
        val again = PendingGeneric.afterNewPost(null, b, NOW)
        assertEquals(PendingGeneric(NOW, b), again)
        assertEquals(false, PendingGeneric.handsOverIn(again, "a", showing = true))
        assertEquals(true, PendingGeneric.handsOverIn(again, "b", showing = true))
    }

    private class Lost(
        val why: String,
        val failed: Set<String>?,
        val seen: Set<String>,
        val postedThisWake: Boolean,
        val showing: Boolean,
        val dismissed: Boolean,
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
            Lost("a wake that has not posted it posts it", b, none, false, false, false, post, b),
            Lost("so does one that can't say what it missed", null, none, false, false, false, post, null),
            Lost("and one the app reported to", both, a, false, false, false, post, both),
            Lost("one still showing is posted with the mark", b, none, true, true, false, post, b),
            Lost("so is one a report left showing", both, a, true, true, false, post, both),

            // The one the wake posted is gone.
            Lost("neither a report nor a dismissal: the user cleared it", b, none, true, false, false, leave, b),
            Lost("a report: the app removed it, and it waits on the rest", both, a, true, false, false, postAgain, b),
            Lost("a report, and the wake read every other community", a, a, true, false, false, postAgain, none),
            Lost("a report, and the wake read everything", none, a, true, false, false, postAgain, none),
            Lost("a report, and the wake can't say what it missed", null, a, true, false, false, postAgain, null),
            Lost("a dismissal: the user cleared it", b, none, true, false, true, leave, b),
            Lost("both: the user dismissed it before the app reported", both, a, true, false, true, leave, both),
        )
        for (row in rows) {
            assertEquals(
                LostStandIn(row.step, row.waiting),
                PendingGeneric.lostStandInAfter(row.failed, row.seen, row.postedThisWake, row.showing, row.dismissed),
                row.why,
            )
        }

        // Whether the user dismissed it is read from the record. A wake's
        // own notification, posted at 1 second, names no community, so
        // the app's report ends its record: nothing says it was dismissed.
        val own = PendingGeneric.afterNewPost(null, null, 1_000)
        assertEquals(false, PendingGeneric.userDismissed(own, 1_000))
        assertEquals(null, own.afterSeenInForeground("a"))
        assertEquals(false, PendingGeneric.userDismissed(null, 1_000))
        // The user's dismissal is recorded under that time, and a report
        // made afterwards leaves it on record.
        val swiped = own.afterDismissal(1_000)
        assertEquals(true, PendingGeneric.userDismissed(swiped, 1_000))
        assertEquals(true, PendingGeneric.userDismissed(swiped.afterSeenInForeground("a"), 1_000))
        // A dismissal of an earlier notification is not one of the wake's,
        // before the app takes the wake's over and after. A dismissal of
        // the wake's own is.
        assertEquals(false, PendingGeneric.userDismissed(postedSince, 3_000))
        assertEquals(false, PendingGeneric.userDismissed(postedSince.afterSeenInForeground("a"), 3_000))
        assertEquals(true, PendingGeneric.userDismissed(postedSince.afterDismissal(3_000), 3_000))
        // A wake that posted none had none dismissed.
        assertEquals(false, PendingGeneric.userDismissed(swiped, null))
        // A record that names its communities goes, dismissal and all,
        // once the app has been open in each, and then reads as not
        // dismissed.
        assertEquals(true, PendingGeneric.userDismissed(dismissedInA, 1_000))
        assertEquals(false, PendingGeneric.userDismissed(dismissedInA.afterSeenInForeground("a"), 1_000))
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
        // One posted, with an alert, since a dismissal that covers every
        // community, and the same posted without one.
        val alertedSince = postedSince.copy(alertedAtMillis = 3_000)
        val a = setOf("a")
        val rows = listOf(
            // A notification posted while none is showing.
            Alert("a new one that alerts", PendingGeneric.afterNewPost(null, a, NOW, alerts = true), NOW),
            Alert("a new one posted silently, or in a channel turned off", PendingGeneric.afterNewPost(null, a, NOW), null),
            Alert(
                "a new one after one that alerted and was dismissed: that alert was not this one's",
                PendingGeneric.afterNewPost(alerted.afterDismissal(1_000), null, NOW),
                null,
            ),
            Alert(
                "a new one that alerts on a clock set back since a dismissal: at its first post time",
                PendingGeneric.afterNewPost(dismissedEverywhere, null, 500, alerts = true),
                1_001,
            ),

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
            Alert("the app open in one of them", alerted.afterSeenInForeground("a"), 1_000),
            Alert("the user dismissing it", alerted.afterDismissal(1_000), 1_000),
            Alert("the same for one that never alerted", waiting.afterDismissal(1_000), null),

            // The app's report under a dismissal that covers every
            // community takes the record back to the dismissed
            // notification, and the time it alerted with it.
            Alert("a notification posted since, which alerted, is handed over", alertedSince.afterSeenInForeground("a"), 1_000),
            Alert("one posted since that did not alert", postedSince.afterSeenInForeground("a"), null),
            Alert(
                "nothing was posted since: the dismissed one's alert stays",
                dismissedEverywhere.copy(alertedAtMillis = 1_000).afterSeenInForeground("a"),
                1_000,
            ),
        )
        for (row in rows) {
            assertEquals(row.expectedAlertedAt, row.record?.alertedAtMillis, row.why)
        }

        // Nothing else of the record changes with the alert.
        assertEquals(
            PendingGeneric(NOW, setOf("b", "c"), 1_000, setOf("b"), alertedAtMillis = NOW),
            PendingGeneric.afterNewPost(dismissed, setOf("b", "c"), NOW, alerts = true),
        )
        assertEquals(
            PendingGeneric(1_000, setOf("b", "c"), alertedAtMillis = NOW),
            PendingGeneric.afterFailure(waiting, setOf("b", "c"), NOW, alerts = true),
        )
        assertEquals(dismissedEverywhere.copy(alertedAtMillis = 1_000), alertedSince.afterSeenInForeground("a"))
    }

    private companion object {
        const val NOW = 5_000L
    }
}
