package xyz.block.buzz.mobile

import androidx.core.app.NotificationManagerCompat
import kotlin.test.Test
import kotlin.test.assertEquals

class WakeAlertPolicyTest {
    @Test
    fun onlyAnAlertStillStandingFromThisWakeSilencesItsMessages() {
        data class Row(val why: String, val posts: List<Boolean>, val removed: Boolean, val expected: Boolean)
        val rows = listOf(
            Row("a fast wake, including after an earlier wake's card", emptyList(), false, false),
            Row("this wake's generic alerted", listOf(true), false, true),
            Row("this wake's generic was silent or unable to alert", listOf(false), false, false),
            Row("a silent re-post keeps this wake's earlier alert", listOf(true, false), false, true),
            Row("a later post in this wake alerts", listOf(false, true), false, true),
            Row("removed before another result in this wake", listOf(true), true, false),
        )
        // An earlier wake may have alerted, but no state is shared with it.
        val previous = WakeGenericState().apply { posted(alerted = true) }
        for (row in rows) {
            val state = WakeGenericState()
            row.posts.forEach { state.posted(it) }
            if (row.removed) state.removed()
            assertEquals(row.expected, state.alerted, row.why)
            assertEquals(row.posts.isNotEmpty() && !row.removed, state.shown, row.why)
        }
        assertEquals(true, previous.alerted)
    }

    @Test
    fun onlyAChannelThatCanAlertSilencesTheSameWakesMessages() {
        data class Row(
            val why: String,
            val enabled: Boolean = true,
            val importance: Int = NotificationManagerCompat.IMPORTANCE_DEFAULT,
            val sound: Boolean = true,
            val vibration: Boolean = false,
            val interruptions: Boolean = true,
            val expected: Boolean,
        )
        val rows = listOf(
            Row("sound", expected = true),
            Row("vibration alone", sound = false, vibration = true, expected = true),
            Row("sound and vibration", vibration = true, expected = true),
            Row("neither sound nor vibration", sound = false, expected = false),
            Row("notifications denied", enabled = false, expected = false),
            Row("channel blocked or missing", importance = NotificationManagerCompat.IMPORTANCE_NONE, expected = false),
            Row("channel silent", importance = NotificationManagerCompat.IMPORTANCE_LOW, expected = false),
            Row("high importance", importance = NotificationManagerCompat.IMPORTANCE_HIGH, expected = true),
            Row("Do Not Disturb, even with a bypass channel", interruptions = false, expected = false),
        )
        for (row in rows) {
            assertEquals(
                row.expected,
                WakeAlertPolicy.canAlert(row.enabled, row.importance, row.sound, row.vibration, row.interruptions),
                row.why,
            )
        }
    }
}
