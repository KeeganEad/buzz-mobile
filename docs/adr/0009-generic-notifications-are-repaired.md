# Generic notifications are repaired

A [wake signal](../../CONTEXT.md#wake-signal) carries nothing about any event, so a device has to fetch a message from its relay before it can show one. When it can't, it shows a [generic notification](../../CONTEXT.md#generic-notification): "You have a new message." on iOS, "New activity" on Android. Nothing on iOS ever revisited one, and Android revisited it only on a later wake, with a second alert. Both platforms now [repair](../../CONTEXT.md#notification-repair) it at two moments: when a later wake signal gets through to the relay, and when the person opens the app and it connects to that relay. A repair never alerts, because the generic notification already did, and a generic notification the person dismissed is not brought back as messages.

Because a wake signal names no message, a generic notification can't be matched to its own. A repair goes by which community's relay failed and by when.

## iOS: a later push

The notification service extension can only rewrite the push it was handed, and can't suppress it. So a repair gives each generic notification at most one message. Posting every unshown message, as Android does, would leave the pushes still on their way for those messages with nothing to show, and each would become a new generic notification.

The extension marks each generic notification in its `userInfo`, under `buzz_generic`, with when the push arrived, why no message was shown and, when a relay failed, the communities that gave no usable answer. One delivered because the extension ran out of time, or because no community could be asked, waits on every community. One delivered after every community answered with nothing new waits on none, but may still be replaced by a message from any of them: a relay that had not caught up answers without the message and offers it to a later pass. Everything else carries no marker and is left alone: a notification that shows a message, the "Open Buzz to view this message." notification that withholds one on purpose, a generic notification whose message was claimed but had nothing to show, and generic notifications from a version without the marker. The delivered notifications are the only list of what needs repair, so one the person dismissed is simply no longer in it.

Every push now runs one pass, `BuzzGenericNotificationRepair`:

1. It lists the delivered notifications and keeps the marked ones.
2. It asks each community for its newest 10 messages per policy, as before. A community that a marked notification may be replaced from is also asked for up to 50 per policy from the time range those notifications cover.
3. It claims the newest unshown message for the push itself, as before, and keeps that content ready to deliver.
4. It pairs up to five marked notifications, oldest first, each with the oldest message that comes from a community it waits on (any community, for one that waits on none), was created between 75 minutes before and 1 minute after it arrived, and has not been shown or paired already. The 75 minutes are the hour a relay keeps trying to deliver a push plus the 15 minutes of timestamp drift it accepts.
5. It adds each message as a new local notification named `buzz.message.<event id>`, oldest first, with no sound and the passive interruption level. The notification has the sender, text, conversation grouping, tap target and Reply action a first-time one has, and passes the same account, organization-session and age-restriction checks.
6. It removes a generic notification only after the add of its replacement succeeds.
7. It removes a marked notification that got no message once every community it waits on has answered or has been open in the app since the notification arrived. One that waits on none goes with the first pass that reaches a relay, unless an earlier pass paired it with a message, as below. A community is no longer waited on once no push can ask it: it has left the account snapshot, or it has no account, no stored key or no policy there. One whose key can't be read for now, as between a restart and the first unlock, is still waited on.

Pairings are recorded in the extension's cache, under its file lock, before anything is added, and a paired notification is never given a different message. Two pushes handled at once therefore agree, and the push's own claim skips a paired message. A pass that was cut short is finished by the next pass the message is offered to.

Because no push shows a paired message, its generic notification waits on the message's community until then, whatever its marker waits on. It stays while that community's relay fails. It goes without the message once that community answers without it, because the message was deleted or falls outside what the relay returns for that time range, once the community can no longer be asked, or once the app has been open there since the message was sent.

Pairings are kept in each community's store, and a store can't be read while its community's key can't be. A generic notification that no readable store has paired is left as it is while a store it may be paired in can't be read. It is not given another community's message, which could be its second, and it is not removed. That covers every generic notification that may be replaced from that community.

A generic notification also stays as it is when no relay answered, when the cache can't be written, when its message has no text to show, when the account or organization session behind its message has changed, or when the add fails. The pass stops 2 seconds after the push's own content is ready, and running out of time delivers that content.

A repair looks back further than a push does, so it has to tell a message that was shown from one that never was. The cache now keeps shown messages by count (256 per community) rather than for 15 minutes, records the newest message it has dropped, and offers a repair nothing at or before that.

## Opening the app

When the app is in the foreground and its relay session for the active community is connected, it reports `communitySeenInForeground` on the push channel: once per connection, and once per return to the foreground with the connection still open. The platform decides whether the app is really on screen, because a launch in the background, as for a [notification reply](../../CONTEXT.md#notification-reply), starts Flutter in its resumed state. When the platform says it is not, the report is repeated the next time the app is resumed.

On iOS the app records the time for that community in the app group and removes each marked generic notification once, since it arrived, the app has been open and connected to every community in the account snapshot that it waits on. One that waits on nothing goes once any community has been. The app adds no notification: what is unread shows in the app. The extension reads the same record, so it does not replace a generic notification with a message created at or before the app's last visit to its community, and it removes one the app has taken over from.

A report covers only the generic notifications delivered before it. One delivered on iOS while the app is already open and connected stays until the next connection or return to the foreground. Until then a later push can still replace it. On Android a wake does nothing while the app is on screen, so this happens only when a wake that began beforehand posts its generic notification after the app has asked.

On Android the app first asks the platform, with `genericNotificationPending` on the same channel, whether the generic notification or the record it left behind is waiting on that community. When none is, which is the usual case, the app reads nothing and reports nothing. Otherwise it catches up: it runs the wake's resolver for that community alone, recording as shown every message a wake would notify for and notifying for none. Only when that read the community to the end does it report. Android then stops the generic notification waiting on that community and removes it once it waits on no other, including one kept for a message a wake lost track of. The catch-up serves the hand-off only; it does not make up for a wake that was never delivered.

The app asks, and catches up, on each connection and return to the foreground until the answer is no. For a record that names its communities that takes one catch-up that reads the community to the end, or one wake that reads it. A dismissal that covers every community, described below, is not ended by a visit to one community, and no wake ends it while wakes are ignored, as they are with notifications turned off. So for the dismissed notification itself the answer is no, from the moment it is dismissed. Nothing is showing for the app to remove, and the catch-up is not needed to keep the dismissed messages from being posted: every wake is told of the dismissal and withholds them whenever it reads them.

The answer for such a dismissal is yes only when a generic notification has been posted since, one that names no community either. The saved record says so, by a first post time later than the dismissed notification's, and not by whether a notification is showing: a tap opens the app and removes the notification before the app can ask. The app then catches up and reports once. The report removes the notification if it is still showing and sets the record's first post time back to the dismissed notification's, so the next answer is no. Dismissing the newer notification ends it the same way, since the dismissal then reaches its first post. Either way the record is kept and every wake is still told of the dismissal.

## Android: a later wake

A wake already posts every unshown message it finds ([ADR 0006](0006-android-notifications-run-app-dart-code.md)), so a later wake already showed what a failed one missed. Three things change, all resting on a record of the generic notification saved in the app's preferences: when it was first posted, which communities the wake could not read, and the first post time of the newest one the person dismissed.

- **It stays while a community it waits on still can't be read.** A wake that posts messages from another community no longer removes it. A wake's own notification, posted at 2 seconds, adds nothing to what is waited on, so that wake's messages still replace it when the community that failed is one nothing was waiting on before.
- **Messages it alerted for are posted silently.** While it is on record, a conversation whose new messages were all created at or before its first post time is posted without alerting. One that adds a later message alerts, so the push that triggered the wake still alerts for its own message. When that message is in a community the wake could not read, so that nothing it posted alerts, the wake posts the generic notification again, with an alert, and it waits on the communities that wake could not read. A wake that could not read every community therefore always alerts for something.
- **Dismissing it cancels its messages.** Its delete intent records the dismissal. Each later wake then records as shown, and does not post, the messages created at or before its first post time in the communities it waited on, or in every community when it could not say which. The record outlives the notification until a wake reads those communities or the app has been open and connected to them. When it could not say which, the record lasts until a wake has read every community: a wake that reads only some leaves it covering the ones it could not read, and opening the app in one community does not end it. No dismissal is forgotten with age. A wake reads a community it has shown a message from starting at that message, however old, so a wake that came after the record was gone would post the messages the dismissal covered. The open app does not catch up for a dismissal that covers every community, only for a notification posted since, as described under opening the app.

## Not yet verified on a device

The iOS repair on a later push relies on notification service extension behaviour that Apple's documentation does not settle, and it has not been run on a device. The behaviours are:

- **An extension may list the app's delivered notifications and add local ones** (`getDeliveredNotifications` and `add`). Everything else in the pass depends on this.
- **The delivered list comes back to an extension promptly.** A pass waits 1 second for it and then resolves its push without repairing.
- **A delivered push keeps the same request identifier each time it is listed.** The pairing record names a generic notification by it.
- **Adding a local notification under an identifier one already has replaces it**, so a message posted by two passes shows once. The app relies on this for its own notifications. The pass does not rely on replacing a delivered push by adding under its identifier.
- **A removal requested shortly before the extension hands its content back still happens.** A pass reads the delivered list again, up to ten times 0.1 seconds apart, until the removals show.
- **A local notification added by the extension can carry Communication Notification styling**, though only the app has that entitlement. An add that fails is tried once more with ordinary styling, and that second try passes the same checks as the first: the pass has not ended, and the message's account and organization session still stand.
- **A replacement shows the time it was added, and notifications keep the order they were added in.** Replacements are added oldest first, before the push is handed back.

The same test should measure two delays the pass adds to a push's own notification. Both are bounded:

- **Every push waits for the delivered list before it asks any relay**, whether or not a generic notification is showing. The wait is however long the list takes, and 1 second when it never comes back.
- **While a marked generic notification is showing, the push's own notification is held until the pass ends.** Its content is ready first, and is delivered when the repair finishes or 2 seconds later, whichever comes first.

`BuzzGenericRepairPlatform` holds one constant for each of these except the identifier, so a device test changes one line. If an extension can't list or add, setting `serviceExtensionRepairs` to false returns it to resolving each push as it did before, with neither delay, and iOS generic notifications are then repaired only by opening the app. The foreground hand-off runs in the app, which already lists and removes delivered notifications, and depends on none of this.

## Considered options

- **A message reference or collapse identifier in the push.** Rejected: it breaks the rule that a wake signal carries nothing about any event, and it is a protocol change rather than a mobile one.
- **Updating the generic notification in place under its own identifier.** Rejected: it depends on a delivered push being replaceable that way, which is undocumented. Naming replacements after their message also makes posting one twice harmless.
- **A separate list of pending repairs on iOS.** Rejected: iOS tells the app nothing when a notification is dismissed, so the list would bring dismissed ones back, and it would need its own cleanup. Android has a delete intent, and needs its record to outlive the notification, so it keeps one.
- **Posting every unshown message on iOS, as Android does.** Rejected for the reason above: later pushes would find nothing to show.
- **Replacing generic notifications when the app opens, instead of removing them.** Rejected: it posts notifications for conversations the person is looking at, and nothing removes a notification once its message is read.
- **Removing them as soon as the app opens.** Rejected: with the relay still out of reach the app shows nothing new, and the only sign of the missed message would be gone.
- **Checking read state before repairing.** Rejected: read state is an encrypted relay record handled only in Dart, and porting it to the extension is out of proportion.

## Consequences

A pairing is a guess by community and time, so a generic notification can be replaced by a message other than the one its push was sent for. On iOS a replacement is expected to show the time of the repair, not of the message.

Several rules compare a sender's timestamp with the device's clock: the app's last visit on iOS, and the first post time on Android for both the silent post and the dismissal. A sender whose clock is behind can have a message sent just afterwards treated as seen, alerted for or dismissed.

Some generic notifications are still not repaired:

- On iOS, one whose message was claimed but could not be shown, because it had no text or its account or organization session changed while it was prepared. It carries no marker, and that message is not offered again.
- On iOS, any beyond five per push, which wait for the next push, and any the 2 seconds don't reach.
- One for a community other than the active one, when the app is opened. It waits for a push or a switch to that community.
- Any, while its relay is reachable again but no further push arrives and the app stays closed. A delayed retry in the background is left to a later change.

When the iOS extension runs out of time after claiming a message, the notification it delivers still carries the marker for running out of time, so it is repaired like any other. The claimed message is not offered again: a later pass replaces the notification with a different message from its time range, or removes it once every community it waits on has answered.

On iOS a generic notification that waits on no community, and that no pass has paired with a message, is removed by the first pass that reaches any relay, so a message its relay was late with is lost if that relay is the one the pass could not reach. A community whose key the app is rewriting when a push arrives reads as having none. It is not waited on by that pass, and a pairing recorded for it is not seen by that pass, which can remove the generic notification or give it another community's message.

Opening the app does not read the pairings. On iOS a generic notification that waits on no community goes once the app has been open and connected to any community. If a pass had paired it with a message from another community and was cut short before adding it, no notification shows that message: its generic notification is gone, and no push shows a paired message.

While one community's key can't be read and another's relay answers, the generic notifications that may be replaced from the first are not repaired, though the second may hold their message. They are repaired once the key can be read or is found to be missing.

On iOS a generic notification dismissed between the pass listing it and adding its replacement still gets the replacement. A pass also reads the record of the app's visits once, before it pairs anything. When the app is opened and connects after that, its hand-off can remove a generic notification just before the pass adds the replacement, which then appears although the app has taken over. The gap is at most the pass's 2 seconds, and the replacement is silent. On Android a dismissal covers only messages up to the notification's first post, not those a re-post of it alerted for, and does not stop a wake that is already running. A dismissal that covers every community stays in the app's saved record until a wake has read every community, which with notifications turned off is until they are turned on again. In that time it withholds only messages created by the dismissed notification's first post, as a dismissal that names its communities does. Once such a notification is dismissed the app does not catch up for it, so opening the app does not record the messages it covers as shown. They stay unrecorded until a wake reads them, and that wake withholds them, so none is posted. The messages a re-post of it alerted for, which the dismissal does not cover, get no catch-up either: a later wake posts those the open app did not receive live, though the person may have read them there. When the app takes over from a newer notification under such a dismissal, the record's first post time goes back to the dismissed one's. Messages the newer notification alerted for in other communities then alert when a wake reads them, as they do after the hand-off of a generic notification that was not dismissed, which clears its record.
