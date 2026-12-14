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
 * communities its notification waited on, it stays saved when the app is
 * open in one of them and goes when a wake reads it, a notification the
 * user did not
 * dismiss leaves no dismissal saved, a record saved before the covered
 * communities were is read as covering what it waits on, the time it
 * first alerted is saved only for a post that alerted, and one saved before
 * that time was is read as having alerted at its first post, a record
 * that stands for communities it can't name is read as one until a wake
 * names them or the app takes that part over, and its dismissal covers
 * every community, the app's report saves nothing beside the record, and
 * no change waits for the file to be written.
 */
class PendingGenericStoreTest {
    private val saved = InMemoryPreferences()
    private var clock = 1_000L
    private val store = PendingGenericStore(saved) { clock }

    /** What a store in a new process reads, on a clock of its own. */
    private fun savedRecord(): PendingGeneric? = PendingGenericStore(saved) { -1 }.read()

    @Test
    fun theSavedRecordIsReadBackByALaterStoreAndADismissalIsKeptAtAnyAge() {
        // Nothing is on record, and the app's report that it is open in a
        // community saves nothing.
        assertNull(store.read())
        assertNull(store.recordSeenInForeground("a"))
        assertEquals(emptySet(), savedKeys())

        // A notification that waits on two communities, which the user
        // dismisses. A second store reads all four fields.
        val waiting = PendingGeneric(1_000, setOf("a", "b"))
        assertEquals(waiting, store.recordFailure(setOf("a", "b"), newNotification = true))
        assertEquals(waiting, savedRecord())
        store.markDismissed(1_000)
        assertEquals(PendingGeneric(1_000, setOf("a", "b"), 1_000, setOf("a", "b")), savedRecord())

        // A wake reads one of them, and the app is then open in the other.
        // The report does not end the dismissal: it stays saved, a wake is
        // still told of it, and nothing is saved beside the record. A
        // second report changes nothing either.
        val inSecond = PendingGeneric(1_000, setOf("b"), 1_000, setOf("b"))
        assertEquals(inSecond, store.recordWake(setOf("b")))
        assertEquals(inSecond, store.recordSeenInForeground("b"))
        assertEquals(inSecond, savedRecord())
        assertEquals(
            setOf(FIRST_POSTED_AT_KEY, FAILED_KEY, ALERTED_AT_KEY, DISMISSED_THROUGH_KEY, DISMISSED_COMMUNITIES_KEY),
            savedKeys(),
        )
        assertEquals(
            mapOf("dismissedThroughMillis" to 1_000L, "dismissedCommunityIds" to listOf("b")),
            savedRecord()?.wakeArguments(),
        )
        assertEquals(inSecond, store.recordSeenInForeground("b"))
        assertEquals(inSecond, store.recordSeenInForeground("a"))
        assertEquals(inSecond, savedRecord())

        // A wake that still can't read it leaves the dismissal, and one
        // that reads it ends it: no record is left saved.
        assertEquals(inSecond, store.recordWake(setOf("b")))
        assertNull(store.recordWake(emptySet()))
        assertNull(savedRecord())
        assertEquals(emptySet(), savedKeys())

        // A notification the user did not dismiss goes with the app's
        // report, as before, and nothing of the report is kept for a
        // later wake.
        store.recordFailure(setOf("b"), newNotification = true)
        assertNull(store.recordSeenInForeground("b"))
        assertNull(savedRecord())
        assertEquals(emptySet(), savedKeys())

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
        assertEquals(setOf(FIRST_POSTED_AT_KEY, FAILED_KEY, ALERTED_AT_KEY), savedKeys())
        assertEquals(emptyMap(), savedRecord()?.wakeArguments())
        store.clear()
        clock = 1_000

        // A record saved before the communities a dismissal covers were
        // saved is read as covering the ones it waits on. It was saved
        // before the time it alerted was, too, and is read as having
        // alerted at its first post.
        val earlier = InMemoryPreferences()
        earlier.edit()
            .putLong(FIRST_POSTED_AT_KEY, 1_500)
            .putStringSet(FAILED_KEY, mutableSetOf("a", "b"))
            .putLong("pending_generic.dismissed_through", 1_000)
            .commit()
        assertEquals(
            PendingGeneric(1_500, setOf("a", "b"), 1_000, setOf("a", "b"), alertedAtMillis = 1_500),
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
        // No time is left saved once the record is forgotten.
        clock = 1_600
        val next = PendingGeneric(1_600, setOf("b"), alertedAtMillis = 1_600)
        assertEquals(next, store.recordFailure(setOf("b"), newNotification = true, alerts = true))
        assertEquals(next, savedRecord())
        store.clear()
        assertEquals(emptySet(), savedKeys())
        clock = 1_000

        // A notification waits on one community. A later wake can't say
        // which communities it missed and leaves it standing, so it also
        // stands for some it can't name, as a second store reads.
        val one = PendingGeneric(1_000, setOf("a"))
        assertEquals(one, store.recordFailure(setOf("a"), newNotification = true))
        val more = one.copy(unnamed = true)
        assertEquals(more, store.recordFailure(null))
        assertEquals(more, savedRecord())
        assertEquals(setOf(FIRST_POSTED_AT_KEY, FAILED_KEY, ALERTED_AT_KEY, UNNAMED_KEY), savedKeys())

        // The app is open in a community the record does not name. That
        // takes over what it could not name. The record goes on waiting on
        // the one it names, with nothing saved beside it, and a second
        // report there changes nothing.
        clock = 1_300
        assertEquals(one, store.recordSeenInForeground("c"))
        assertEquals(one, savedRecord())
        assertEquals(setOf(FIRST_POSTED_AT_KEY, FAILED_KEY, ALERTED_AT_KEY), savedKeys())
        clock = 1_400
        assertEquals(one, store.recordSeenInForeground("c"))
        assertEquals(one, savedRecord())

        // A wake that names what it could not read ends it too.
        assertEquals(more, store.recordFailure(null))
        assertEquals(one, store.recordWake(setOf("a", "b")))
        assertEquals(one, savedRecord())
        assertEquals(setOf(FIRST_POSTED_AT_KEY, FAILED_KEY, ALERTED_AT_KEY), savedKeys())

        // The user dismisses it while it stands for communities it can't
        // name. The dismissal covers every community, as a second store
        // reads and a wake is told, and lasts until a wake has read them
        // all. Nothing of it stays saved after that.
        assertEquals(more, store.recordFailure(null))
        store.markDismissed(1_000)
        val everywhere = PendingGeneric(1_000, emptySet(), dismissedThroughMillis = 1_000)
        assertEquals(everywhere, savedRecord())
        assertFalse(UNNAMED_KEY in savedKeys())
        assertEquals(
            mapOf("dismissedThroughMillis" to 1_000L, "dismissedCommunityIds" to emptyList<String>()),
            savedRecord()?.wakeArguments(),
        )
        assertEquals(everywhere, store.recordSeenInForeground("a"))
        assertNull(store.recordWake(emptySet()))
        assertEquals(emptySet(), savedKeys())

        // The flag goes with a record that is forgotten. One saved for a
        // record that names no community, which the store does not write,
        // is not read.
        store.recordFailure(setOf("a"), newNotification = true)
        assertEquals(more.copy(firstPostedAtMillis = 1_400), store.recordFailure(null))
        store.clear()
        assertEquals(emptySet(), savedKeys())
        val unwritten = InMemoryPreferences()
        unwritten.edit()
            .putLong(FIRST_POSTED_AT_KEY, 1_000)
            .putStringSet(FAILED_KEY, mutableSetOf())
            .putLong(ALERTED_AT_KEY, Long.MIN_VALUE)
            .putBoolean(UNNAMED_KEY, true)
            .commit()
        assertEquals(PendingGeneric(1_000, emptySet()), PendingGenericStore(unwritten).read())
        clock = 1_000

        // A dismissed notification, and then one posted by a wake that read
        // every community, so what was dismissed too: the dismissal does
        // not stay saved under the new record.
        store.recordFailure(setOf("a"), newNotification = true)
        store.markDismissed(1_000)
        clock = 2_000
        store.recordFailure(emptySet(), newNotification = true)
        assertEquals(PendingGeneric(2_000, emptySet()), savedRecord())
        assertEquals(setOf(FIRST_POSTED_AT_KEY, FAILED_KEY, ALERTED_AT_KEY), savedKeys())

        // The user dismisses that one, which could not say what it waited
        // on. The app's report in a community leaves the dismissal as it is.
        store.markDismissed(2_000)
        val dismissed = PendingGeneric(2_000, emptySet(), dismissedThroughMillis = 2_000)
        assertEquals(dismissed, savedRecord())
        assertEquals(dismissed, store.recordSeenInForeground("a"))
        assertEquals(dismissed, savedRecord())

        // Years later the saved record is the same, to this store and to a
        // new one, and a wake is still told of the dismissal.
        clock = 2_000 + 3 * 365 * 24 * 60 * 60 * 1000L
        assertEquals(dismissed, store.read())
        assertEquals(dismissed, PendingGenericStore(saved) { clock }.read())
        assertEquals(
            mapOf("dismissedThroughMillis" to 2_000L, "dismissedCommunityIds" to emptyList<String>()),
            store.read()?.wakeArguments(),
        )

        // A wake that can't say what it missed posts a notification, and
        // the user opens the app by tapping it, so none is showing when the
        // app reports. The report takes the record back to the dismissed
        // notification's, and the dismissal stays.
        val postedSince = dismissed.copy(firstPostedAtMillis = clock)
        assertEquals(postedSince, store.recordFailure(null, newNotification = true))
        assertEquals(postedSince, savedRecord())
        assertEquals(dismissed, store.recordSeenInForeground("a"))
        assertEquals(dismissed, savedRecord())

        // A wake that reads every community ends the dismissal, and one
        // heard of after that changes nothing.
        assertNull(store.recordWake(emptySet()))
        store.markDismissed(2_000)
        assertNull(savedRecord())
        assertEquals(emptySet(), savedKeys())

        // Every change above was read back as soon as it was made, and none
        // of them held its caller until the file was written. The caller is
        // the main thread for the app's report, a wake's callbacks and a
        // dismissal.
        assertEquals(0, saved.writesWaitedFor)
    }

    /** Every key the store has saved: the record's, since it saves nothing else. */
    private fun savedKeys(): Set<String> = saved.all.keys.toSet()

    private companion object {
        // The keys a record with no dismissal is saved under.
        const val FIRST_POSTED_AT_KEY = "pending_generic.first_posted_at"
        const val FAILED_KEY = "pending_generic.failed_community_ids"
        const val ALERTED_AT_KEY = "pending_generic.alerted_at"

        // The keys saved beside them while a dismissal is on record.
        const val DISMISSED_THROUGH_KEY = "pending_generic.dismissed_through"
        const val DISMISSED_COMMUNITIES_KEY = "pending_generic.dismissed_community_ids"

        // The key saved beside them while the record stands for
        // communities it can't name.
        const val UNNAMED_KEY = "pending_generic.unnamed"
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
