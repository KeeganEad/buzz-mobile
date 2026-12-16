package xyz.block.buzz.mobile

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.net.Uri

/** A swipe clears only this card, never any of the messages behind it. */
class GenericDismissedReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != ACTION || !intent.hasExtra(GENERATION)) return
        val generation = intent.getLongExtra(GENERATION, 0)
        PendingGenericStore(context).recordDismissal(generation)
        // A result may already have cleared the record. The run still checks
        // its own generation, independently, before accepting this callback.
        PushWake.genericDismissed(generation)
    }

    companion object {
        private const val ACTION = "xyz.block.buzz.mobile.GENERIC_DISMISSED"
        private const val GENERATION = "generation"

        internal fun pendingIntent(context: Context, generation: Long): PendingIntent =
            PendingIntent.getBroadcast(
                context,
                0,
                Intent(context, GenericDismissedReceiver::class.java)
                    .setAction(ACTION)
                    // Extras do not distinguish PendingIntents. Keep an old token immutable
                    // even while a newer card replaces the same notification tag/id.
                    .setData(Uri.fromParts("buzz-generic", generation.toString(), null))
                    .putExtra(GENERATION, generation),
                PendingIntent.FLAG_IMMUTABLE,
            )
    }
}
