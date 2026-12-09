package xyz.block.buzz.mobile

import android.content.Context
import android.content.SharedPreferences
import android.util.Log

/**
 * What the generic notification is waiting for.
 *
 * [failedCommunityIds] are the communities no wake has read since it was
 * posted. It is empty when the wake that posted it could not say which it
 * missed, and the notification then waits on nothing.
 */
internal data class PendingGeneric(
    /** Wall-clock time of the first post. A re-post of one still showing keeps it. */
    val firstPostedAtMillis: Long,
    val failedCommunityIds: Set<String>,
    /** Whether the user dismissed the notification. */
    val dismissed: Boolean = false,
) {
    /**
     * The communities it still waits on after a wake that could not read
     * [failed]. A null [failed] is a wake that can't say which communities it
     * missed, so every one may still be failing.
     */
    fun stillFailing(failed: Set<String>?): Set<String> =
        if (failed == null) failedCommunityIds else failedCommunityIds intersect failed

    /**
     * The communities it still waits on once the app has been on screen and
     * connected to [communityId]. The app shows what is unread there and has
     * recorded it as shown, so no wake has anything left to read for it.
     */
    fun afterSeenInForeground(communityId: String): Set<String> = failedCommunityIds - communityId

    /**
     * Whether the notification already alerted for the messages a post adds
     * to a conversation, created at [createdAtMillis]: every one was created
     * at or before its first post, so the wake that posted it, or an earlier
     * one, is what failed to read them. False when the post adds none.
     *
     * The times are the senders', compared with this phone's clock.
     */
    fun alertedFor(createdAtMillis: List<Long>): Boolean =
        createdAtMillis.isNotEmpty() && createdAtMillis.all { it <= firstPostedAtMillis }

    companion object {
        /**
         * The record after a wake that left the notification standing, having
         * failed to read [failed]: those are what it waits on from now, in
         * place of any it waited on before, since the rest answered. A null
         * [failed] leaves them as they were. With no [current] record the
         * notification is new, posted at [nowMillis].
         */
        fun afterFailure(current: PendingGeneric?, failed: Set<String>?, nowMillis: Long): PendingGeneric =
            current?.copy(failedCommunityIds = failed ?: current.failedCommunityIds)
                ?: PendingGeneric(nowMillis, failed.orEmpty())
    }
}

/**
 * The record of the generic notification: when it was first posted, which
 * communities it waits on and whether the user dismissed it.
 *
 * The record is saved, since it has to outlive both the notification and the
 * process that posted it. It is not backed up: it describes a notification
 * on this phone.
 *
 * Every change goes through [recordFailure], [clear] or [markDismissed].
 */
internal class PendingGenericStore(
    context: Context,
    private val now: () -> Long = System::currentTimeMillis,
) {
    private val preferences =
        context.applicationContext.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)

    /** The record, or null when no generic notification is pending. */
    fun read(): PendingGeneric? = synchronized(lock) {
        if (!preferences.contains(FIRST_POSTED_AT_KEY)) {
            null
        } else {
            PendingGeneric(
                firstPostedAtMillis = preferences.getLong(FIRST_POSTED_AT_KEY, 0),
                // A copy: the set the preferences return must not be modified.
                failedCommunityIds = preferences.getStringSet(FAILED_KEY, null).orEmpty().toSet(),
                dismissed = preferences.getBoolean(DISMISSED_KEY, false),
            )
        }
    }

    /**
     * Records a wake that left the generic notification standing, having
     * failed to read [failedCommunityIds], or null when it can't say which
     * communities it missed (see [PendingGeneric.afterFailure]). The first
     * call after [clear] starts a record at the current time.
     */
    fun recordFailure(failedCommunityIds: Set<String>?): PendingGeneric = synchronized(lock) {
        val current = read()
        val next = PendingGeneric.afterFailure(current, failedCommunityIds, now())
        if (next != current) {
            save(
                preferences.edit()
                    .putLong(FIRST_POSTED_AT_KEY, next.firstPostedAtMillis)
                    .putStringSet(FAILED_KEY, next.failedCommunityIds)
                    .putBoolean(DISMISSED_KEY, next.dismissed),
            )
        }
        next
    }

    /** Forgets the record: the notification has nothing left to wait for, or is gone. */
    fun clear() {
        synchronized(lock) {
            if (!preferences.contains(FIRST_POSTED_AT_KEY)) return
            save(preferences.edit().remove(FIRST_POSTED_AT_KEY).remove(FAILED_KEY).remove(DISMISSED_KEY))
        }
    }

    /** Marks the record as dismissed by the user. Does nothing when there is none. */
    fun markDismissed() {
        synchronized(lock) {
            val current = read() ?: return
            if (current.dismissed) return
            save(preferences.edit().putBoolean(DISMISSED_KEY, true))
        }
    }

    // Written before returning, so the record is on disk when the wake that
    // made it ends and the process may be stopped.
    private fun save(editor: SharedPreferences.Editor) {
        if (!editor.commit()) Log.w(TAG, "pending generic record not saved")
    }

    companion object {
        private const val TAG = "BuzzPushWake"

        // The file the notification permission prompt uses, which the backup
        // rules already leave out.
        private const val PREFERENCES = "buzz_push"
        private const val FIRST_POSTED_AT_KEY = "pending_generic.first_posted_at"
        private const val FAILED_KEY = "pending_generic.failed_community_ids"
        private const val DISMISSED_KEY = "pending_generic.dismissed"

        // One lock for every instance, since they share the file.
        private val lock = Any()
    }
}
