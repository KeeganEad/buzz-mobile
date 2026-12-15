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
     * shows what is unread there, so the notification has nothing left to
     * stand for in that community.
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

    companion object {
        /**
         * What a wake's result does with the generic notification that
         * stands in for [failed], the communities the wake could not read,
         * or null when it can't say which it missed.
         *
         * [seenInForeground] are the communities the app reported it was on
         * screen and connected to while the wake ran. It shows what is
         * unread there, so the notification waits on what the wake could
         * not read less those, and on nothing once none is left.
         *
         * A report during the wake can also remove the notification the
         * wake posted before its result ([postedThisWake]), since that one
         * names no community yet. When the result then names communities
         * the app did not report and no notification is [showing], the wake
         * posts it again to wait on them. Without a report a notification
         * that is not showing was cleared by the user, and stays cleared.
         * With one, the report is taken to be what removed it, though a
         * tap may have, which tells the app nothing. A wake that can't say
         * what it missed posts nothing again: that notification would wait
         * on nothing.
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
         * What a wake's result does with the generic notification when it
         * reports a message it lost track of. No wake can name that message
         * or find it again, so the notification stands in for it, marked so
         * that no wake removes it. [failed] are the communities the wake
         * could not read, or null when it can't say which it missed.
         *
         * A wake that has not posted the notification ([postedThisWake]),
         * or whose notification is still [showing], posts it with the
         * mark, waiting on [failed].
         *
         * One whose notification is gone looks at why. The app's report
         * that it was on screen and connected to a community
         * ([seenInForeground], the ones it reported while the wake ran)
         * removes a notification that names no community yet, and it was
         * made before the wake knew of the lost message. The notification
         * is then posted again, with the mark, to wait on [failed] less the
         * communities the app reported. With no report the user cleared
         * it, and it stays cleared.
         *
         * A tap removes the notification without a word to the app. With a
         * report during the wake it is taken for the report's removal.
         */
        fun lostStandInAfter(
            failed: Set<String>?,
            seenInForeground: Set<String>,
            postedThisWake: Boolean,
            showing: Boolean,
        ): LostStandIn = when {
            !postedThisWake || showing -> LostStandIn(LostStandIn.Step.POST, failed)
            seenInForeground.isNotEmpty() ->
                LostStandIn(LostStandIn.Step.POST_AGAIN, failed?.minus(seenInForeground))
            else -> LostStandIn(LostStandIn.Step.LEAVE, failed)
        }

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
 * What a wake's result does with the generic notification when it reports
 * a message it lost track of (see [PendingGeneric.lostStandInAfter]).
 * [waiting] are the communities a post of it waits on, or null when the
 * wake can't say which it missed.
 */
internal data class LostStandIn(val step: Step, val waiting: Set<String>?) {
    enum class Step {
        /** Post it, marked as standing in for a lost message, waiting on [waiting]. */
        POST,

        /** The app's report removed the one the wake posted: post it again, silently, with the mark. */
        POST_AGAIN,

        /** The user cleared the one the wake posted: post nothing. */
        LEAVE,
    }
}

/**
 * The record of the generic notification: when it was first posted, which
 * communities it waits on.
 *
 * The record is saved, since it has to outlive the process that posted the
 * notification: a later wake runs in another. It is not backed up: it
 * describes a notification on this phone.
 *
 * Every change goes through [recordFailure], [recordWake],
 * [recordSeenInForeground] or [clear].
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
     * the record that is left, or null when there is none. With no record
     * it writes nothing, and nothing but the record is saved.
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
                    .remove(FAILED_KEY),
            )
        }
    }

    private fun write(record: PendingGeneric) {
        val editor = preferences.edit()
            .putLong(FIRST_POSTED_AT_KEY, record.firstPostedAtMillis)
            .putStringSet(FAILED_KEY, record.failedCommunityIds)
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
        private const val FAILED_KEY = "pending_generic.failed_community_ids"

        // One lock for every instance, since the app's share one file.
        private val lock = Any()
    }
}
