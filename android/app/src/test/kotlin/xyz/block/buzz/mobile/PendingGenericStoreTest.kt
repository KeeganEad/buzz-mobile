package xyz.block.buzz.mobile

import android.content.SharedPreferences
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * The saved record of the generic notification, through the store: every
 * field is read back by a second store, as a new process has, a dismissal
 * is the same however much later it is read and covers only the
 * communities its notification waited on, a notification the user did not
 * dismiss leaves no dismissal saved, a record saved before the covered
 * communities were is read as covering what it waits on, the open app is
 * told what it has to take over, and no change waits for the file to be
 * written.
 */
class PendingGenericStoreTest {
    private val saved = InMemoryPreferences()
    private var clock = 1_000L
    private val store = PendingGenericStore(saved) { clock }

    /** What a store in a new process reads, on a clock of its own. */
    private fun savedRecord(): PendingGeneric? = PendingGenericStore(saved) { -1 }.read()

    @Test
    fun theSavedRecordIsReadBackByALaterStoreAndADismissalIsKeptAtAnyAge() {
        // Nothing is saved: only a notification kept for a lost message,
        // which has no record, is there to take over.
        assertNull(store.read())
        assertFalse(store.handsOverIn("a", showing = false))
        assertTrue(store.handsOverIn("a", showing = true))

        // A notification that waits on two communities, which the user
        // dismisses. A second store reads all four fields.
        val waiting = PendingGeneric(1_000, setOf("a", "b"))
        assertEquals(waiting, store.recordFailure(setOf("a", "b"), newNotification = true))
        assertEquals(waiting, savedRecord())
        store.markDismissed(1_000)
        assertEquals(PendingGeneric(1_000, setOf("a", "b"), 1_000, setOf("a", "b")), savedRecord())
        assertTrue(store.handsOverIn("a", showing = false))
        assertFalse(store.handsOverIn("c", showing = true))

        // A wake reads one of them, and the app is then open in the other:
        // nothing is left saved.
        assertEquals(setOf("b"), store.recordWake(setOf("b"))?.failedCommunityIds)
        assertNull(store.recordSeenInForeground("b"))
        assertNull(savedRecord())
        assertEquals(emptyMap(), saved.all)

        // The user dismisses a notification that waits on one community.
        // The next wake can't read that one or another, and posts a
        // notification that waits on both. A second store reads that the
        // dismissal covers the first alone, and so a wake is told.
        store.recordFailure(setOf("a"), newNotification = true)
        store.markDismissed(1_000)
        assertEquals(PendingGeneric(1_000, setOf("a"), 1_000, setOf("a")), savedRecord())
        clock = 1_500
        val both = PendingGeneric(1_500, setOf("a", "b"), 1_000, setOf("a"))
        assertEquals(both, store.recordFailure(setOf("a", "b"), newNotification = true))
        assertEquals(both, savedRecord())
        assertEquals(
            mapOf("dismissedThroughMillis" to 1_000L, "dismissedCommunityIds" to listOf("a")),
            savedRecord()?.wakeArguments(),
        )

        // A wake reads the first and still can't read the second, which
        // was read when the user dismissed: no dismissal is left, saved or
        // told to a wake.
        val second = PendingGeneric(1_500, setOf("b"))
        assertEquals(second, store.recordWake(setOf("b")))
        assertEquals(second, savedRecord())
        assertEquals(setOf(FIRST_POSTED_AT_KEY, FAILED_KEY), saved.all.keys)
        assertEquals(emptyMap(), savedRecord()?.wakeArguments())
        store.clear()
        clock = 1_000

        // A record saved before the communities a dismissal covers were
        // saved is read as covering the ones it waits on.
        val earlier = InMemoryPreferences()
        earlier.edit()
            .putLong(FIRST_POSTED_AT_KEY, 1_500)
            .putStringSet(FAILED_KEY, mutableSetOf("a", "b"))
            .putLong("pending_generic.dismissed_through", 1_000)
            .commit()
        assertEquals(
            PendingGeneric(1_500, setOf("a", "b"), 1_000, setOf("a", "b")),
            PendingGenericStore(earlier).read(),
        )

        // A dismissed notification, and then one posted by a wake that read
        // every community, so what was dismissed too: the dismissal does
        // not stay saved under the new record.
        store.recordFailure(setOf("a"), newNotification = true)
        store.markDismissed(1_000)
        clock = 2_000
        store.recordFailure(emptySet(), newNotification = true)
        assertEquals(PendingGeneric(2_000, emptySet()), savedRecord())
        assertEquals(setOf(FIRST_POSTED_AT_KEY, FAILED_KEY), saved.all.keys)
        assertTrue(store.handsOverIn("a", showing = false))

        // The user dismisses that one, which could not say what it waited
        // on. The app has nothing to take over for it, whatever is showing.
        store.markDismissed(2_000)
        val dismissed = PendingGeneric(2_000, emptySet(), dismissedThroughMillis = 2_000)
        assertEquals(dismissed, savedRecord())
        assertFalse(store.handsOverIn("a", showing = false))
        assertFalse(store.handsOverIn("a", showing = true))

        // Years later the saved record is the same, to this store and to a
        // new one, and a wake is still told of the dismissal.
        clock = 2_000 + 3 * 365 * 24 * 60 * 60 * 1000L
        assertEquals(dismissed, store.read())
        assertEquals(dismissed, PendingGenericStore(saved) { clock }.read())
        assertEquals(
            mapOf("dismissedThroughMillis" to 2_000L, "dismissedCommunityIds" to emptyList<String>()),
            store.read()?.wakeArguments(),
        )
        assertFalse(store.handsOverIn("a", showing = false))

        // A wake that can't say what it missed posts a notification, and
        // the user opens the app by tapping it, so none is showing when the
        // app asks. The app takes over from it once, and the dismissal
        // stays.
        val postedSince = dismissed.copy(firstPostedAtMillis = clock)
        assertEquals(postedSince, store.recordFailure(null, newNotification = true))
        assertEquals(postedSince, savedRecord())
        assertTrue(store.handsOverIn("a", showing = false))
        assertEquals(dismissed, store.recordSeenInForeground("a"))
        assertEquals(dismissed, savedRecord())
        assertFalse(store.handsOverIn("a", showing = false))

        // A wake that reads every community ends the dismissal, and one
        // heard of after that changes nothing.
        assertNull(store.recordWake(emptySet()))
        store.markDismissed(2_000)
        assertNull(savedRecord())
        assertEquals(emptyMap(), saved.all)

        // Every change above was read back as soon as it was made, and none
        // of them held its caller until the file was written. The caller is
        // the main thread for the app's report, a wake's callbacks and a
        // dismissal.
        assertEquals(0, saved.writesWaitedFor)
    }

    private companion object {
        // The keys a record with no dismissal is saved under.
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
