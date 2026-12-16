# Generic notifications are repaired

A [wake signal](../../CONTEXT.md#wake-signal) carries nothing about any event, so a device has to fetch a message from its relay before it can show one. When it can't, it shows a [generic notification](../../CONTEXT.md#generic-notification): "You have a new message." on iOS, "New activity" on Android. On iOS nothing ever revisited one: it stayed, although the app had since shown the message, until the person tapped or dismissed it. iOS now [repairs](../../CONTEXT.md#notification-repair) it when the person opens the app and the app connects to the relay the notification was waiting on. Android's generic notification is described in [ADR 0006](0006-android-notifications-run-app-dart-code.md) and is not changed here.

Because a wake signal names no message, a generic notification can't be matched to its own. A repair goes by which community's relay failed and by when.

## iOS: what a generic notification waits on

The notification service extension marks each generic notification in its `userInfo`, under `buzz_generic`, with when the push arrived, why no message was shown and the communities that gave no usable answer: those whose relay failed, and those whose key could not be read while other communities were asked or by the time their answer came to be used. One delivered because the extension ran out of time, or because no community could be asked, waits on every community. One delivered after every community answered with nothing new has no community left to answer, but its message may still be in any of them: a relay that had not caught up answers without it, and the extension asks each community only for its newest messages. Everything else carries no marker and is left alone: a notification that shows a message, the "Open Buzz to view this message." notification that withholds one on purpose, a generic notification whose message was claimed but had nothing to show, and generic notifications from a version without the marker. The delivered notifications are the only list of what needs repair, so one the person dismissed is simply no longer in it.

## Opening the app

When the app is in the foreground and its relay session for the active community is connected, it reports `communitySeenInForeground` on the push channel: once per connection, and once per return to the foreground with the connection still open. The platform decides whether the app is really on screen, because a launch in the background, as for a [notification reply](../../CONTEXT.md#notification-reply), starts Flutter in its resumed state. When the platform says it is not, the report is repeated the next time the app is resumed. Only iOS handles the report, so only iOS is sent it.

On iOS the app records the time for that community in the app group and removes each marked generic notification once, since its push arrived, the app has been open and connected to every community in the account snapshot that it waits on. One that names the communities that failed waits only on those, not on every community. It can go before a message in a community that answered has been shown in the app. One that names none waits on every community in the snapshot, including one delivered after every community answered with nothing new: a visit to one community says nothing about a message in another. A community that has left the snapshot no longer counts, and one whose communities have all left goes once the app has been open in any community. While the snapshot can't be read nothing is removed. The app adds no notification: what is unread shows in the app.

A report covers only generic notifications whose push arrived before it. Both times are kept in whole seconds, so a report covers a notification only when it is made in a later second than the one the push arrived in: one made in the same second can't be told from one made just before the push. A visit after the push arrived but before the notification was put on screen counts, so the next report can remove that notification although it appeared after the visit. The push arrives after its message was sent, so an app opened after the push arrived was opened after the message existed, and the notification is already out of date. A notification whose push arrived after a report, or in the same second, stays until a later report covers it.

## Considered options

- **Replacing generic notifications when the app opens, instead of removing them.** Rejected: it posts notifications for conversations the person is looking at, and nothing removes a notification once its message is read.
- **Removing them as soon as the app opens.** Rejected: with the relay still out of reach the app shows nothing new, and the only sign of the missed message would be gone.

## Consequences

These limits are intentional: a generic notification names no sender and no text, so once the app has been opened and connected to the communities it waits on, it has done its job. Keeping it visible until the app is known to have shown the message is not an aim.

The report is made when the relay accepts the connection, and not once the app has loaded what is unread there: the generic notification goes although the app may still be loading.

Some generic notifications are still not repaired:

- One for a community other than the active one, when the app is opened. It waits for a switch to that community. One that names no community, because it never learned which relay failed or because every relay answered with nothing new, goes only once the app has been open and connected to each community in the account snapshot since it arrived. A person who does not visit every community leaves it until they tap or dismiss it.
- Any, while the app stays closed. Nothing replaces a generic notification with the message it stood for.
