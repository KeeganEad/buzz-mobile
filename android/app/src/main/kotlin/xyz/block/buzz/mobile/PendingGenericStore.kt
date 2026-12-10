package xyz.block.buzz.mobile

import android.content.Context
import android.content.SharedPreferences
import android.util.Log

/**
 * What the generic notification is waiting for.
 *
 * [failedCommunityIds] are the communities no wake has read since it was
 * posted. It is empty when the wake that posted it could not say which it
 * missed. The notification then waits on nothing, so the first wake that
 * reads any community removes it. Once the user has dismissed it, though,
 * it stood for messages in every community, and the record stays until a
 * wake has read them all (see [dismissedEverywhere]).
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
     * Whether the user dismissed a notification that could not say which
     * communities it waited on. The dismissal covers every community, as
     * [wakeArguments] tells each wake, so it is not forgotten until a wake
     * has read every one, however long that takes: a wake that reads the
     * messages it covers after the record was forgotten would post them.
     * Age limits only how long the app goes on catching up for it (see
     * [handsOverIn]).
     *
     * A notification kept for a lost message by a wake that read every
     * community names none either, and its dismissal reads the same way.
     * Nothing it covers is unread, so it withholds nothing.
     */
    val dismissedEverywhere: Boolean
        get() = dismissedThroughMillis != null && failedCommunityIds.isEmpty()

    /**
     * The record after a wake that could not read [failed], or null once it
     * has nothing left to wait for. A null [failed] is a wake that can't say
     * which communities it missed, so every one may still be failing.
     *
     * It goes on waiting on the communities it names that are among
     * [failed]. A dismissal that covers every community waits on all of
     * [failed] from now, since the rest answered.
     */
    fun afterWake(failed: Set<String>?): PendingGeneric? {
        val waiting = when {
            failed == null -> return takeIf { failedCommunityIds.isNotEmpty() || dismissedEverywhere }
            dismissedEverywhere -> failed
            else -> failedCommunityIds intersect failed
        }
        return if (waiting.isEmpty()) null else copy(failedCommunityIds = waiting)
    }

    /**
     * The record once the app has been on screen and connected to
     * [communityId], or null once it has nothing left to wait for. The app
     * shows what is unread there and has recorded it as shown, so no wake
     * has anything left to read for it.
     *
     * A dismissal that covers every community is kept as it is: the app has
     * caught up with this community alone, and the record can't name the
     * others.
     */
    fun afterSeenInForeground(communityId: String): PendingGeneric? {
        if (dismissedEverywhere) return this
        val waiting = failedCommunityIds - communityId
        return if (waiting.isEmpty()) null else copy(failedCommunityIds = waiting)
    }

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
         * How long the app goes on catching up for a dismissal that covers
         * every community once no generic notification is showing, from the
         * first post of the notification the user dismissed (see
         * [handsOverIn]): 75 minutes.
         *
         * It limits the app's reads and nothing else. The dismissal is
         * kept, and every wake is told of it, until a wake has read every
         * community.
         *
         * The 75 minutes are the hour the relay keeps a wake deliverable
         * plus the 15 minutes a message's time may be off
         * (`pushWakeDeliveryWindow` and `shownMessageReorderWindow` in the
         * Dart resolver), and change with them. Both are counted from when
         * a message was created, and the messages the dismissal covers were
         * created by that first post. So the limit runs from the first
         * post, whenever the user dismissed the notification: after it no
         * wake is caused by a message the dismissal covers.
         */
        const val DISMISSAL_CATCH_UP_MILLIS = 75 * 60 * 1000L

        /**
         * Whether the app, on screen and connected to [communityId], has
         * anything to take over at [nowMillis], which is what it asks
         * before it reads the relay. [showing] is whether a generic
         * notification is showing.
         *
         * - A [record] that names communities: when [communityId] is one of
         *   them. One read of each ends it.
         * - One that names none and was not dismissed: always. The first
         *   community the app is open in takes it over, which ends it.
         * - A dismissal that covers every community: while a notification
         *   is showing, which the app's report removes, and otherwise until
         *   the dismissed notification was first posted more than
         *   [DISMISSAL_CATCH_UP_MILLIS] ago. The report leaves that record
         *   as it is (see [afterSeenInForeground]) and no wake ends it
         *   while wakes are ignored, as they are with notifications turned
         *   off, so without the limit the app would read the relay on every
         *   connection for as long as that lasted. A clock set back reads
         *   as within the limit.
         * - No record: while a notification is showing, kept for a lost
         *   message.
         *
         * The limit changes this answer only. The record and what a wake is
         * told ([wakeArguments]) are the same before and after it.
         */
        fun handsOverIn(
            record: PendingGeneric?,
            communityId: String,
            showing: Boolean,
            nowMillis: Long,
        ): Boolean {
            if (record == null) return showing
            if (record.failedCommunityIds.isNotEmpty()) return communityId in record.failedCommunityIds
            val dismissedThrough = record.dismissedThroughMillis ?: return true
            return showing || nowMillis - dismissedThrough <= DISMISSAL_CATCH_UP_MILLIS
        }

        /**
         * Whether the generic notification stands in for a wake's push once
         * its result is in: the wake could not read every community
         * ([incomplete]) and nothing it posted alerted, so the push may be
         * for a message it could not read and would otherwise pass in
         * silence. The wake then posts the notification, again when one is
         * showing, and it alerts.
         *
         * Nothing alerts when the wake [found] no message, or only messages
         * an earlier generic notification [alerted] for. When this wake
         * posted the notification itself before its result
         * ([postedThisWake]), that was the alert: it goes on standing in
         * for a wake that found nothing, and gives way to messages.
         */
        fun standsInForWake(
            incomplete: Boolean,
            found: Boolean,
            alerted: Boolean,
            postedThisWake: Boolean,
        ): Boolean = incomplete && !alerted && !(found && postedThisWake)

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
 * and connected to them. A dismissal that covers every community stays
 * until a wake has read every one, with no limit of time. It is not backed
 * up: it describes a notification on this phone.
 *
 * Every change goes through [recordFailure], [recordWake],
 * [recordSeenInForeground], [clear] or [markDismissed].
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
     * Whether the app has anything to take over once it is on screen and
     * connected to [communityId], given whether a generic notification is
     * [showing] (see [PendingGeneric.handsOverIn]). It reads the record and
     * changes nothing.
     */
    fun handsOverIn(communityId: String, showing: Boolean): Boolean =
        PendingGeneric.handsOverIn(read(), communityId, showing, now())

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

    /**
     * Records a wake that could not read [failedCommunityIds], or null when
     * it can't say which communities it missed (see
     * [PendingGeneric.afterWake]). Returns the record that is left, or null
     * when there is none.
     */
    fun recordWake(failedCommunityIds: Set<String>?): PendingGeneric? =
        update { it.afterWake(failedCommunityIds) }

    /**
     * Records that the app has been on screen and connected to
     * [communityId] (see [PendingGeneric.afterSeenInForeground]). Returns
     * the record that is left, or null when there is none.
     */
    fun recordSeenInForeground(communityId: String): PendingGeneric? =
        update { it.afterSeenInForeground(communityId) }

    private fun update(change: (PendingGeneric) -> PendingGeneric?): PendingGeneric? = synchronized(lock) {
        val current = read() ?: return null
        val next = change(current)
        if (next == null) clear() else if (next != current) write(next)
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
