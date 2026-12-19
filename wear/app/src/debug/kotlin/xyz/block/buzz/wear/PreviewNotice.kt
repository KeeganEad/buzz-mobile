package xyz.block.buzz.wear

import android.app.*
import android.content.*
import android.graphics.*
import android.graphics.drawable.Icon

class PreviewNotice : BroadcastReceiver() {
    override fun onReceive(c: Context, i: Intent) {
        val manager = c.getSystemService(NotificationManager::class.java)
        if (i.getBooleanExtra("clear",false)) { manager.cancel(912); return }
        val channel = if (i.getBooleanExtra("quiet", false))
            NotificationChannel("sample-tray-v2", "Sample messages", NotificationManager.IMPORTANCE_LOW)
        else NotificationChannel("sample-incoming", "Incoming sample", NotificationManager.IMPORTANCE_HIGH)
        channel.setShowBadge(true)
        manager.createNotificationChannel(channel)
        fun person(name: String, file: String): Person {
            val image = c.assets.open("NoticePosters/w-$file.png").use {
                BitmapFactory.decodeStream(it, null, BitmapFactory.Options().apply { inSampleSize = 1 })!!
            }
            return Person.Builder().setName(name).setKey("poster-$name").setIcon(Icon.createWithBitmap(image)).build()
        }
        val fin = person("Fin", "pollies-10")
        val terp = person("Terp", "fuzzies-3")
        val now = System.currentTimeMillis()
        val group = i.getBooleanExtra("group", true)
        val solo = group && i.getBooleanExtra("solo", false)
        val label = if (solo) "Reply to ${terp.name}" else "Reply"
        val style = Notification.MessagingStyle(Person.Builder().setName("You").build()).setGroupConversation(group)
        if (group) style.setConversationTitle("Fin and Terp").addMessage("Ready for a walk?", now-10000, fin)
        style.addMessage("Meet at the park?", now, terp)
        val open = PendingIntent.getActivity(c, 912,
            Intent(c, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val result = PendingIntent.getBroadcast(c, 913,
            Intent(c, PreviewReply::class.java).putExtra("target", if (solo) terp.key else null).setAction("xyz.block.buzz.wear.SAMPLE_REPLY"),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE)
        val reply = Notification.Action.Builder(Icon.createWithResource(c, android.R.drawable.ic_menu_send), label, result)
            .addRemoteInput(RemoteInput.Builder("reply").setLabel(label).setAllowFreeFormInput(true).build())
            .setSemanticAction(Notification.Action.SEMANTIC_ACTION_REPLY)
            .setAllowGeneratedReplies(true).build()
        val n = Notification.Builder(c,channel.id).setStyle(style).setSmallIcon(R.drawable.ic_stat_buzz)
            .addAction(reply).setContentIntent(open)
            .setColor(Color.WHITE).setLargeIcon(terp.icon).setNumber(if(group) 2 else 1).setBadgeIconType(Notification.BADGE_ICON_SMALL)
            .setCategory(Notification.CATEGORY_MESSAGE).setLocalOnly(true).setTimeoutAfter(3600000).build()
        manager.notify(912,n)
    }
}

// Local notification history only. Never publish test input to the relay.
class PreviewReply : BroadcastReceiver() {
    override fun onReceive(c: Context, i: Intent) {
        val text = RemoteInput.getResultsFromIntent(i)?.getCharSequence("reply") ?: return
        if (text.isBlank()) return
        val manager = c.getSystemService(NotificationManager::class.java)
        val original = manager.activeNotifications.firstOrNull { it.id == 912 }?.notification ?: return
        val builder = Notification.Builder.recoverBuilder(c, original)
        val style = builder.style as? Notification.MessagingStyle ?: return
        val body = if (i.getStringExtra("target") == "poster-Terp") "@Terp $text" else text
        style.addMessage(body, System.currentTimeMillis(), null as Person?)
        manager.notify(912, builder.setStyle(style).setOnlyAlertOnce(true).build())
    }
}
