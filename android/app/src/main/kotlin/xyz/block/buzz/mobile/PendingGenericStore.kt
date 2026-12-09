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
    /**
     * The first post time of the newest generic notification the user
     * dismissed, or null when they dismissed none. The messages it stood for
     * were created by then, and a wake that reads them must not notify for
     * them (see [wakeArguments]). It outlives the notification: one posted
     * later, for a later failure, keeps it.
     */
    val dismissedThroughMillis: Long? = null,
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

    /**
     * The record once the user has dismissed the generic notification first
     * posted at [postedAtMillis], which stood for every message created by
     * then. That is this record's notification, or an earlier one whose
     * dismissal arrives after this one was posted. A later dismissal is
     * never moved back.
     */
    fun afterDismissal(postedAtMillis: Long): PendingGeneric =
        copy(dismissedThroughMillis = maxOf(dismissedThroughMillis ?: postedAtMillis, postedAtMillis))

    /**
     * What a wake tells Dart about a dismissal, which then records the
     * messages it covers as shown and returns none of them: those created by
     * `dismissedThroughMillis` in `dismissedCommunityIds`, the communities
     * the record waits on, or in every community when it names none. Empty
     * when the user dismissed nothing.
     *
     * The time is this phone's and the messages' times are their senders'.
     */
    fun wakeArguments(): Map<String, Any> =
        dismissedThroughMillis?.let {
            mapOf(DISMISSED_THROUGH_ARGUMENT to it, DISMISSED_COMMUNITIES_ARGUMENT to failedCommunityIds.sorted())
        }.orEmpty()

    companion object {
        const val DISMISSED_THROUGH_ARGUMENT = "dismissedThroughMillis"
        const val DISMISSED_COMMUNITIES_ARGUMENT = "dismissedCommunityIds"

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

        /**
         * The record of a notification posted at [nowMillis] while none was
         * showing, by a wake that failed to read [failed], or null when it
         * can't say which communities it missed.
         *
         * What the user dismissed is kept from [previous], so the new
         * notification does not bring those messages back, unless the wake
         * read every community and so has read them too. A wake that can't
         * say what it missed also keeps the communities a dismissed record
         * waited on, since they are still unread. Anything else [previous]
         * waited on went with its notification, when the user opened the
         * app from it.
         */
        fun afterNewPost(previous: PendingGeneric?, failed: Set<String>?, nowMillis: Long): PendingGeneric {
            val dismissed = previous?.takeIf { it.dismissedThroughMillis != null && failed?.isEmpty() != true }
            return PendingGeneric(
                firstPostedAtMillis = nowMillis,
                failedCommunityIds = failed ?: dismissed?.failedCommunityIds.orEmpty(),
                dismissedThroughMillis = dismissed?.dismissedThroughMillis,
            )
        }
    }
}

/**
 * The record of the generic notification: when it was first posted, which
 * communities it waits on and what the user dismissed.
 *
 * The record is saved, since it has to outlive both the notification and the
 * process that posted it. A dismissed notification leaves its record behind
 * until a wake reads the communities it waited on, or the app has been open
 * and connected to them. It is not backed up: it describes a notification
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

    /**
     * The record, or null when no generic notification is pending and none
     * the user dismissed is still waiting to be read.
     */
    fun read(): PendingGeneric? = synchronized(lock) {
        if (!preferences.contains(FIRST_POSTED_AT_KEY)) {
            null
        } else {
            PendingGeneric(
                firstPostedAtMillis = preferences.getLong(FIRST_POSTED_AT_KEY, 0),
                // A copy: the set the preferences return must not be modified.
                failedCommunityIds = preferences.getStringSet(FAILED_KEY, null).orEmpty().toSet(),
                dismissedThroughMillis = if (preferences.contains(DISMISSED_THROUGH_KEY)) {
                    preferences.getLong(DISMISSED_THROUGH_KEY, 0)
                } else {
                    null
                },
            )
        }
    }

    /**
     * Records a wake that left the generic notification standing, having
     * failed to read [failedCommunityIds], or null when it can't say which
     * communities it missed (see [PendingGeneric.afterFailure]). The first
     * call after [clear] starts a record at the current time.
     *
     * [newNotification] is a post made while no generic notification was
     * showing. It starts a record at the current time too, which keeps only
     * what the user dismissed (see [PendingGeneric.afterNewPost]).
     */
    fun recordFailure(failedCommunityIds: Set<String>?, newNotification: Boolean = false): PendingGeneric =
        synchronized(lock) {
            val current = read()
            val next = if (newNotification) {
                PendingGeneric.afterNewPost(current, failedCommunityIds, now())
            } else {
                PendingGeneric.afterFailure(current, failedCommunityIds, now())
            }
            if (next != current) write(next)
            next
        }

    /** Forgets the record: the notification has nothing left to wait for, or is gone. */
    fun clear() {
        synchronized(lock) {
            if (!preferences.contains(FIRST_POSTED_AT_KEY)) return
            save(preferences.edit().remove(FIRST_POSTED_AT_KEY).remove(FAILED_KEY).remove(DISMISSED_THROUGH_KEY))
        }
    }

    /**
     * The user dismissed the generic notification first posted at
     * [postedAtMillis] (see [PendingGeneric.afterDismissal]). Does nothing
     * when there is no record: every community it waited on has been read
     * since.
     */
    fun markDismissed(postedAtMillis: Long) {
        synchronized(lock) {
            val current = read() ?: return
            val next = current.afterDismissal(postedAtMillis)
            if (next != current) write(next)
        }
    }

    private fun write(record: PendingGeneric) {
        val editor = preferences.edit()
            .putLong(FIRST_POSTED_AT_KEY, record.firstPostedAtMillis)
            .putStringSet(FAILED_KEY, record.failedCommunityIds)
        val dismissedThrough = record.dismissedThroughMillis
        if (dismissedThrough == null) {
            editor.remove(DISMISSED_THROUGH_KEY)
        } else {
            editor.putLong(DISMISSED_THROUGH_KEY, dismissedThrough)
        }
        save(editor)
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
        private const val DISMISSED_THROUGH_KEY = "pending_generic.dismissed_through"

        // One lock for every instance, since they share the file.
        private val lock = Any()
    }
}
