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
 * A record that names communities may also stand for some it can't name
 * ([unnamed]): a wake since they were named could not say which it missed.
 * Until a wake names what it could not read, or the app has been open in
 * any community, a dismissal of it covers every one.
 *
 * The two times also say whether a notification has been posted since the
 * one the user dismissed: [firstPostedAtMillis] is then the later (see
 * [userDismissed]).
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
    /**
     * When this notification first alerted: the time of its first post
     * that did, or null when none has. A post does not alert when the wake
     * makes it silently, beside notifications that alerted, or when the
     * user has turned the "Other" channel off or down. A post that did not
     * alert told the user nothing, so it alerted for no message (see
     * [alertedFor]).
     */
    val alertedAtMillis: Long? = null,
    /**
     * Whether the notification also stands for communities it can't name,
     * beside [failedCommunityIds]: a wake since those were named posted it,
     * or left it standing, and could not say which communities it missed.
     * The message that wake's push was for may be in any community.
     *
     * Only a record that names communities has it. One that names none
     * can't say what it waits on at all, and has rules of its own.
     *
     * It lasts until a wake names what it could not read, or the app has
     * been open in any community ([waitingOn]). While it lasts, the user
     * dismissing the notification covers every community
     * ([afterDismissal]). It adds nothing to what a wake waits on: like a
     * record that names none, the unnamed part goes with the first wake
     * that names what it missed.
     */
    val unnamed: Boolean = false,
) {
    /**
     * Whether the user dismissed a notification that could not say which
     * communities it waited on, or could not name them all ([unnamed]).
     * The dismissal covers every community, as [wakeArguments] tells each
     * wake, so it is not forgotten until a wake has read every one, however
     * long that takes: a wake that reads the messages it covers after the
     * record was forgotten would post them. The app's report does not end
     * it either: it removes a notification posted since, and leaves the
     * dismissal (see [afterSeenInForeground]).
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
     *
     * A wake that names what it could not read ends [unnamed]: the rest
     * answered, so the record stands for no community it can't name. One
     * that can't say leaves it as it is.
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
     *
     * [waiting] is everything the record stands for from now, so it is no
     * longer [unnamed]: a wake has named what it could not read, or the
     * app has taken over what could not be named.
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
            unnamed = false,
        )
    }

    /**
     * This record once a wake that can't say which communities it missed
     * has posted its notification or left it standing: beside the
     * communities it names, it stands for some it can't name ([unnamed]).
     * A record that names none is unchanged, since it can't say what it
     * waits on already.
     */
    private fun unnamedFromNow(): PendingGeneric =
        if (failedCommunityIds.isEmpty() || unnamed) this else copy(unnamed = true)

    /**
     * The record once the app has been on screen and connected to
     * [communityId], or null once it has nothing left to wait for. The app
     * shows what is unread there, so the notification has nothing left to
     * stand for in that community, unless a dismissal covers it.
     *
     * The report changes the record and nothing else. It withholds no
     * message from a later wake: one that reads this community notifies
     * for what it finds there, unless the app received it while it was
     * connected. The time of the report says nothing of which messages the
     * app had, since one sent before it can reach the relay after it.
     *
     * A dismissal that covers every community is kept: the app has been
     * open in this community alone, and the record can't name the others.
     * A notification posted since the dismissal has now been handed over,
     * so the first post time goes back to the dismissed notification's,
     * which is how the record says that nothing has been posted since. The
     * time it alerted goes back as far, so messages the newer notification
     * alerted for in other communities alert again when a wake reads them
     * ([alertedFor]), as they do once any generic notification has been
     * handed over.
     *
     * A dismissal that names its communities is kept too. The report
     * never ends a dismissal: only a wake that reads the community does
     * ([afterWake]), since that wake is the one told to withhold the
     * dismissed messages. With the community gone from the record, the
     * next wake to read it would be told of no dismissal and would post
     * them. So a community the dismissal covers ([dismissalCovers]) stays
     * waited on and covered, and a notification that is showing for it
     * stays, until a wake reads that community or the user taps or
     * dismisses it. A community the record waits on and the dismissal does
     * not cover goes with the report, as with no dismissal.
     *
     * An [unnamed] record is taken over in whichever community this is, as
     * one that names none is: the report ends what it could not name, and
     * the record goes on waiting on the communities it names, less
     * [communityId] unless a dismissal covers it.
     */
    fun afterSeenInForeground(communityId: String): PendingGeneric? {
        val dismissedThrough = dismissedThroughMillis
        if (dismissedThrough != null && dismissedEverywhere) {
            return copy(
                firstPostedAtMillis = dismissedThrough,
                alertedAtMillis = alertedAtMillis?.let { minOf(it, dismissedThrough) },
            )
        }
        val waiting = if (dismissalCovers(communityId)) failedCommunityIds else failedCommunityIds - communityId
        return if (waiting.isEmpty()) null else waitingOn(waiting)
    }

    /**
     * Whether a dismissal on this record covers [communityId]: the user
     * dismissed a notification that waited on it, or one that could not
     * say which communities it waited on ([dismissedEverywhere]), and no
     * wake has read it since.
     */
    fun dismissalCovers(communityId: String): Boolean =
        dismissedThroughMillis != null && (dismissedEverywhere || communityId in dismissedCommunityIds)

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
     * An [unnamed] record stood for communities it can't name, so the
     * dismissal covers every community, and the record becomes one that
     * names none ([dismissedEverywhere]). Covering only the ones it names
     * would let a wake post the message the dismissed notification was
     * posted for, which may be in any other.
     *
     * Dismissing the record's own notification leaves the two times equal,
     * so the record says that nothing has been posted since.
     */
    fun afterDismissal(postedAtMillis: Long): PendingGeneric {
        val dismissedThrough = dismissedThroughMillis
        if (dismissedThrough != null && postedAtMillis <= dismissedThrough) return this
        val covered = if (unnamed) emptySet() else failedCommunityIds
        return copy(
            failedCommunityIds = covered,
            dismissedThroughMillis = postedAtMillis,
            dismissedCommunityIds = covered,
            unnamed = false,
        )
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
         * screen and connected to while the wake ran. It shows what is
         * unread there, so the notification waits on what the wake could
         * not read less those, and on nothing once none is left.
         *
         * [covered] are the reported communities a dismissal on record
         * covers (see [dismissedAmong]). The app's report does not end a
         * dismissal ([afterSeenInForeground]), and this result must not
         * either: the wake could not read them, so they stay among what
         * the record waits on, and the dismissal goes on covering them.
         * Leaving them out would end the dismissal there, and the wake
         * that then reads one would post what the user dismissed. They
         * are named and nothing more: when the app reported every
         * community the wake could not read, nothing is posted for the
         * covered ones, and the record keeps them.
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
         *
         * When the user [dismissed] the notification the wake posted (see
         * [userDismissed]), the result only names what the wake could not
         * read, whatever the app reported: all of [failed], the reported
         * communities among them. The notification is not posted again,
         * since the user cleared it. Nor is the wake treated as having read
         * what the app reported, which would end the dismissal there: the
         * dismissal then covers the communities the wake could not read,
         * and the next wake that reads one withholds the dismissed
         * messages in it.
         */
        fun standInAfter(
            failed: Set<String>?,
            seenInForeground: Set<String>,
            postedThisWake: Boolean,
            showing: Boolean,
            dismissed: Boolean,
            covered: Set<String>,
        ): WakeStandIn {
            if (dismissed) return WakeStandIn(WakeStandIn.Step.NAME, failed)
            val unread = failed?.minus(seenInForeground - covered)
            val step = when {
                // The app reported every community the wake could not
                // read. Any of them still unread is one a dismissal covers.
                !failed.isNullOrEmpty() && seenInForeground.containsAll(failed) -> WakeStandIn.Step.SETTLE
                !postedThisWake -> WakeStandIn.Step.POST
                !showing && seenInForeground.isNotEmpty() && !unread.isNullOrEmpty() -> WakeStandIn.Step.POST_AGAIN
                else -> WakeStandIn.Step.NAME
            }
            return WakeStandIn(step, unread)
        }

        /**
         * The communities among [communityIds] that a dismissal on
         * [record] covers ([dismissalCovers]): none with no record. A wake
         * passes the communities the app reported while it ran, to learn
         * which of them its result must leave on record.
         */
        fun dismissedAmong(record: PendingGeneric?, communityIds: Set<String>): Set<String> =
            if (record == null) emptySet() else communityIds.filterTo(mutableSetOf()) { record.dismissalCovers(it) }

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
         * communities the app reported, apart from the reported ones a
         * dismissal on record covers ([covered], as for [standInAfter]),
         * which stay waited on. With no report the user cleared
         * it, and it stays cleared. It stays cleared too when the user
         * [dismissed] it (see [userDismissed]), whatever the app reported
         * afterwards.
         *
         * A tap removes the notification without a word to the app. With a
         * report during the wake it is taken for the report's removal.
         */
        fun lostStandInAfter(
            failed: Set<String>?,
            seenInForeground: Set<String>,
            postedThisWake: Boolean,
            showing: Boolean,
            dismissed: Boolean,
            covered: Set<String>,
        ): LostStandIn = when {
            !postedThisWake || showing -> LostStandIn(LostStandIn.Step.POST, failed)
            seenInForeground.isNotEmpty() && !dismissed ->
                LostStandIn(LostStandIn.Step.POST_AGAIN, failed?.minus(seenInForeground - covered))
            else -> LostStandIn(LostStandIn.Step.LEAVE, failed)
        }

        /**
         * Whether the user dismissed the generic notification a wake
         * posted, whose first post time is [postedAtMillis], or null when
         * the wake posted none: the [record] holds a dismissal of that
         * notification. A dismissal is recorded under the first post time
         * of the notification it was for ([afterDismissal]), so an earlier
         * notification's is before [postedAtMillis].
         *
         * The app's report leaves a dismissal on record
         * ([afterSeenInForeground]), so a notification the user dismissed
         * reads as dismissed however many communities the app has been
         * open in since.
         */
        fun userDismissed(record: PendingGeneric?, postedAtMillis: Long?): Boolean {
            val dismissedThrough = record?.dismissedThroughMillis ?: return false
            return postedAtMillis != null && dismissedThrough >= postedAtMillis
        }

        /**
         * The record after a wake that left the notification standing, having
         * failed to read [failed]: those are what it waits on from now, in
         * place of any it waited on before, since the rest answered. A null
         * [failed] leaves them as they were, and the record stands for
         * communities it can't name beside them ([unnamed]): the message
         * that wake's push was for may be in any. With no [current] record
         * the notification is new, posted at [nowMillis].
         *
         * A dismissal on record is not carried over to a community that
         * fails only now, and goes once none it covers still fails (see
         * [waitingOn]). That includes a wake that read every community and
         * keeps the notification for a lost message.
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
                failed == null -> current.unnamedFromNow()
                else -> current.waitingOn(failed)
            }
            return record.posted(alerts, nowMillis)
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
         * they are still unread. Its notification stands for more than
         * those, so the record is [unnamed]: the earlier dismissal goes on
         * covering what it covered, and a dismissal of this notification
         * covers every community. Anything else [previous] waited on went
         * with its notification, when the user opened the app from it.
         *
         * The new notification's time is later than the dismissed one's,
         * which is how the record says it was posted since, and that the
         * dismissal is not of this one (see [userDismissed]). On a clock
         * set back since the dismissal it is given the next millisecond
         * after it.
         *
         * [alerts] is whether this post alerted. It then alerted at its
         * first post time, and otherwise has not alerted: whether an
         * earlier notification did is not kept from [previous].
         */
        fun afterNewPost(
            previous: PendingGeneric?,
            failed: Set<String>?,
            nowMillis: Long,
            alerts: Boolean = false,
        ): PendingGeneric {
            val dismissed = previous
                ?.let { if (failed == null) it else it.waitingOn(failed) }
                ?.takeIf { it.dismissedThroughMillis != null }
            val dismissedThrough = dismissed?.dismissedThroughMillis
            val postedAt = if (dismissedThrough == null) nowMillis else maxOf(nowMillis, dismissedThrough + 1)
            val waiting = failed ?: dismissed?.failedCommunityIds.orEmpty()
            return PendingGeneric(
                firstPostedAtMillis = postedAt,
                failedCommunityIds = waiting,
                dismissedThroughMillis = dismissedThrough,
                dismissedCommunityIds = dismissed?.dismissedCommunityIds.orEmpty(),
                alertedAtMillis = postedAt.takeIf { alerts },
                unnamed = failed == null && waiting.isNotEmpty(),
            )
        }
    }
}

/**
 * What a wake's result does with the generic notification that stands in
 * for the communities it could not read (see [PendingGeneric.standInAfter]).
 * [unread] are those communities, less the ones the app took over while the
 * wake ran, or null when the wake can't say which it missed. The app takes
 * over no community a dismissal covers, so those stay among them. For a
 * notification the user dismissed it is every community the wake could not
 * read.
 */
internal data class WakeStandIn(val step: Step, val unread: Set<String>?) {
    enum class Step {
        /** The wake has not posted the notification: post it, waiting on [unread]. */
        POST,

        /** The wake posted it before its result: it waits on [unread] from now, when they are known. */
        NAME,

        /** The app's report removed the one the wake posted: post it again, silently, waiting on [unread]. */
        POST_AGAIN,

        /**
         * The app reported every community the wake could not read: nothing
         * is posted, and the record goes on waiting only on [unread], the
         * ones a dismissal covers.
         */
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
 * communities it waits on, whether it also stands for some it can't name,
 * what the user dismissed, which of those communities that covers, and
 * when it first alerted.
 *
 * The record is saved, since it has to outlive both the notification and the
 * process that posted it. A dismissed notification leaves its record behind
 * until a wake reads the communities it waited on. The app being open and
 * connected to them does not end it. A dismissal that covers every
 * community stays until a wake has read every one. Neither has a limit of
 * time. It is not backed up: it describes a notification on this phone.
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
            val firstPostedAt = preferences.getLong(FIRST_POSTED_AT_KEY, 0)
            PendingGeneric(
                firstPostedAtMillis = firstPostedAt,
                failedCommunityIds = failed,
                dismissedThroughMillis = if (dismissed) preferences.getLong(DISMISSED_THROUGH_KEY, 0) else null,
                // A dismissal saved before the communities it covers were
                // saved covered the ones the record waited on.
                dismissedCommunityIds = if (dismissed) {
                    preferences.getStringSet(DISMISSED_COMMUNITIES_KEY, null)?.toSet() ?: failed
                } else {
                    emptySet()
                },
                // A record saved before the time it alerted was saved was
                // taken to have alerted at its first post.
                alertedAtMillis = if (preferences.contains(ALERTED_AT_KEY)) {
                    preferences.getLong(ALERTED_AT_KEY, NEVER_ALERTED).takeIf { it != NEVER_ALERTED }
                } else {
                    firstPostedAt
                },
                // Saved only when true, and only for a record that names
                // communities. One saved before this was names all it
                // stands for.
                unnamed = failed.isNotEmpty() && preferences.getBoolean(UNNAMED_KEY, false),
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
                    .remove(FAILED_KEY)
                    .remove(DISMISSED_THROUGH_KEY)
                    .remove(DISMISSED_COMMUNITIES_KEY)
                    .remove(ALERTED_AT_KEY)
                    .remove(UNNAMED_KEY),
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
            // Always saved, so that a record with no time is read as one
            // that has not alerted, and not as one saved before this was.
            .putLong(ALERTED_AT_KEY, record.alertedAtMillis ?: NEVER_ALERTED)
        val dismissedThrough = record.dismissedThroughMillis
        if (dismissedThrough == null) {
            editor.remove(DISMISSED_THROUGH_KEY).remove(DISMISSED_COMMUNITIES_KEY)
        } else {
            editor.putLong(DISMISSED_THROUGH_KEY, dismissedThrough)
                .putStringSet(DISMISSED_COMMUNITIES_KEY, record.dismissedCommunityIds)
        }
        if (record.unnamed) editor.putBoolean(UNNAMED_KEY, true) else editor.remove(UNNAMED_KEY)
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
        private const val ALERTED_AT_KEY = "pending_generic.alerted_at"
        private const val UNNAMED_KEY = "pending_generic.unnamed"

        // Saved under [ALERTED_AT_KEY] for a notification that has not
        // alerted. No message was created by then.
        private const val NEVER_ALERTED = Long.MIN_VALUE

        // One lock for every instance, since the app's share one file.
        private val lock = Any()
    }
}
