package xyz.block.buzz.mobile

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.Bundle
import android.service.notification.StatusBarNotification
import androidx.core.app.NotificationChannelCompat
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.app.Person
import androidx.core.graphics.drawable.IconCompat

/** Where a notification's tap leads: the arguments of the app's message deep link. */
internal object NotificationOpen {
    const val ACTION = "xyz.block.buzz.mobile.OPEN_NOTIFICATION"
    private const val COMMUNITY_ID = "communityId"
    private const val CHANNEL_ID = "channelId"
    private const val EVENT_ID = "eventId"
    private const val THREAD_ROOT_ID = "threadRootId"

    /**
     * [identity] tells one notification's tap apart from another's: a
     * PendingIntent matches by action, data and component, not by extras, so
     * without it two conversations would share one and open the same target.
     */
    fun intent(context: Context, identity: String, target: Map<String, String>): Intent =
        Intent(context, MainActivity::class.java)
            .setAction(ACTION)
            .setData(Uri.fromParts(IDENTITY_SCHEME, identity, null))
            // A picker or Custom Tab in Buzz's task can sit above MainActivity.
            // These deliver the tap to the running MainActivity's onNewIntent
            // instead of starting a second one, or only raising the task.
            .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            .apply { target.forEach { (key, value) -> putExtra(key, value) } }

    private const val IDENTITY_SCHEME = "buzz-notification"

    /** The arguments `buzz/push` hands Dart, or null when [intent] is not a notification tap. */
    fun arguments(intent: Intent?): Map<String, String>? {
        if (intent?.action != ACTION) return null
        return listOf(COMMUNITY_ID, CHANNEL_ID, EVENT_ID, THREAD_ROOT_ID)
            .mapNotNull { key -> intent.getStringExtra(key)?.let { key to it } }
            .toMap()
    }
}

internal enum class WakeCategory(val dartName: String, val channelId: String) {
    DIRECT_MESSAGE("directMessage", "direct_messages"),
    MENTION("mention", "mentions"),
    ;

    companion object {
        fun fromDart(name: Any?): WakeCategory =
            entries.firstOrNull { it.dartName == name }
                ?: throw IllegalArgumentException("Unknown notification category: $name")
    }
}

/** One message a wake found, as Dart's `pushWakeChannelPayload` sends it. */
internal data class WakeNotification(
    val eventId: String,
    val createdAtMillis: Long,
    val title: String,
    val body: String,
    val conversationId: String,
    val conversationTitle: String?,
    val category: WakeCategory,
    val target: Map<String, String>,
    /**
     * The sender, scoped to their community, or null when the wake has none.
     * It keys the sender's `Person`, so two senders with one display name stay
     * apart, and names their avatar among the result's, which Dart sends once
     * per sender however many of their messages it found.
     */
    val senderKey: String? = null,
) {
    companion object {
        fun fromDart(value: Any?): WakeNotification {
            val map = value as? Map<*, *> ?: throw IllegalArgumentException("Not a notification")
            fun text(key: String) =
                map[key] as? String ?: throw IllegalArgumentException("Missing $key")
            val target = map["target"] as? Map<*, *> ?: throw IllegalArgumentException("Missing target")
            return WakeNotification(
                eventId = text("eventId"),
                createdAtMillis = (map["createdAtMillis"] as? Number)?.toLong()
                    ?: throw IllegalArgumentException("Missing createdAtMillis"),
                title = text("title"),
                body = text("body"),
                conversationId = text("conversationId"),
                conversationTitle = map["conversationTitle"] as? String,
                category = WakeCategory.fromDart(map["category"]),
                target = target.entries.associate { (key, value) ->
                    key as String to value as String
                },
                senderKey = map["senderKey"] as? String,
            )
        }
    }
}

/**
 * Android's word that the user dismissed the generic notification, by
 * swiping it away or clearing all notifications. It is the notification's
 * delete intent, which is not sent when the user taps the notification or
 * the app removes it. The record keeps the dismissal, so a later wake does
 * not notify for the messages the notification stood for (see
 * [WakeNotifier.dismissedWakeArguments]).
 */
class GenericDismissedReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val postedAtMillis = intent.getLongExtra(FIRST_POSTED_AT_EXTRA, NO_TIME)
        if (postedAtMillis != NO_TIME) PendingGenericStore(context).markDismissed(postedAtMillis)
    }

    internal companion object {
        private const val FIRST_POSTED_AT_EXTRA = "firstPostedAtMillis"
        private const val NO_TIME = -1L

        /**
         * The delete intent of the generic notification first posted at
         * [firstPostedAtMillis]. It names the time, so a dismissal that is
         * delivered after a newer notification was posted is not taken for
         * a dismissal of that one. A re-post of one still showing has the
         * same time, and so the same intent.
         */
        fun deleteIntent(context: Context, firstPostedAtMillis: Long): PendingIntent =
            PendingIntent.getBroadcast(
                context,
                0,
                Intent(context, GenericDismissedReceiver::class.java)
                    .putExtra(FIRST_POSTED_AT_EXTRA, firstPostedAtMillis),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
    }
}

/**
 * What a step of a wake left of the generic notification: whether the wake
 * has it [posted], and whether a post that step made [alerted]. One made
 * silently, or in a channel that does not alert, did not.
 */
internal data class GenericPost(val posted: Boolean, val alerted: Boolean)

/**
 * Posts what a push wake found: one `MessagingStyle` notification per
 * conversation, and the generic one for a wake that found nothing in time.
 * What the generic one waits on is kept in [pending], since it has to
 * outlive the notification, and so is when it alerted, which a post made
 * silently or in a channel the user turned off does not do (see
 * [postGeneric]). Messages it alerted for are then posted without
 * a second alert (see [postConversations]), the open app takes over from it
 * one community at a time, apart from a community a dismissal covers (see
 * [seenInForeground]), a wake that was still
 * running then waits again on what the app did not take over, unless the
 * user dismissed its notification (see [standIn]), and posts it again for
 * a message it lost track of (see [keepGeneric]), and one the user
 * dismissed keeps later wakes from notifying for the messages it stood for
 * (see [dismissedWakeArguments]).
 */
internal class WakeNotifier(
    private val context: Context,
    private val pending: PendingGenericStore = PendingGenericStore(context),
) {
    private val manager = NotificationManagerCompat.from(context)

    // The first post time of the generic notification this notifier last
    // posted, or null when it has posted none. A wake has a notifier of
    // its own, so this is the notification its wake posted. Its delete
    // intent names that time, which is how a dismissal of it is told
    // from the app taking it over (see [standIn] and [keepGeneric]).
    private var genericPostedAtMillis: Long? = null

    companion object {
        const val OTHER_CHANNEL = "other"
        private const val GROUP_KEY = "xyz.block.buzz.mobile.conversations"
        private const val CONVERSATION_ID = 1
        private const val GENERIC_ID = 2
        private const val GENERIC_TAG = "generic"
        private const val EVENT_ID_EXTRA = "eventId"
        private const val LOST_EXTRA = "xyz.block.buzz.mobile.lost"

        /** Side of the avatars the app saves (`pushAvatarThumbnailSize` in Dart). */
        const val AVATAR_MAX_SIDE = 160

        private fun conversationTag(conversationId: String) = "conversation:$conversationId"

        /**
         * The saved avatar [png], or null when it doesn't decode or is larger
         * than the app saves, so a bad file costs the picture, never a full-size
         * decode on the main thread.
         */
        private fun decodeAvatar(png: ByteArray): Bitmap? {
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeByteArray(png, 0, png.size, bounds)
            if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
            if (bounds.outWidth > AVATAR_MAX_SIDE || bounds.outHeight > AVATAR_MAX_SIDE) return null
            return BitmapFactory.decodeByteArray(png, 0, png.size)
        }
    }

    fun createChannels() {
        fun channel(id: String, name: Int, importance: Int) =
            NotificationChannelCompat.Builder(id, importance)
                .setName(context.getString(name))
                .build()
        manager.createNotificationChannelsCompat(
            listOf(
                channel(
                    WakeCategory.DIRECT_MESSAGE.channelId,
                    R.string.notification_channel_direct_messages,
                    NotificationManagerCompat.IMPORTANCE_HIGH,
                ),
                channel(
                    WakeCategory.MENTION.channelId,
                    R.string.notification_channel_mentions,
                    NotificationManagerCompat.IMPORTANCE_HIGH,
                ),
                channel(
                    OTHER_CHANNEL,
                    R.string.notification_channel_other,
                    NotificationManagerCompat.IMPORTANCE_DEFAULT,
                ),
            ),
        )
    }

    /**
     * Posts each conversation's messages, added to what its notification
     * already shows, with the senders' [avatars] (PNGs by sender key). [silent]
     * keeps them from alerting, for a result that replaces a generic
     * notification its wake posted with an alert.
     *
     * A conversation is also kept from alerting when a generic notification
     * is on record and every message this post adds to it was created by the
     * time that one first alerted (see [PendingGeneric.alertedFor]): an
     * earlier wake could not read them and alerted with it instead. One that
     * adds a message created since alerts, unless [silent], and so does
     * every one when the generic notification has not alerted.
     *
     * Returns whether any conversation was posted to alert.
     */
    fun postConversations(
        notifications: List<WakeNotification>,
        avatars: Map<String, ByteArray>,
        silent: Boolean,
    ): Boolean {
        // Each sender's avatar is decoded once per post, however many messages
        // they sent.
        val icons = mutableMapOf<String, IconCompat?>()
        fun icon(key: String): IconCompat? = icons.getOrPut(key) {
            avatars[key]?.let { png -> decodeAvatar(png)?.let { IconCompat.createWithBitmap(it) } }
        }
        // Read before the caller removes the generic notification and its
        // record, which it does once these are posted.
        val generic = pending.read()
        var alerted = false
        for ((conversationId, messages) in notifications.groupBy { it.conversationId }) {
            val oldestFirst = messages.sortedWith(compareBy({ it.createdAtMillis }, { it.eventId }))
            val newest = oldestFirst.last()
            val tag = conversationTag(conversationId)
            val existing = existingStyle(tag)
            val style = NotificationCompat.MessagingStyle(
                existing?.user ?: Person.Builder().setName(context.getString(R.string.notification_you)).build(),
            )
            // A wake that could not read the channel's name sends none, so
            // keep the one an earlier wake showed. Mentions are in channels and
            // DMs are one to one, whether or not a name arrived.
            style.conversationTitle = newest.conversationTitle ?: existing?.conversationTitle
            style.isGroupConversation = newest.category == WakeCategory.MENTION
            val retained = existing?.messages.orEmpty()
            val shown = retained.mapNotNull { it.extras.getString(EVENT_ID_EXTRA) }.toSet()
            val added = oldestFirst.filter { it.eventId !in shown }.map { message ->
                NotificationCompat.MessagingStyle.Message(message.body, message.createdAtMillis, sender(message))
                    .also { it.extras.putString(EVENT_ID_EXTRA, message.eventId) }
            }
            for (message in withRunIcons(retained + added, ::icon)) style.addMessage(message)
            val quiet = silent || generic?.alertedFor(added.map { it.timestamp }) == true
            if (!quiet) alerted = true
            val tap = PendingIntent.getActivity(
                context,
                0,
                NotificationOpen.intent(context, tag, newest.target),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val notification = NotificationCompat.Builder(context, newest.category.channelId)
                .setSmallIcon(R.drawable.ic_stat_buzz)
                .setStyle(style)
                .setCategory(NotificationCompat.CATEGORY_MESSAGE)
                .setGroup(GROUP_KEY)
                .setWhen(newest.createdAtMillis)
                .setAutoCancel(true)
                .setContentIntent(tap)
                // Only a group's summary alerts, and conversations here have
                // none, so this keeps the notification from alerting.
                .setGroupAlertBehavior(
                    if (quiet) NotificationCompat.GROUP_ALERT_SUMMARY else NotificationCompat.GROUP_ALERT_ALL,
                )
                .build()
            AgeRestriction.unlessRestricted { manager.notify(tag, CONVERSATION_ID, notification) }
        }
        return alerted
    }

    /**
     * The message's sender, keyed by their sender key, else by the title. Its
     * icon is set by [withRunIcons].
     */
    private fun sender(message: WakeNotification): Person =
        Person.Builder().setName(message.title).setKey(message.senderKey ?: message.title).build()

    /**
     * [messages] with one icon on the first message of each run of messages
     * from one sender, the one Android draws for the run, and none on the
     * rest, so an update doesn't parcel an icon per retained message. The
     * icon is the sender's newest: from this post's avatars ([icon], by
     * person key), else the one an earlier post gave them, even on a message
     * the style no longer keeps. An avatar that doesn't decode leaves the
     * letter, since the notification must post. A conversation that began
     * with the sender's letter carries their avatar once one arrives, though
     * SystemUI on Android 17 keeps drawing the letter it drew first.
     */
    private fun withRunIcons(
        messages: List<NotificationCompat.MessagingStyle.Message>,
        icon: (String) -> IconCompat?,
    ): List<NotificationCompat.MessagingStyle.Message> {
        // Runs and icons go by the sender's person key. Icons are collected
        // before trimming, so a run whose first message is dropped keeps its
        // icon, and this post's avatar wins over an earlier one.
        val icons = mutableMapOf<String, IconCompat>()
        for (message in messages) {
            val sender = message.person?.key ?: continue
            message.person?.icon?.let { icons[sender] = it }
        }
        for (sender in messages.mapNotNull { it.person?.key }.toSet()) {
            icon(sender)?.let { icons[sender] = it }
        }
        // Only the newest are kept, as the style itself would.
        val kept = messages.takeLast(NotificationCompat.MessagingStyle.MAXIMUM_RETAINED_MESSAGES)
        return kept.mapIndexed { index, message ->
            val person = message.person ?: return@mapIndexed message
            val first = index == 0 || kept[index - 1].person?.key != person.key
            val runIcon = if (first) person.key?.let(icons::get) else null
            if (runIcon == null && person.icon == null) return@mapIndexed message
            NotificationCompat.MessagingStyle.Message(
                message.text,
                message.timestamp,
                person.toBuilder().setIcon(runIcon).build(),
            ).also { it.extras.putAll(message.extras) }
        }
    }

    /**
     * [silent] posts it without alerting, beside notifications that did.
     * [lost] marks it as standing in for a message no wake can name, so
     * [cancelGeneric] leaves it. Re-posting a marked one keeps the mark.
     *
     * [failedCommunityIds] are the communities the wake could not read, which
     * the notification waits on from now, or null when the wake can't say
     * which it missed. A record that names communities then also stands
     * for some it can't name, until a wake names what it could not read
     * (see [PendingGeneric.unnamed]). One posted while none is showing is
     * a new notification, with a new record, which keeps only what the
     * user dismissed (see [PendingGeneric.afterNewPost]).
     *
     * Its delete intent tells [GenericDismissedReceiver] when the user
     * dismisses it.
     *
     * Returns whether the post alerted, which is also what the record is
     * told (see [PendingGeneric.alertedAtMillis]). It does not when it is
     * [silent], when the user has turned the "Other" channel off or down
     * (see [otherChannelAlerts]), or when nothing was posted.
     */
    fun postGeneric(
        silent: Boolean = false,
        lost: Boolean = false,
        failedCommunityIds: Set<String>? = null,
    ): Boolean {
        val showing = activeGeneric()
        val alerts = !silent && otherChannelAlerts()
        var alerted = false
        val tap = PendingIntent.getActivity(
            context,
            GENERIC_ID,
            context.packageManager.getLaunchIntentForPackage(context.packageName)
                ?: throw IllegalStateException("No launch intent"),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val builder = NotificationCompat.Builder(context, OTHER_CHANNEL)
            .setSmallIcon(R.drawable.ic_stat_buzz)
            .setContentTitle(context.getString(R.string.app_name))
            .setContentText(context.getString(R.string.notification_new_activity))
            .setCategory(NotificationCompat.CATEGORY_MESSAGE)
            .setAutoCancel(true)
            .setContentIntent(tap)
            .setSilent(silent)
            .addExtras(Bundle().apply { putBoolean(LOST_EXTRA, lost || isLost(showing)) })
        AgeRestriction.unlessRestricted {
            // Recorded first: the delete intent names the record's first
            // post time.
            val record = pending.recordFailure(failedCommunityIds, newNotification = showing == null, alerts = alerts)
            builder.setDeleteIntent(GenericDismissedReceiver.deleteIntent(context, record.firstPostedAtMillis))
            genericPostedAtMillis = record.firstPostedAtMillis
            manager.notify(GENERIC_TAG, GENERIC_ID, builder.build())
            alerted = alerts
        }
        return alerted
    }

    /**
     * Whether a post in the "Other" channel alerts: the channel still has
     * the importance it was created with, or more. The user can turn the
     * channel off, where a post shows nothing, or down to silent, where it
     * shows without a sound. A missing channel shows nothing either.
     */
    private fun otherChannelAlerts(): Boolean {
        val importance = manager.getNotificationChannelCompat(OTHER_CHANNEL)?.importance ?: return false
        return importance >= NotificationManagerCompat.IMPORTANCE_DEFAULT
    }

    /**
     * What a wake tells Dart about a generic notification the user
     * dismissed: Dart records the messages it stood for as shown and returns
     * none of them, so they are not posted (see
     * [PendingGeneric.wakeArguments]). Empty when the user dismissed none.
     */
    fun dismissedWakeArguments(): Map<String, Any> = pending.read()?.wakeArguments().orEmpty()

    /**
     * Names the communities the generic notification waits on, for a wake
     * that posted it before it knew which it could not read. Does nothing
     * when the notification was never posted.
     */
    fun genericWaitsOn(failedCommunityIds: Set<String>) {
        if (pending.read() != null) pending.recordFailure(failedCommunityIds)
    }

    /**
     * Leaves the generic notification standing in for a wake that could not
     * read [failedCommunityIds], or null when the wake can't say which
     * communities it missed. A wake that has not posted it
     * ([postedThisWake]) posts it, alerting unless [silent]. One that has
     * names what it waits on.
     *
     * [seenCommunityIds] are the communities the app reported it was on
     * screen and connected to while the wake ran, which the app took over
     * (see [seenInForeground]). The notification does not wait on those.
     * When the app's report removed the one this wake posted, it is posted
     * again, silently, to wait on the rest. When the app took over every
     * community the wake could not read, the wake is treated as having
     * read them all (see [PendingGeneric.standInAfter]).
     *
     * The app takes over no community a dismissal on record covers, so
     * one of those the wake could not read stays waited on, reported or
     * not, and the dismissal goes on covering it. When they are all that
     * is left, nothing is posted for them.
     *
     * None of that is done for a notification the user dismissed. It is
     * not posted again, and its record waits on every community in
     * [failedCommunityIds], reported or not, so the dismissal goes on
     * covering them.
     *
     * Returns whether the wake has the notification posted, and whether
     * this call posted it with an alert.
     */
    fun standIn(
        failedCommunityIds: Set<String>?,
        seenCommunityIds: Set<String>,
        postedThisWake: Boolean,
        silent: Boolean = false,
    ): GenericPost {
        val record = pending.read()
        val decision = PendingGeneric.standInAfter(
            failedCommunityIds,
            seenCommunityIds,
            postedThisWake,
            showing = activeGeneric() != null,
            dismissed = PendingGeneric.userDismissed(record, genericPostedAtMillis),
            covered = PendingGeneric.dismissedAmong(record, seenCommunityIds),
        )
        val alerted = when (decision.step) {
            WakeStandIn.Step.POST -> postGeneric(silent = silent, failedCommunityIds = decision.unread)
            // Posted before the result said what the wake missed.
            WakeStandIn.Step.NAME -> {
                decision.unread?.let { genericWaitsOn(it) }
                false
            }
            // Silent: the wake's first post was its alert. This one is a
            // new notification, and is not recorded as having alerted.
            WakeStandIn.Step.POST_AGAIN -> postGeneric(silent = true, failedCommunityIds = decision.unread)
            // The wake read the rest. What is left unread is what a
            // dismissal covers, which stays on record, and is nothing
            // when no dismissal is.
            WakeStandIn.Step.SETTLE -> return GenericPost(posted = cancelGeneric(decision.unread), alerted = false)
        }
        return GenericPost(posted = true, alerted = alerted)
    }

    /**
     * Removes the generic notification once it has nothing left to wait for,
     * after a wake that could not read [failedCommunityIds], or null when the
     * wake can't say which communities it missed. It stays while a community
     * it waits on is still among them, so a wake that reads only some of its
     * communities does not remove it. Returns whether it still waits.
     *
     * The record of one the user dismissed, which could not say what it
     * waited on, stays too, waiting on the communities this wake could not
     * read (see [PendingGeneric.afterWake]).
     *
     * One that stands in for a lost message stays whatever the wake read.
     */
    fun cancelGeneric(failedCommunityIds: Set<String>? = emptySet()): Boolean {
        if (pending.recordWake(failedCommunityIds) != null) return true
        if (!isLost(activeGeneric())) manager.cancel(GENERIC_TAG, GENERIC_ID)
        return false
    }

    /**
     * The app is on screen and connected to [communityId], where it shows
     * what is unread, so the generic notification no longer waits on that
     * community. Removes the notification once it waits on no other
     * community, and with it one that waits on nothing or stands in for a
     * lost message. Returns whether it still waits.
     *
     * A community a dismissal covers is the exception. The report never
     * ends a dismissal: only a wake that reads the community does, since
     * that wake is the one that withholds the dismissed messages. The
     * record goes on waiting on that community, and a notification posted
     * for it since the dismissal stays until a wake reads the community
     * or the user taps or dismisses it.
     *
     * The app makes this report on every connection and has read nothing
     * from the relay for it, so nothing is recorded as shown here, and
     * nothing of the report is kept for a wake. A later wake notifies for
     * the messages it finds in that community, unless the app received
     * them while it was connected. The time of the report can't say which
     * those are: a message sent before it can reach the relay after it.
     *
     * A dismissal that covers every community is kept too, and there the
     * notification is removed: one posted since that dismissal names no
     * community, so any community takes it over. The record then says
     * that it has been handed over (see
     * [PendingGeneric.afterSeenInForeground]).
     */
    fun seenInForeground(communityId: String): Boolean {
        val record = pending.recordSeenInForeground(communityId)
        if (record != null && !record.dismissedEverywhere) return true
        manager.cancel(GENERIC_TAG, GENERIC_ID)
        return false
    }

    /**
     * Posts the generic notification marked lost, so later wakes leave it,
     * for a wake whose result reports a message it lost track of. Returns
     * whether it is showing, and whether this call posted it with an
     * alert. [failedCommunityIds] is as for [postGeneric].
     *
     * A card this wake already showed ([shownThisWake]) and that is gone is
     * posted again only when the app removed it: the app reported a
     * community while the wake ran ([seenCommunityIds]), which takes over a
     * card that names no community yet, and the user did not dismiss it.
     * The app took it over before the wake knew of the lost message, which
     * no later wake will show. It is posted silently, since the wake's
     * first post was its alert, and waits on [failedCommunityIds] less the
     * communities the app reported, apart from the ones a dismissal on
     * record covers. A card the user cleared stays cleared
     * (see [PendingGeneric.lostStandInAfter]).
     */
    fun keepGeneric(
        shownThisWake: Boolean,
        silent: Boolean,
        failedCommunityIds: Set<String>? = null,
        seenCommunityIds: Set<String> = emptySet(),
    ): GenericPost {
        val record = pending.read()
        val decision = PendingGeneric.lostStandInAfter(
            failedCommunityIds,
            seenCommunityIds,
            postedThisWake = shownThisWake,
            showing = activeGeneric() != null,
            dismissed = PendingGeneric.userDismissed(record, genericPostedAtMillis),
            covered = PendingGeneric.dismissedAmong(record, seenCommunityIds),
        )
        val alerted = when (decision.step) {
            LostStandIn.Step.POST -> postGeneric(silent, lost = true, failedCommunityIds = decision.waiting)
            // A new notification, which is not recorded as having alerted.
            LostStandIn.Step.POST_AGAIN ->
                postGeneric(silent = true, lost = true, failedCommunityIds = decision.waiting)
            LostStandIn.Step.LEAVE -> return GenericPost(posted = false, alerted = false)
        }
        return GenericPost(posted = true, alerted = alerted)
    }

    private fun isLost(generic: StatusBarNotification?): Boolean =
        generic?.notification?.extras?.getBoolean(LOST_EXTRA) == true

    private fun activeGeneric() =
        manager.activeNotifications.firstOrNull { it.tag == GENERIC_TAG && it.id == GENERIC_ID }

    private fun existingStyle(tag: String): NotificationCompat.MessagingStyle? =
        manager.activeNotifications
            .firstOrNull { it.tag == tag && it.id == CONVERSATION_ID }
            ?.notification
            ?.let { NotificationCompat.MessagingStyle.extractMessagingStyleFromNotification(it) }
}
