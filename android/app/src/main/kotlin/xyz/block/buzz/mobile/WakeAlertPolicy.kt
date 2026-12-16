package xyz.block.buzz.mobile

import androidx.core.app.NotificationManagerCompat

/** A post counts as an alert only when its channel can make sound or vibrate. */
internal object WakeAlertPolicy {
    fun canAlert(
        notificationsEnabled: Boolean,
        importance: Int,
        hasSound: Boolean,
        vibrates: Boolean,
        interruptionsAllowed: Boolean,
    ): Boolean = notificationsEnabled &&
        importance >= NotificationManagerCompat.IMPORTANCE_DEFAULT &&
        (hasSound || vibrates) && interruptionsAllowed
}

/** Alert state belongs to one wake, never to the saved generic record. */
internal class WakeGenericState {
    var shown: Boolean = false
        private set
    var alerted: Boolean = false
        private set

    fun posted(alerted: Boolean) {
        shown = true
        this.alerted = this.alerted || alerted
    }

    fun removed() {
        shown = false
        alerted = false
    }
}
