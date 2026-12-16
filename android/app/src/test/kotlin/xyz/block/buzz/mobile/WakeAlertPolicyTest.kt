package xyz.block.buzz.mobile

import android.app.NotificationManager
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
            Row("interruptions blocked", interruptions = false, expected = false),
        )
        for (row in rows) {
            assertEquals(
                row.expected,
                WakeAlertPolicy.canAlert(row.enabled, row.importance, row.sound, row.vibration, row.interruptions),
                row.why,
            )
        }
    }

    @Test
    fun priorityDndCreditsOnlyKnownMessageAllowances() {
        data class Row(
            val why: String,
            val sdk: Int,
            val filter: Int = NotificationManager.INTERRUPTION_FILTER_PRIORITY,
            val anyone: Boolean = false,
            val bypass: Boolean = false,
            val expected: Boolean,
        )
        val rows = listOf(
            Row("all interruptions", 35, filter = NotificationManager.INTERRUPTION_FILTER_ALL, expected = true),
            Row("API 29 has no consolidated policy", 29, anyone = true, expected = false),
            Row("API 29 channel bypass", 29, bypass = true, expected = true),
            Row("API 30 messages from anyone", 30, anyone = true, expected = true),
            Row("API 30 channel bypass", 30, bypass = true, expected = true),
            Row("API 34 channel bypass", 34, bypass = true, expected = true),
            Row("API 35 messages from anyone", 35, anyone = true, expected = true),
            Row("API 35 bypass alone is uncertain", 35, bypass = true, expected = false),
            Row("future modes still need a known allowance", 36, bypass = true, expected = false),
            Row("priority without an allowance", 30, expected = false),
            Row("contacts or starred senders only", 35, expected = false),
            Row(
                "alarms only", 34, filter = NotificationManager.INTERRUPTION_FILTER_ALARMS,
                anyone = true, bypass = true, expected = false,
            ),
            Row(
                "total silence", 35, filter = NotificationManager.INTERRUPTION_FILTER_NONE,
                anyone = true, bypass = true, expected = false,
            ),
            Row(
                "unknown filter", 35, filter = NotificationManager.INTERRUPTION_FILTER_UNKNOWN,
                anyone = true, bypass = true, expected = false,
            ),
        )
        for (row in rows) {
            assertEquals(
                row.expected,
                WakeAlertPolicy.interruptionsAllowed(row.sdk, row.filter, row.anyone, row.bypass),
                row.why,
            )
        }
    }
}
