package xyz.block.buzz.mobile

import kotlin.test.Test
import kotlin.test.assertEquals

class PushWakeCardTest {
    private fun message(id: String, at: Long, root: String?) =
        CardMessage(
            eventId = id,
            atMillis = at,
            target = root?.let { mapOf("channelId" to "room", "eventId" to id, "threadRootId" to it) },
            message = id,
        )

    @Test
    fun anOlderMentionArrivingLaterKeepsTheNewestThreadsTapAndTime() {
        // The newer personal mention, in one thread, was shown first; the older
        // group mention, in another thread of the same room, arrives next.
        val newer = message("newer", 2_000, root = "thread-a")
        val older = message("older", 1_000, root = "thread-b")

        val card = mergeCard(retained = listOf(newer), incoming = listOf(older))

        assertEquals(listOf("older", "newer"), card.messages.map { it.message })
        assertEquals(2_000L, card.atMillis)
        assertEquals("thread-a", card.target?.get("threadRootId"))
    }

    @Test
    fun aNewerMessageTakesTheTapAndOneAlreadyShownIsNotAddedAgain() {
        val first = message("first", 1_000, root = "thread-a")
        val next = message("next", 3_000, root = "thread-b")

        val card = mergeCard(retained = listOf(first), incoming = listOf(first, next))

        assertEquals(listOf("first", "next"), card.messages.map { it.message })
        assertEquals(3_000L, card.atMillis)
        assertEquals("thread-b", card.target?.get("threadRootId"))
    }

    @Test
    fun aRetainedMessageWithoutATargetLeavesTheTapToTheNewestThatHasOne() {
        val legacy = message("legacy", 5_000, root = null)
        val incoming = message("incoming", 4_000, root = "thread-a")

        val card = mergeCard(retained = listOf(legacy), incoming = listOf(incoming))

        assertEquals(5_000L, card.atMillis)
        assertEquals("thread-a", card.target?.get("threadRootId"))
    }
}
