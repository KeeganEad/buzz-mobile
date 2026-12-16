package xyz.block.buzz.mobile

import android.content.SharedPreferences
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

/**
 * The saved record of the generic notification, through the store: every
 * field is read back by a second store, as a new process has, the app's
 * report and a foreground wake save nothing beside the record and its
 * generation counter, and no change waits for the file to be written.
 * An unnamed record saves no distinction between an unknown failure and a lost message.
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
        assertEquals(false, store.recordDismissal(1))
        assertEquals(emptySet(), savedKeys())

        // A notification that waits on two communities. A second store
        // reads it.
        val waiting = PendingGeneric(1_000, setOf("a", "b"), generation = 1)
        assertEquals(waiting, store.recordFailure(setOf("a", "b"), newNotification = true))
        assertEquals(waiting, savedRecord())

        // A wake reads one of them, and the app is then open in the other:
        // no record is left saved, and nothing of the app's report is
        // kept for a later wake.
        val remaining = waiting.copy(failedCommunityIds = setOf("b"))
        assertEquals(remaining, store.recordWake(setOf("b")))
        assertEquals(remaining, savedRecord())
        assertNull(store.recordSeenInForeground("b"))
        assertNull(savedRecord())
        assertEquals(setOf(counterKey), savedKeys())
        assertEquals(1L, saved.getLong(counterKey, -1))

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
        for ((index, row) in rows.withIndex()) {
            store.clear()
            val generation = index.toLong() + 1
            val initial = PendingGeneric(1_000, row.failed.orEmpty(), generation)
            val expected = row.expected?.copy(generation = generation)
            assertEquals(initial, store.recordFailure(row.failed, newNotification = true), row.why)
            assertEquals(initial, savedRecord(), row.why)
            assertEquals(recordKeys, savedKeys(), row.why)
            assertEquals(expected, store.recordSeenInForeground(row.communityId), row.why)
            assertEquals(expected, savedRecord(), row.why)
            assertEquals(if (expected == null) setOf(counterKey) else recordKeys, savedKeys(), row.why)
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
            val initial = if (row.earlierRecord) {
                store.recordFailure(setOf("b"), newNotification = true)
            } else null
            val expected = row.expected?.copy(generation = requireNotNull(initial).generation)
            if (initial != null) {
                // The later wake's timer only refreshes the showing card.
                clock = 2_000
                assertEquals(initial, store.recordFailure(null, newNotification = false), row.why)
                assertEquals(initial, savedRecord(), row.why)
                // The report itself leaves B waiting, at the original time.
                assertEquals(earlier.copy(generation = initial.generation), store.recordSeenInForeground("a"), row.why)
                assertEquals(earlier.copy(generation = initial.generation), savedRecord(), row.why)
                assertEquals(recordKeys, savedKeys(), row.why)
            } else {
                assertNull(store.recordSeenInForeground("a"), row.why)
                assertNull(savedRecord(), row.why)
                assertEquals(setOf(counterKey), savedKeys(), row.why)
            }
            assertEquals(expected, store.recordForegroundWake(row.postedThisWake, row.failed), row.why)
            assertEquals(expected, savedRecord(), row.why)
            assertEquals(if (expected == null) setOf(counterKey) else recordKeys, savedKeys(), row.why)
        }
        assertEquals(0, saved.writesWaitedFor)
    }

    @Test
    fun generationsSurviveClearsAndRejectLateDeletesDespiteUnchangedOrRolledBackClocks() {
        data class Post(val time: Long, val clearFirst: Boolean, val failed: Set<String>?)

        val rows = listOf(
            Post(1_000, false, setOf("a")),
            Post(1_000, false, setOf("b")),
            Post(500, false, setOf("c")),
            Post(500, true, null),
            Post(100, true, emptySet()),
        )
        var previous: PendingGeneric? = null
        for ((index, row) in rows.withIndex()) {
            clock = row.time
            if (row.clearFirst) {
                store.clear()
                store.clear()
                assertNull(savedRecord())
                assertEquals(setOf(counterKey), savedKeys())
                assertEquals(previous!!.generation, saved.getLong(counterKey, -1))
            }
            // Recreate the store for each post, as when another process wakes.
            val nextStore = PendingGenericStore(saved) { clock }
            val current = PendingGeneric(row.time, row.failed.orEmpty(), generation = index.toLong() + 1)
            assertEquals(current, nextStore.recordFailure(row.failed, newNotification = !row.clearFirst))
            assertEquals(current, savedRecord())
            assertEquals(recordKeys, savedKeys())
            assertEquals(current.generation, saved.getLong(counterKey, -1))
            if (previous != null) {
                assertEquals(false, nextStore.recordDismissal(previous.generation))
                assertEquals(current, savedRecord())
            }
            assertEquals(false, nextStore.recordDismissal(0))
            assertEquals(current, savedRecord())
            // Re-naming a standing notification changes neither its time nor generation.
            assertEquals(current.copy(failedCommunityIds = setOf("updated")), nextStore.recordFailure(setOf("updated")))
            assertEquals(current.copy(failedCommunityIds = setOf("updated")), savedRecord())
            assertEquals(current.generation, saved.getLong(counterKey, -1))
            previous = current
        }

        val last = previous!!
        assertEquals(true, store.recordDismissal(last.generation))
        assertNull(savedRecord())
        assertEquals(setOf(counterKey), savedKeys())
        assertEquals(last.generation, saved.getLong(counterKey, -1))
        assertEquals(false, store.recordDismissal(last.generation))
        assertNull(savedRecord())

        // A dismissal is not a suppression record: a later wake may notify again.
        val later = PendingGeneric(clock, setOf("a"), generation = last.generation + 1)
        assertEquals(later, store.recordFailure(setOf("a")))
        assertEquals(later, savedRecord())
        assertEquals(false, store.recordDismissal(last.generation))
        assertEquals(later, savedRecord())
        assertEquals(recordKeys, savedKeys())
        assertEquals(0, saved.writesWaitedFor)
    }

    @Test
    fun legacyRecordsReadWithGenerationZeroButNoDeleteCanMatchZero() {
        saved.edit()
            .putLong("pending_generic.first_posted_at", 123)
            .putStringSet("pending_generic.failed_community_ids", mutableSetOf("a", "b"))
            .apply()
        val legacy = PendingGeneric(123, setOf("a", "b"))
        assertEquals(legacy, savedRecord())
        for (generation in listOf(0L, 1L, -1L)) {
            assertEquals(false, store.recordDismissal(generation))
            assertEquals(legacy, savedRecord())
        }
        // Updating an older card assigns a delete identity without resetting
        // its original time or the communities it waits on.
        val updated = legacy.copy(generation = 1)
        assertEquals(updated, store.recordFailure(null))
        assertEquals(updated, savedRecord())
        val remaining = updated.copy(failedCommunityIds = setOf("b"))
        assertEquals(remaining, store.recordSeenInForeground("a"))
        assertEquals(remaining, savedRecord())
        assertEquals(false, store.recordDismissal(0))
        assertEquals(remaining, savedRecord())
        assertNull(store.recordWake(emptySet()))
        assertNull(savedRecord())
        assertEquals(setOf(counterKey), savedKeys())
        assertEquals(1L, saved.getLong(counterKey, -1))

        val generated = PendingGeneric(clock, setOf("c"), generation = 2)
        assertEquals(generated, store.recordFailure(setOf("c")))
        assertEquals(generated, savedRecord())
        assertEquals(false, store.recordDismissal(0))
        assertEquals(generated, savedRecord())
        assertEquals(true, store.recordDismissal(2))
        assertNull(savedRecord())
        assertEquals(setOf(counterKey), savedKeys())
        assertEquals(0, saved.writesWaitedFor)
    }

    private val counterKey = "pending_generic.generation_counter"
    private val recordKeys = setOf(
        "pending_generic.first_posted_at",
        "pending_generic.failed_community_ids",
        "pending_generic.generation",
        counterKey,
    )

    /** Only the counter remains once the notification's record has gone. */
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
