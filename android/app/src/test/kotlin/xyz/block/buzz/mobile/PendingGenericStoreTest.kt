package xyz.block.buzz.mobile

import android.content.SharedPreferences
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * The saved record of the generic notification, through the store: every
 * field is read back by a second store, as a new process has, the time it
 * first alerted is saved only for a post that alerted, a record saved with
 * no such time is read as never having alerted, and no change waits for the
 * file to be written.
 */
class PendingGenericStoreTest {
    private val saved = InMemoryPreferences()
    private var clock = 1_000L
    private val store = PendingGenericStore(saved) { clock }

    /** What a store in a new process reads, on a clock of its own. */
    private fun savedRecord(): PendingGeneric? = PendingGenericStore(saved) { -1 }.read()

    @Test
    fun theSavedRecordIsReadBackByALaterStore() {
        // Nothing is saved.
        assertNull(store.read())

        // A notification that waits on two communities. A second store
        // reads it.
        val waiting = PendingGeneric(1_000, setOf("a", "b"))
        assertEquals(waiting, store.recordFailure(setOf("a", "b"), newNotification = true))
        assertEquals(waiting, savedRecord())

        // A wake reads one of them, and a later one reads the other:
        // no record is left saved.
        assertEquals(setOf("b"), store.recordWake(setOf("b"))?.failedCommunityIds)
        assertNull(store.recordWake(emptySet()))
        assertNull(savedRecord())
        assertEquals(emptySet(), savedKeys())

        // A record saved with no time it alerted, as a build that kept no
        // such time saves it, is read as never having alerted: that build
        // could post the notification silently. A message from before its
        // first post then alerts. A later wake posts it again with an
        // alert, which is when it first alerted.
        val earlier = InMemoryPreferences()
        earlier.edit()
            .putLong(FIRST_POSTED_AT_KEY, 1_500)
            .putStringSet(FAILED_KEY, mutableSetOf("a", "b"))
            .commit()
        val upgraded = PendingGenericStore(earlier) { 1_700 }
        assertEquals(PendingGeneric(1_500, setOf("a", "b")), upgraded.read())
        assertFalse(upgraded.read()!!.alertedFor(listOf(1_400)))
        assertEquals(
            PendingGeneric(1_500, setOf("a"), alertedAtMillis = 1_700),
            upgraded.recordFailure(setOf("a"), alerts = true),
        )
        assertEquals(
            PendingGeneric(1_500, setOf("a"), alertedAtMillis = 1_700),
            PendingGenericStore(earlier).read(),
        )

        // None of the notifications above was posted with an alert, and a
        // second store read each as having alerted for nothing. Nor is
        // this one, posted silently. A later wake posts it again with an
        // alert, which is when it first alerted, as a second store reads.
        // Neither a later alert nor a wake that only names what it waits
        // on moves that time.
        val silent = PendingGeneric(1_000, setOf("a"))
        assertEquals(silent, store.recordFailure(setOf("a"), newNotification = true))
        assertEquals(silent, savedRecord())
        assertFalse(savedRecord()!!.alertedFor(listOf(900)))
        assertEquals(setOf(FIRST_POSTED_AT_KEY, FAILED_KEY), savedKeys())
        clock = 1_200
        val alerted = silent.copy(alertedAtMillis = 1_200)
        assertEquals(alerted, store.recordFailure(setOf("a"), alerts = true))
        assertEquals(alerted, savedRecord())
        assertTrue(savedRecord()!!.alertedFor(listOf(900, 1_200)))
        clock = 1_400
        assertEquals(alerted, store.recordFailure(setOf("a"), alerts = true))
        val named = alerted.copy(failedCommunityIds = setOf("a", "b"))
        assertEquals(named, store.recordFailure(setOf("a", "b")))
        assertEquals(named, savedRecord())

        // The user opens the app from it, and the next one is new. It
        // alerts when it is posted, so it alerted at its first post time.
        clock = 1_600
        val next = PendingGeneric(1_600, setOf("b"), alertedAtMillis = 1_600)
        assertEquals(next, store.recordFailure(setOf("b"), newNotification = true, alerts = true))
        assertEquals(next, savedRecord())

        // The user clears that one, which leaves its record saved. The
        // next is posted silently, and does not keep the time the cleared
        // one alerted: a second store reads it as never having alerted.
        clock = 1_800
        val quiet = PendingGeneric(1_800, setOf("b"))
        assertEquals(quiet, store.recordFailure(setOf("b"), newNotification = true))
        assertEquals(quiet, savedRecord())
        assertFalse(savedRecord()!!.alertedFor(listOf(1_600)))

        // No time is left saved once a record that alerted is forgotten.
        clock = 2_000
        assertEquals(
            quiet.copy(alertedAtMillis = 2_000),
            store.recordFailure(setOf("b"), alerts = true),
        )
        assertEquals(quiet.copy(alertedAtMillis = 2_000), savedRecord())
        store.clear()
        assertEquals(emptySet(), savedKeys())

        // Every change above was read back as soon as it was made, and none
        // of them held its caller until the file was written. The caller is
        // the main thread for a wake's callbacks.
        assertEquals(0, saved.writesWaitedFor)
    }

    /** Every key the store has saved: the record's, since it saves nothing else. */
    private fun savedKeys(): Set<String> = saved.all.keys.toSet()

    private companion object {
        // The keys a record is saved under.
        const val FIRST_POSTED_AT_KEY = "pending_generic.first_posted_at"
        const val FAILED_KEY = "pending_generic.failed_community_ids"
    }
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
