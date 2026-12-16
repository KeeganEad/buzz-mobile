package xyz.block.buzz.mobile

import android.content.SharedPreferences
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

/**
 * The saved record of the generic notification, through the store: every
 * field is read back by a second store, as a new process has, the app's
 * report and a foreground wake save nothing beside the record, and no
 * change waits for the file to be written. An unnamed record saves no
 * distinction between an unknown failure and a lost message.
 */
class PendingGenericStoreTest {
    private val saved = InMemoryPreferences()
    private var clock = 1_000L
    private val store = PendingGenericStore(saved) { clock }

    /** What a store in a new process reads, on a clock of its own. */
    private fun savedRecord(): PendingGeneric? = PendingGenericStore(saved) { -1 }.read()

    @Test
    fun theSavedRecordIsReadBackByALaterStore() {
        // Nothing is on record, and the app's report that it is open in a
        // community saves nothing.
        assertNull(store.read())
        assertNull(store.recordSeenInForeground("a"))
        assertEquals(emptySet(), savedKeys())

        // A notification that waits on two communities. A second store
        // reads it.
        val waiting = PendingGeneric(1_000, setOf("a", "b"))
        assertEquals(waiting, store.recordFailure(setOf("a", "b"), newNotification = true))
        assertEquals(waiting, savedRecord())

        // A wake reads one of them, and the app is then open in the other:
        // no record is left saved, and nothing of the app's report is
        // kept for a later wake.
        assertEquals(setOf("b"), store.recordWake(setOf("b"))?.failedCommunityIds)
        assertNull(store.recordSeenInForeground("b"))
        assertNull(savedRecord())
        assertEquals(emptySet(), savedKeys())

        // Every change above was read back as soon as it was made, and none
        // of them held its caller until the file was written. The caller is
        // the main thread for the app's report and a wake's callbacks.
        assertEquals(0, saved.writesWaitedFor)
    }

    private class Seen(
        val why: String,
        val failed: Set<String>?,
        val communityId: String,
        val expected: PendingGeneric?,
    )

    @Test
    fun foregroundReportsSaveOnlyWhatTheNotificationStillWaitsOn() {
        val b = PendingGeneric(1_000, setOf("b"))
        val both = PendingGeneric(1_000, setOf("a", "b"))
        val rows = listOf(
            Seen("named record: A's report leaves B", both.failedCommunityIds, "a", b),
            Seen("named record: its only community reports", b.failedCommunityIds, "b", null),
            Seen("named record: an unrelated report leaves it", both.failedCommunityIds, "c", both),
            Seen("unnamed unknown failure: any report removes it", null, "a", null),
            Seen("unnamed lost message: any report removes it too", emptySet(), "c", null),
        )
        for (row in rows) {
            store.clear()
            val initial = PendingGeneric(1_000, row.failed.orEmpty())
            assertEquals(initial, store.recordFailure(row.failed, newNotification = true), row.why)
            assertEquals(initial, savedRecord(), row.why)
            assertEquals(recordKeys, savedKeys(), row.why)
            assertEquals(row.expected, store.recordSeenInForeground(row.communityId), row.why)
            assertEquals(row.expected, savedRecord(), row.why)
            assertEquals(if (row.expected == null) emptySet() else recordKeys, savedKeys(), row.why)
        }
        assertEquals(0, saved.writesWaitedFor)
    }

    private class ForegroundWake(
        val why: String,
        val earlierRecord: Boolean,
        val postedThisWake: Boolean,
        val failed: Set<String>?,
        val expected: PendingGeneric?,
    )

    @Test
    fun foregroundWakesReadBackOnlyTheEarlierRecordThatStillNeedsItsCue() {
        val earlier = PendingGeneric(1_000, setOf("b"))
        val b = setOf("b")
        val c = setOf("c")
        val none = emptySet<String>()
        val rows = listOf(
            ForegroundWake("earlier B still fails after A's report", true, false, b, earlier),
            ForegroundWake("earlier B answered; only C fails", true, false, c, null),
            ForegroundWake("unknown failures keep earlier B", true, false, null, earlier),
            ForegroundWake("every community answered: earlier B ends", true, false, none, null),
            ForegroundWake("own post ends even when B fails", true, true, b, null),
            ForegroundWake("own post ends even when C fails", true, true, c, null),
            ForegroundWake("own post ends even with unknown failures", true, true, null, null),
            ForegroundWake("own post ends when all answered", true, true, none, null),
            ForegroundWake("no record and own post: B fails", false, true, b, null),
            ForegroundWake("no record and own post: C fails", false, true, c, null),
            ForegroundWake("no record and own post: unknown failures", false, true, null, null),
            ForegroundWake("no record and own post: all answered", false, true, none, null),
            ForegroundWake("no record and no own post: B fails", false, false, b, null),
            ForegroundWake("no record and no own post: C fails", false, false, c, null),
            ForegroundWake("no record and no own post: unknown failures", false, false, null, null),
            ForegroundWake("no record and no own post: all answered", false, false, none, null),
        )
        for (row in rows) {
            store.clear()
            clock = 1_000
            if (row.earlierRecord) {
                store.recordFailure(setOf("b"), newNotification = true)
                // The later wake's timer only refreshes the showing card.
                clock = 2_000
                val refreshed = earlier
                assertEquals(refreshed, store.recordFailure(null, newNotification = false), row.why)
                assertEquals(refreshed, savedRecord(), row.why)
                // The report itself leaves B waiting, at the original time.
                assertEquals(earlier, store.recordSeenInForeground("a"), row.why)
                assertEquals(earlier, savedRecord(), row.why)
                assertEquals(recordKeys, savedKeys(), row.why)
            } else {
                assertNull(store.recordSeenInForeground("a"), row.why)
                assertNull(savedRecord(), row.why)
                assertEquals(emptySet(), savedKeys(), row.why)
            }
            assertEquals(row.expected, store.recordForegroundWake(row.postedThisWake, row.failed), row.why)
            assertEquals(row.expected, savedRecord(), row.why)
            assertEquals(if (row.expected == null) emptySet() else recordKeys, savedKeys(), row.why)
        }
        assertEquals(0, saved.writesWaitedFor)
    }

    private val recordKeys = setOf(
        "pending_generic.first_posted_at",
        "pending_generic.failed_community_ids",
    )

    /** Every key the store has saved: the record's, since it saves nothing else. */
    private fun savedKeys(): Set<String> = saved.all.keys.toSet()
}

/**
 * Preferences held in memory. An edit changes them when it is saved, by
 * `apply()` or by `commit()`. On Android `commit()` returns once the file is
 * written, and `apply()` leaves the file to be written afterwards.
 */
private class InMemoryPreferences : SharedPreferences {
    private val values = mutableMapOf<String, Any>()

    /** How many edits were saved with `commit()`, which holds its caller until the file is written. */
    var writesWaitedFor = 0
        private set

    override fun getAll(): MutableMap<String, *> = values.toMutableMap()

    override fun getString(key: String, defValue: String?): String? = values[key] as String? ?: defValue

    @Suppress("UNCHECKED_CAST")
    override fun getStringSet(key: String, defValues: MutableSet<String>?): MutableSet<String>? =
        (values[key] as Set<String>?)?.toMutableSet() ?: defValues

    override fun getInt(key: String, defValue: Int): Int = values[key] as Int? ?: defValue

    override fun getLong(key: String, defValue: Long): Long = values[key] as Long? ?: defValue

    override fun getFloat(key: String, defValue: Float): Float = values[key] as Float? ?: defValue

    override fun getBoolean(key: String, defValue: Boolean): Boolean = values[key] as Boolean? ?: defValue

    override fun contains(key: String): Boolean = key in values

    override fun edit(): SharedPreferences.Editor = Edit()

    override fun registerOnSharedPreferenceChangeListener(
        listener: SharedPreferences.OnSharedPreferenceChangeListener,
    ) = Unit

    override fun unregisterOnSharedPreferenceChangeListener(
        listener: SharedPreferences.OnSharedPreferenceChangeListener,
    ) = Unit

    private inner class Edit : SharedPreferences.Editor {
        // A null value removes the key.
        private val changes = mutableMapOf<String, Any?>()
        private var clears = false

        private fun set(key: String, value: Any?): SharedPreferences.Editor {
            changes[key] = value
            return this
        }

        override fun putString(key: String, value: String?) = set(key, value)

        override fun putStringSet(key: String, values: MutableSet<String>?) = set(key, values?.toSet())

        override fun putInt(key: String, value: Int) = set(key, value)

        override fun putLong(key: String, value: Long) = set(key, value)

        override fun putFloat(key: String, value: Float) = set(key, value)

        override fun putBoolean(key: String, value: Boolean) = set(key, value)

        override fun remove(key: String) = set(key, null)

        override fun clear(): SharedPreferences.Editor {
            clears = true
            return this
        }

        override fun commit(): Boolean {
            writesWaitedFor += 1
            apply()
            return true
        }

        override fun apply() {
            if (clears) values.clear()
            for ((key, value) in changes) {
                if (value == null) values.remove(key) else values[key] = value
            }
        }
    }
}
