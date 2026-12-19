package xyz.block.buzz.wear.core

import kotlin.test.*

class RecentDmsTest {
    private fun message(room: String, time: Long) =
        NostrEvent("id", "sender", time, 9, listOf(listOf("h", room)), "", "")

    @Test fun excludesBusyRoomsAndDeduplicatesPeople() {
        val peers = mapOf("a" to "alice", "other" to "alice", "b" to "bob")
        var requests = 0
        val rooms = recentDmIds(peers) { remaining ->
            requests++
            if ("a" in remaining) listOf(message("a", 10), message("a", 20))
            else listOf(message("channel", 100), message("b", 1), message("other", 3))
        }
        assertEquals(listOf("a", "b"), rooms)
        assertEquals(2, requests)
    }

    @Test fun limitsToSixAndStopsOnEmptyHistory() {
        val peers = (1..9).associate { it.toString() to "peer$it" }
        assertEquals(listOf("9", "8", "7", "6", "5", "4"),
            recentDmIds(peers) { ids -> ids.map { message(it, it.toLong()) } })
        assertTrue(recentDmIds(peers) { emptyList() }.isEmpty())
        assertTrue(recentDmIds(emptyMap()) { error("No rooms to query") }.isEmpty())
    }
}
