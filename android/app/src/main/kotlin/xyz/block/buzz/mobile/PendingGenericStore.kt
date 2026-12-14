package xyz.block.buzz.mobile

import android.content.Context
import android.content.SharedPreferences

/**
 * What the generic notification is waiting for.
 *
 * [failedCommunityIds] are the communities no wake has read since it was
 * posted. It is empty when the wake that posted it could not say which it
 * missed. The notification then waits on nothing, so the first wake that
 * reads any community removes it. Once the user has dismissed it, though,
 * it stood for messages in every community, and the record stays until a
 * wake has read them all (see [dismissedEverywhere]).
 *
 * A dismissal covers [dismissedCommunityIds], the communities the
 * notification waited on when the user dismissed it, and from then on it
 * only narrows: a community a later wake fails to read is waited on and is
 * not covered.
 *
 * The two times also say whether a notification has been posted since the
 * one the user dismissed: [firstPostedAtMillis] is then the later (see
 * [handsOverIn]).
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
     * later, for a later failure, keeps it while a community the dismissal
     * covers still fails.
     */
    val dismissedThroughMillis: Long? = null,
    /**
     * The communities the dismissal covers: those among [failedCommunityIds]
     * that were waited on when the user dismissed the notification, and
     * have been ever since. Empty when the user dismissed none, and when
     * the record names no community, where the dismissal covers every one
     * (see [dismissedEverywhere]). Otherwise it is never empty: a dismissal
     * with nothing left to cover is dropped (see [waitingOn]).
     */
    val dismissedCommunityIds: Set<String> = emptySet(),
) {
    /**
     * Whether the user dismissed a notification that could not say which
     * communities it waited on. The dismissal covers every community, as
     * [wakeArguments] tells each wake, so it is not forgotten until a wake
     * has read every one, however long that takes: a wake that reads the
     * messages it covers after the record was forgotten would post them.
     * The app has nothing to take over for it, except from a notification
     * posted since (see [handsOverIn]).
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
     * [failed] from now, since the rest answered. A dismissal goes on
     * covering what it still waits on (see [waitingOn]).
     */
    fun afterWake(failed: Set<String>?): PendingGeneric? {
        val waiting = when {
            failed == null -> return takeIf { failedCommunityIds.isNotEmpty() || dismissedEverywhere }
            dismissedEverywhere -> failed
            else -> failedCommunityIds intersect failed
        }
        return if (waiting.isEmpty()) null else waitingOn(waiting)
    }

    /**
     * This record waiting on [waiting] in place of [failedCommunityIds],
     * with its dismissal narrowed to match. The dismissal goes on covering
     * the communities it covered that are among [waiting], and none it did
     * not: one that was not waited on when the user dismissed the
     * notification was read then, so a message there is not one the
     * notification stood for. A dismissal that covered every community
     * covers all of [waiting]. One left covering nothing is dropped, time
     * and all, which includes any dismissal when [waiting] is empty: the
     * wake that says so read every community, and so what was dismissed.
     */
    private fun waitingOn(waiting: Set<String>): PendingGeneric {
        val covered = when {
            dismissedThroughMillis == null -> emptySet()
            dismissedEverywhere -> waiting
            else -> dismissedCommunityIds intersect waiting
        }
        return copy(
            failedCommunityIds = waiting,
            dismissedThroughMillis = dismissedThroughMillis.takeIf { covered.isNotEmpty() },
            dismissedCommunityIds = covered,
        )
    }

    /**
     * The record once the app has been on screen and connected to
     * [communityId], or null once it has nothing left to wait for. The app
     * shows what is unread there and has recorded it as shown, so no wake
     * has anything left to read for it.
     *
     * A dismissal that covers every community is kept: the app has caught
     * up with this community alone, and the record can't name the others.
     * A notification posted since the dismissal has now been handed over,
     * so the first post time goes back to the dismissed notification's,
     * which is how the record says that nothing has been posted since. The
     * app then has nothing more to take over (see [handsOverIn]). Messages
     * the newer notification alerted for in other communities alert again
     * when a wake reads them ([alertedFor]), as they do once any generic
     * notification has been handed over.
     *
     * A dismissal that names its communities stops covering [communityId]
     * with the record (see [waitingOn]).
     */
    fun afterSeenInForeground(communityId: String): PendingGeneric? {
        val dismissedThrough = dismissedThroughMillis
        if (dismissedThrough != null && dismissedEverywhere) return copy(firstPostedAtMillis = dismissedThrough)
        val waiting = failedCommunityIds - communityId
        return if (waiting.isEmpty()) null else waitingOn(waiting)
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
     * then in the communities it waited on. That is this record's
     * notification, or an earlier one whose dismissal arrives after this
     * one was posted. A later dismissal is never moved back.
     *
     * The dismissal covers the communities the record waits on at this
     * moment. An earlier notification's are not on record, so its
     * dismissal is taken to cover them too. A dismissal that does not move
     * the time on leaves what is covered as it is: what an earlier one
     * covered has only narrowed since (see [waitingOn]).
     *
     * Dismissing the record's own notification leaves the two times equal,
     * so the record says that nothing has been posted since.
     */
    fun afterDismissal(postedAtMillis: Long): PendingGeneric {
        val dismissedThrough = dismissedThroughMillis
        if (dismissedThrough != null && postedAtMillis <= dismissedThrough) return this
        return copy(dismissedThroughMillis = postedAtMillis, dismissedCommunityIds = failedCommunityIds)
    }

    /**
     * What a wake tells Dart about a dismissal, which then records the
     * messages it covers as shown and returns none of them: those created by
     * `dismissedThroughMillis` in `dismissedCommunityIds`, the communities
     * the dismissal covers, or in every community when the record names
     * none. Empty when the user dismissed nothing.
     *
     * The communities are [dismissedCommunityIds] and not the ones the
     * record waits on, which may include one that first failed after the
     * dismissal. To Dart an empty list is every community, so a record that
     * names communities and covers none says nothing: no change leaves
     * such a record, and it must not withhold every community's messages.
     *
     * The time is this phone's and the messages' times are their senders'.
     */
    fun wakeArguments(): Map<String, Any> =
        dismissedThroughMillis?.takeIf { dismissedEverywhere || dismissedCommunityIds.isNotEmpty() }?.let {
            mapOf(DISMISSED_THROUGH_ARGUMENT to it, DISMISSED_COMMUNITIES_ARGUMENT to dismissedCommunityIds.sorted())
        }.orEmpty()

    companion object {
        const val DISMISSED_THROUGH_ARGUMENT = "dismissedThroughMillis"
        const val DISMISSED_COMMUNITIES_ARGUMENT = "dismissedCommunityIds"

        /**
         * Whether the app, on screen and connected to [communityId], has
         * anything to take over, which is what it asks before it reads the
         * relay.
         *
         * - A [record] that names communities: when [communityId] is one of
         *   them. One read of each ends it.
         * - One that names none and was not dismissed: always. The first
         *   community the app is open in takes it over, which ends it.
         * - A dismissal that covers every community: only when a
         *   notification has been posted since, which is a first post time
         *   later than the dismissed one's. The app's report ends that
         *   ([afterSeenInForeground]), and so does a dismissal of the newer
         *   notification ([afterDismissal]), so the app takes over once
         *   from each notification. The record answers, and not what is
         *   showing: a tap removes the notification before the app can
         *   ask.
         * - No record: while a notification is [showing], kept for a lost
         *   message. [showing] is not read otherwise.
         *
         * The dismissed notification itself leaves nothing to take over.
         * It is not showing, and every wake is told of the dismissal
         * ([wakeArguments]), so the messages it covers are withheld
         * whenever a wake reads them, whether or not the app recorded them
         * as shown. The app's report does not end such a record, and no
         * wake ends it while wakes are ignored, as they are with
         * notifications turned off. A yes would have the app read the relay
         * on every connection for as long as that lasted.
         */
        fun handsOverIn(record: PendingGeneric?, communityId: String, showing: Boolean): Boolean {
            if (record == null) return showing
            if (record.failedCommunityIds.isNotEmpty()) return communityId in record.failedCommunityIds
            val dismissedThrough = record.dismissedThroughMillis ?: return true
            return record.firstPostedAtMillis > dismissedThrough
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
         * What a wake's result does with the generic notification that
         * stands in for [failed], the communities the wake could not read,
         * or null when it can't say which it missed.
         *
         * [seenInForeground] are the communities the app reported it was on
         * screen and connected to while the wake ran. It has recorded their
         * unshown messages as shown, so the notification waits on what the
         * wake could not read less those, and on nothing once none is
         * left.
         *
         * A report during the wake can also remove the notification the
         * wake posted before its result ([postedThisWake]), since that one
         * names no community yet. When the result then names communities
         * the app did not report and no notification is [showing], the wake
         * posts it again to wait on them. Without a report a notification
         * that is not showing was cleared by the user, and stays cleared.
         * With one, the report is taken to be what removed it, though the
         * user may have. A wake that can't say what it missed posts
         * nothing again: that notification would wait on nothing.
         *
         * With no report during the wake this is what a wake does anyway:
         * it posts the notification, or names what the one it posted waits
         * on.
         */
        fun standInAfter(
            failed: Set<String>?,
            seenInForeground: Set<String>,
            postedThisWake: Boolean,
            showing: Boolean,
        ): WakeStandIn {
            val unread = failed?.minus(seenInForeground)
            val step = when {
                !failed.isNullOrEmpty() && unread.isNullOrEmpty() -> WakeStandIn.Step.SETTLE
                !postedThisWake -> WakeStandIn.Step.POST
                !showing && seenInForeground.isNotEmpty() && !unread.isNullOrEmpty() -> WakeStandIn.Step.POST_AGAIN
                else -> WakeStandIn.Step.NAME
            }
            return WakeStandIn(step, unread)
        }

        /**
         * The record after a wake that left the notification standing, having
         * failed to read [failed]: those are what it waits on from now, in
         * place of any it waited on before, since the rest answered. A null
         * [failed] leaves them as they were. With no [current] record the
         * notification is new, posted at [nowMillis].
         *
         * A dismissal on record is not carried over to a community that
         * fails only now, and goes once none it covers still fails (see
         * [waitingOn]). That includes a wake that read every community and
         * keeps the notification for a lost message.
         */
        fun afterFailure(current: PendingGeneric?, failed: Set<String>?, nowMillis: Long): PendingGeneric = when {
            current == null -> PendingGeneric(nowMillis, failed.orEmpty())
            failed == null -> current
            else -> current.waitingOn(failed)
        }

        /**
         * The record of a notification posted at [nowMillis] while none was
         * showing, by a wake that failed to read [failed], or null when it
         * can't say which communities it missed.
         *
         * What the user dismissed is kept from [previous], so the new
         * notification does not bring those messages back, unless the wake
         * read every community the dismissal covers and so has read them
         * too. The dismissal is not carried over to a community that fails
         * only now (see [waitingOn]). A wake that can't say what it missed
         * also keeps the communities a dismissed record waited on, since
         * they are still unread. Anything else [previous] waited on went
         * with its notification, when the user opened the app from it.
         *
         * The new notification's time is later than the dismissed one's,
         * which is how the record says it was posted since (see
         * [handsOverIn]). On a clock set back since the dismissal it is
         * given the next millisecond after it.
         */
        fun afterNewPost(previous: PendingGeneric?, failed: Set<String>?, nowMillis: Long): PendingGeneric {
            val dismissed = previous
                ?.let { if (failed == null) it else it.waitingOn(failed) }
                ?.takeIf { it.dismissedThroughMillis != null }
            val dismissedThrough = dismissed?.dismissedThroughMillis
            val postedAt = if (dismissedThrough == null) nowMillis else maxOf(nowMillis, dismissedThrough + 1)
            return PendingGeneric(
                firstPostedAtMillis = postedAt,
                failedCommunityIds = failed ?: dismissed?.failedCommunityIds.orEmpty(),
                dismissedThroughMillis = dismissedThrough,
                dismissedCommunityIds = dismissed?.dismissedCommunityIds.orEmpty(),
            )
        }
    }
}

/**
 * What a wake's result does with the generic notification that stands in
 * for the communities it could not read (see [PendingGeneric.standInAfter]).
 * [unread] are those communities, less the ones the app took over while the
 * wake ran, or null when the wake can't say which it missed.
 */
internal data class WakeStandIn(val step: Step, val unread: Set<String>?) {
    enum class Step {
        /** The wake has not posted the notification: post it, waiting on [unread]. */
        POST,

        /** The wake posted it before its result: it waits on [unread] from now, when they are known. */
        NAME,

        /** The app's report removed the one the wake posted: post it again, silently, waiting on [unread]. */
        POST_AGAIN,

        /** The app took over every community the wake could not read: the wake has read the rest. */
        SETTLE,
    }
}

/**
 * The record of the generic notification: when it was first posted, which
 * communities it waits on, what the user dismissed and which of those
 * communities that covers.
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
 *
 * [preferences] is where the record is saved, and [now] the clock a new
 * notification's first post time is read from.
 */
internal class PendingGenericStore(
    private val preferences: SharedPreferences,
    private val now: () -> Long = System::currentTimeMillis,
) {
    /** The store the app uses, saved in its `buzz_push` preferences. */
    constructor(context: Context, now: () -> Long = System::currentTimeMillis) : this(
        context.applicationContext.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE),
        now,
    )

    /**
     * The record, or null when no generic notification is pending and none
     * the user dismissed is still waiting to be read. It is the saved
     * record as it is, whatever its age.
     */
    fun read(): PendingGeneric? = synchronized(lock) {
        if (!preferences.contains(FIRST_POSTED_AT_KEY)) {
            null
        } else {
            // Copies: a set the preferences return must not be modified.
            val failed = preferences.getStringSet(FAILED_KEY, null).orEmpty().toSet()
            val dismissed = preferences.contains(DISMISSED_THROUGH_KEY)
            PendingGeneric(
                firstPostedAtMillis = preferences.getLong(FIRST_POSTED_AT_KEY, 0),
                failedCommunityIds = failed,
                dismissedThroughMillis = if (dismissed) preferences.getLong(DISMISSED_THROUGH_KEY, 0) else null,
                // A dismissal saved before the communities it covers were
                // saved covered the ones the record waited on.
                dismissedCommunityIds = if (dismissed) {
                    preferences.getStringSet(DISMISSED_COMMUNITIES_KEY, null)?.toSet() ?: failed
                } else {
                    emptySet()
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
        PendingGeneric.handsOverIn(read(), communityId, showing)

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
            save(
                preferences.edit()
                    .remove(FIRST_POSTED_AT_KEY)
                    .remove(FAILED_KEY)
                    .remove(DISMISSED_THROUGH_KEY)
                    .remove(DISMISSED_COMMUNITIES_KEY),
            )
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
            editor.remove(DISMISSED_THROUGH_KEY).remove(DISMISSED_COMMUNITIES_KEY)
        } else {
            editor.putLong(DISMISSED_THROUGH_KEY, dismissedThrough)
                .putStringSet(DISMISSED_COMMUNITIES_KEY, record.dismissedCommunityIds)
        }
        save(editor)
    }

    // Saved with `apply()`, which changes the preferences in memory before
    // it returns and leaves the file to Android, off the caller's thread.
    // That is the main thread for the app's report, a wake's callbacks and
    // the dismissal receiver. The next read sees the record at once, and
    // Android writes the file before it lets the receiver finish or the
    // wake's service stop. A write that fails is not reported.
    private fun save(editor: SharedPreferences.Editor) {
        editor.apply()
    }

    companion object {
        // The file the notification permission prompt uses, which the backup
        // rules already leave out.
        private const val PREFERENCES = "buzz_push"
        private const val FIRST_POSTED_AT_KEY = "pending_generic.first_posted_at"
        private const val FAILED_KEY = "pending_generic.failed_community_ids"
        private const val DISMISSED_THROUGH_KEY = "pending_generic.dismissed_through"
        private const val DISMISSED_COMMUNITIES_KEY = "pending_generic.dismissed_community_ids"

        // One lock for every instance, since the app's share one file.
        private val lock = Any()
    }
}
