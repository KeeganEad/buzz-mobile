# Generic notifications are repaired

A [wake signal](../../CONTEXT.md#wake-signal) carries nothing about any event, so a device has to fetch a message from its relay before it can show one. When it can't, it shows a [generic notification](../../CONTEXT.md#generic-notification): "You have a new message." on iOS, "New activity" on Android. On iOS nothing ever revisited one: it stayed, although the app had since shown the message, until the person tapped or dismissed it. iOS now [repairs](../../CONTEXT.md#notification-repair) it when the person opens the app and the app connects to the relay the notification was waiting on. On Android a later wake already posts what a failed one missed ([ADR 0006](0006-android-notifications-run-app-dart-code.md)), but it removed the generic notification whenever it posted a message, whichever community that message was in. Android now keeps it until a wake has read the communities it was waiting on. Within one wake, messages replace its own generic notification silently only if that notification could alert.

Because a wake signal names no message, a generic notification can't be matched to its own. A repair goes by which community's relay failed and by when.

## iOS: what a generic notification waits on

The notification service extension marks each generic notification in its `userInfo`, under `buzz_generic`, with when the push arrived, why no message was shown and the communities that gave no usable answer: those whose relay failed, and those whose key could not be read while other communities were asked or by the time their answer came to be used. One delivered because the extension ran out of time, or because no community could be asked, waits on every community. One delivered after every community answered with nothing new has no community left to answer, but its message may still be in any of them: a relay that had not caught up answers without it, and the extension asks each community only for its newest messages. Everything else carries no marker and is left alone: a notification that shows a message, the "Open Buzz to view this message." notification that withholds one on purpose, a generic notification whose message was claimed but had nothing to show, and generic notifications from a version without the marker. The delivered notifications are the only list of what needs repair, so one the person dismissed is simply no longer in it.

## Opening the app

When the app is in the foreground and its relay session for the active community is connected, it reports `communitySeenInForeground` on the push channel: once per connection, and once per return to the foreground with the connection still open. The platform decides whether the app is really on screen, because a launch in the background, as for a [notification reply](../../CONTEXT.md#notification-reply), starts Flutter in its resumed state. When the platform says it is not, the report is repeated the next time the app is resumed. Only iOS handles the report, so only iOS is sent it.

On iOS the app records the time for that community in the app group and removes each marked generic notification once, since its push arrived, the app has been open and connected to every community in the account snapshot that it waits on. One that names the communities that failed waits only on those, not on every community. It can go before a message in a community that answered has been shown in the app. One that names none waits on every community in the snapshot, including one delivered after every community answered with nothing new: a visit to one community says nothing about a message in another. A community that has left the snapshot no longer counts, and one whose communities have all left goes once the app has been open in any community. While the snapshot can't be read nothing is removed. The app adds no notification: what is unread shows in the app.

A report covers only generic notifications whose push arrived before it. Both times are kept in whole seconds, so a report covers a notification only when it is made in a later second than the one the push arrived in: one made in the same second can't be told from one made just before the push. A visit after the push arrived but before the notification was put on screen counts, so the next report can remove that notification although it appeared after the visit. The push arrives after its message was sent, so an app opened after the push arrived was opened after the message existed, and the notification is already out of date. A notification whose push arrived after a report, or in the same second, stays until a later report covers it.

## Android: a later wake

A wake already posts every unshown message it finds ([ADR 0006](0006-android-notifications-run-app-dart-code.md)), so a later wake already shows what a failed one missed. The app saves a record of the generic notification in its preferences: when it was first posted and which communities the wake could not read. A wake that can't name every community it missed names none: one that failed before it looked anywhere, and one that ended without looking for a push that arrived while it ran, whatever its last pass could not read. A notification posted for such a wake when nothing was on record waits on no community, so it goes with the first wake that reads any community, though a relay may still be out of reach. When the record already names communities, it keeps them.

- **It stays while a community it waits on still can't be read.** A wake that posts messages from another community no longer removes it. A wake that finds nothing and could not read every community leaves it, as before, waiting from then on the communities that wake could not read. A wake's own notification, posted at 2 seconds, adds nothing to what is waited on, so that wake's messages still replace it when the community that failed is one nothing was waiting on before.
- **Only the same wake's generic alert silences its messages.** A slow wake's messages replace its own 2-second notification silently only when that post could alert. A silent post, a disabled or low-importance "Other" category, or one with neither sound nor vibration silences nothing. Do Not Disturb conservatively counts as no alert, even for a bypass channel. Device volume and ringer state are not checked. A later wake's messages always try to alert on their own channels, regardless of any earlier generic notification or the messages' timestamps. No alert time is saved. When keeping a generic notification for a lost message, a conversation counts as having alerted only if its channel could alert too.

The record belongs to one notification. One posted while none is showing starts a new record, so a generic notification the person cleared or opened the app from leaves nothing for the next to wait on.

## Considered options

- **Saving when the generic notification alerted to silence older messages in later wakes.** Rejected: the phone's alert time and the sender's `created_at` do not establish which message an alert covered. A new message can look old when sent later in the same second, from a clock that is behind, or offline and delivered late. Silencing it is worse than alerting again. This needs a relay-supplied arrival time, which is not available.

- **Replacing generic notifications when the app opens, instead of removing them.** Rejected: it posts notifications for conversations the person is looking at, and nothing removes a notification once its message is read.
- **Removing them as soon as the app opens.** Rejected: with the relay still out of reach the app shows nothing new, and the only sign of the missed message would be gone.

## Consequences

On iOS, these limits are intentional: a generic notification names no sender and no text, so once the app has been opened and connected to the communities it waits on, it has done its job. Keeping it visible until the app is known to have shown the message is not an aim.

The report is made when the relay accepts the connection, and not once the app has loaded what is unread there: the generic notification goes although the app may still be loading.

On Android, a later wake may alert again for messages an earlier generic notification stood for. This avoids silencing new messages based on an uncertain timestamp comparison.

Some generic notifications are still not repaired:

- On iOS, one for a community other than the active one, when the app is opened. It waits for a switch to that community. One that names no community, because it never learned which relay failed or because every relay answered with nothing new, goes only once the app has been open and connected to each community in the account snapshot since it arrived. A person who does not visit every community leaves it until they tap or dismiss it.
- On iOS, any, while the app stays closed. Nothing replaces a generic notification with the message it stood for.
- On Android, any, when the app is opened. One that waits on a community stays, although the app may have shown everything there, until a wake reads that community or the person taps or dismisses it.
