package xyz.block.buzz.mobile

import android.content.Context
import android.content.SharedPreferences

/**
 * What the generic notification is waiting for.
 *
 * [failedCommunityIds] are the communities no wake has read since it was
 * posted. It is empty when the wake that posted it could not say which it
 * missed. The notification then waits on nothing, so the first wake that
 * reads any community removes it.
 */
internal data class PendingGeneric(
    /** Wall-clock time of the first post. A re-post of one still showing keeps it. */
    val firstPostedAtMillis: Long,
    val failedCommunityIds: Set<String>,
    /** Zero is an older record without a delete intent. */
    val generation: Long = 0,
) {
    /**
     * The record after a wake that could not read [failed], or null once it
     * has nothing left to wait for. A null [failed] is a wake that can't say
     * which communities it missed, so every one may still be failing.
     *
     * It goes on waiting on the communities it names that are among
     * [failed].
     */
    fun afterWake(failed: Set<String>?): PendingGeneric? {
        val waiting = when {
            failed == null -> return takeIf { failedCommunityIds.isNotEmpty() }
            else -> failedCommunityIds intersect failed
        }
        return if (waiting.isEmpty()) null else waitingOn(waiting)
    }

    /** This record waiting on [waiting] in place of [failedCommunityIds]. */
    private fun waitingOn(waiting: Set<String>): PendingGeneric = copy(failedCommunityIds = waiting)

    /**
     * The record once the app has been on screen and connected to
     * [communityId], or null once it has nothing left to wait for. The app
     * takes over the generic cue there; it need not have loaded unread history.
     *
     * The report changes the record and nothing else. It withholds no
     * message from a later wake: one that reads this community notifies
     * for what it finds there, unless the app received it while it was
     * connected. The time of the report says nothing of which messages the
     * app had, since one sent before it can reach the relay after it.
     */
    fun afterSeenInForeground(communityId: String): PendingGeneric? {
        val waiting = failedCommunityIds - communityId
        return if (waiting.isEmpty()) null else waitingOn(waiting)
    }

    /** A delete belongs only to the card whose intent carried this generation. */
    fun afterDismissal(deletedGeneration: Long): PendingGeneric? =
        if (generation > 0 && generation == deletedGeneration) null else this

    companion object {
        /** Retained across clears; never derived from either phone's clock. */
        fun nextGeneration(previous: Long): Long = Math.incrementExact(previous)

        /** No generic post survives a report during this wake, whatever failed. */
        fun standInAfter(seenInForeground: Boolean, postedThisWake: Boolean, dismissed: Boolean = false): WakeStandIn = when {
            dismissed -> WakeStandIn.LEAVE
            seenInForeground -> WakeStandIn.REMOVE
            postedThisWake -> WakeStandIn.NAME
            else -> WakeStandIn.POST
        }

        /** A lost message cannot bring back a card this run's delete callback cleared. */
        fun lostStandInAfter(dismissed: Boolean): Boolean = !dismissed

        /**
         * Remove this wake's own card without consulting Android's asynchronous
         * notification list. If it posted none, settle the earlier record by
         * the normal wake rule: a report for A does not end B's failed record.
         */
        fun afterForegroundWake(
            current: PendingGeneric?,
            postedThisWake: Boolean,
            failed: Set<String>?,
        ): PendingGeneric? = if (postedThisWake) null else current?.afterWake(failed)

        /**
         * The record after a wake that left the notification standing, having
         * failed to read [failed]: those are what it waits on from now, in
         * place of any it waited on before, since the rest answered. A null
         * [failed] leaves them as they were. With no [current] record
         * the notification is new, posted at [nowMillis].
         */
        fun afterFailure(
            current: PendingGeneric?,
            failed: Set<String>?,
            nowMillis: Long,
        ): PendingGeneric {
            val record = when {
                current == null -> PendingGeneric(nowMillis, failed.orEmpty())
                failed == null -> current
                else -> current.waitingOn(failed)
            }
            return record
        }

        /**
         * The record of a notification posted at [nowMillis] while none was
         * showing, by a wake that failed to read [failed], or null when it
         * can't say which communities it missed. Nothing [previous] waited
         * on is kept: it went with its notification, when the user cleared
         * it or opened the app from it.
         */
        @Suppress("UNUSED_PARAMETER")
        fun afterNewPost(
            previous: PendingGeneric?,
            failed: Set<String>?,
            nowMillis: Long,
        ): PendingGeneric = PendingGeneric(
            firstPostedAtMillis = nowMillis,
            failedCommunityIds = failed.orEmpty(),
        )
    }
}

/** A wake either posts, names its existing card, or yields to the foreground app. */
internal enum class WakeStandIn { POST, NAME, REMOVE, LEAVE }

/**
 * The record of the generic notification: when it was first posted, which
 * communities it waits on.
 *
 * The record is saved, since it has to outlive the process that posted the
 * notification: a later wake runs in another. It is not backed up: it
 * describes a notification on this phone.
 *
 * Every change goes through [recordFailure], [recordWake],
 * [recordSeenInForeground], [recordDismissal] or [clear]. The generation counter
 * survives clearing the record, so a late delete never identifies a new card.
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

    /** The record, or null when no generic notification is pending. */
    fun read(): PendingGeneric? = synchronized(lock) {
        if (!preferences.contains(FIRST_POSTED_AT_KEY)) {
            null
        } else {
            // Copies: a set the preferences return must not be modified.
            val failed = preferences.getStringSet(FAILED_KEY, null).orEmpty().toSet()
            val firstPostedAt = preferences.getLong(FIRST_POSTED_AT_KEY, 0)
            PendingGeneric(
                firstPostedAtMillis = firstPostedAt,
                failedCommunityIds = failed,
                generation = preferences.getLong(GENERATION_KEY, 0),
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
     * showing. It starts a record at the current time too (see
     * [PendingGeneric.afterNewPost]).
     */
    fun recordFailure(
        failedCommunityIds: Set<String>?,
        newNotification: Boolean = false,
    ): PendingGeneric =
        synchronized(lock) {
            val current = read()
            val record = if (newNotification) {
                PendingGeneric.afterNewPost(current, failedCommunityIds, now())
            } else {
                PendingGeneric.afterFailure(current, failedCommunityIds, now())
            }
            val next = if (newNotification || current == null) {
                record.copy(generation = PendingGeneric.nextGeneration(preferences.getLong(COUNTER_KEY, 0)))
            } else record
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
     * the record that is left, or null when there is none. With no record
     * it writes nothing, and nothing but the record is saved.
     */
    fun recordSeenInForeground(communityId: String): PendingGeneric? =
        update { it.afterSeenInForeground(communityId) }

    /** Applies the running wake's hand-off without adding any saved state. */
    fun recordForegroundWake(postedThisWake: Boolean, failed: Set<String>?): PendingGeneric? =
        update { PendingGeneric.afterForegroundWake(it, postedThisWake, failed) }

    /** Clear only the matching card. No dismissal is saved for a later wake. */
    fun recordDismissal(generation: Long): Boolean = synchronized(lock) {
        val current = read() ?: return false
        if (current.afterDismissal(generation) != null) return false
        clear()
        true
    }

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
                    .remove(GENERATION_KEY),
            )
        }
    }

    private fun write(record: PendingGeneric) {
        val editor = preferences.edit()
            .putLong(FIRST_POSTED_AT_KEY, record.firstPostedAtMillis)
            .putStringSet(FAILED_KEY, record.failedCommunityIds)
            .putLong(GENERATION_KEY, record.generation)
            .putLong(COUNTER_KEY, maxOf(record.generation, preferences.getLong(COUNTER_KEY, 0)))
        save(editor)
    }

    // Saved with `apply()`, which changes the preferences in memory before
    // it returns and leaves the file to Android, off the caller's thread.
    // That is the main thread for the app's report and a wake's callbacks.
    // The next read sees the record at once, and Android writes the file
    // before it lets the wake's service stop. A write that fails is not
    // reported.
    private fun save(editor: SharedPreferences.Editor) {
        editor.apply()
    }

    companion object {
        // The file the notification permission prompt uses, which the backup
        // rules already leave out.
        private const val PREFERENCES = "buzz_push"
        private const val FIRST_POSTED_AT_KEY = "pending_generic.first_posted_at"
        private const val GENERATION_KEY = "pending_generic.generation"
        private const val COUNTER_KEY = "pending_generic.generation_counter"
        private const val FAILED_KEY = "pending_generic.failed_community_ids"

        // One lock for every instance, since the app's share one file.
        private val lock = Any()
    }
}
