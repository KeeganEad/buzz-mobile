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
 *
 * Posting the notification is not the same as alerting with it. Only
 * [alertedAtMillis] says that it alerted, and so which messages a later
 * wake may post without a second alert (see [alertedFor]).
 */
internal data class PendingGeneric(
    /** Wall-clock time of the first post. A re-post of one still showing keeps it. */
    val firstPostedAtMillis: Long,
    val failedCommunityIds: Set<String>,
    /**
     * When this notification first alerted: the time of its first post
     * that did, or null when none has. A post does not alert when the wake
     * makes it silently, beside notifications that alerted, or when the
     * user has turned the "Other" channel off or down. A post that did not
     * alert told the user nothing, so it alerted for no message (see
     * [alertedFor]).
     */
    val alertedAtMillis: Long? = null,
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
     * Whether the notification already alerted for the messages a post adds
     * to a conversation, created at [createdAtMillis]: every one was created
     * at or before the time it first alerted ([alertedAtMillis]), so the
     * wake that posted it then, or an earlier one, is what failed to read
     * them. False when the post adds none, and when the notification has
     * not alerted: those messages then alert when they are posted.
     *
     * The times are the senders', compared with this phone's clock.
     */
    fun alertedFor(createdAtMillis: List<Long>): Boolean {
        val alertedAt = alertedAtMillis ?: return false
        return createdAtMillis.isNotEmpty() && createdAtMillis.all { it <= alertedAt }
    }

    /**
     * This record once a wake has posted its notification at [nowMillis],
     * with an alert when [alerts]. The first time it alerted is kept: a
     * later alert is for a wake that could not read a community, and the
     * messages created in between alert when they are posted.
     */
    private fun posted(alerts: Boolean, nowMillis: Long): PendingGeneric =
        if (alerts && alertedAtMillis == null) copy(alertedAtMillis = nowMillis) else this

    companion object {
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
         * [failed] leaves them as they were. With no [current] record
         * the notification is new, posted at [nowMillis].
         *
         * [alerts] is whether the wake posted the notification now, with
         * an alert. The first such time is recorded as when it alerted. A
         * wake that only names what its notification waits on posts
         * nothing, and neither it nor a silent post changes that time.
         */
        fun afterFailure(
            current: PendingGeneric?,
            failed: Set<String>?,
            nowMillis: Long,
            alerts: Boolean = false,
        ): PendingGeneric {
            val record = when {
                current == null -> PendingGeneric(nowMillis, failed.orEmpty())
                failed == null -> current
                else -> current.waitingOn(failed)
            }
            return record.posted(alerts, nowMillis)
        }

        /**
         * The record of a notification posted at [nowMillis] while none was
         * showing, by a wake that failed to read [failed], or null when it
         * can't say which communities it missed. Nothing [previous] waited
         * on is kept: it went with its notification, when the user cleared
         * it or opened the app from it.
         *
         * [alerts] is whether this post alerted. It then alerted at its
         * first post time, and otherwise has not alerted: whether an
         * earlier notification did is not kept from [previous].
         */
        @Suppress("UNUSED_PARAMETER")
        fun afterNewPost(
            previous: PendingGeneric?,
            failed: Set<String>?,
            nowMillis: Long,
            alerts: Boolean = false,
        ): PendingGeneric = PendingGeneric(
            firstPostedAtMillis = nowMillis,
            failedCommunityIds = failed.orEmpty(),
            alertedAtMillis = nowMillis.takeIf { alerts },
        )
    }
}

/**
 * The record of the generic notification: when it was first posted, which
 * communities it waits on, and when it first alerted.
 *
 * The record is saved, since it has to outlive the process that posted the
 * notification: a later wake runs in another. It is not backed up: it
 * describes a notification on this phone.
 *
 * Every change goes through [recordFailure], [recordWake] or [clear].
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
                // A record with no time has not alerted. That is also how
                // one saved by a build that kept no such time is read: that
                // build could post the notification silently, so its first
                // post is not known to have alerted. The messages it stood
                // for then alert when they are posted, as they did there.
                alertedAtMillis = if (preferences.contains(ALERTED_AT_KEY)) {
                    preferences.getLong(ALERTED_AT_KEY, 0)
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
     * showing. It starts a record at the current time too (see
     * [PendingGeneric.afterNewPost]).
     *
     * [alerts] is whether the wake is posting the notification with an
     * alert. The first time it does is recorded as when the notification
     * alerted. Leave it false for a silent post, a post in a channel that
     * does not alert, and a wake that posts nothing.
     */
    fun recordFailure(
        failedCommunityIds: Set<String>?,
        newNotification: Boolean = false,
        alerts: Boolean = false,
    ): PendingGeneric =
        synchronized(lock) {
            val current = read()
            val next = if (newNotification) {
                PendingGeneric.afterNewPost(current, failedCommunityIds, now(), alerts)
            } else {
                PendingGeneric.afterFailure(current, failedCommunityIds, now(), alerts)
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
                    .remove(ALERTED_AT_KEY),
            )
        }
    }

    private fun write(record: PendingGeneric) {
        val editor = preferences.edit()
            .putLong(FIRST_POSTED_AT_KEY, record.firstPostedAtMillis)
            .putStringSet(FAILED_KEY, record.failedCommunityIds)
        // Saved only once the notification has alerted, and removed for one
        // that has not, so that a new notification posted silently does not
        // keep the time an earlier one alerted.
        val alertedAt = record.alertedAtMillis
        if (alertedAt != null) editor.putLong(ALERTED_AT_KEY, alertedAt) else editor.remove(ALERTED_AT_KEY)
        save(editor)
    }

    // Saved with `apply()`, which changes the preferences in memory before
    // it returns and leaves the file to Android, off the caller's thread.
    // That is the main thread for a wake's callbacks.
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
        private const val ALERTED_AT_KEY = "pending_generic.alerted_at"

        // One lock for every instance, since the app's share one file.
        private val lock = Any()
    }
}
