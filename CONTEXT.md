# Buzz domain language

Shared terminology for Buzz product behavior. This glossary currently covers mobile [push suppression](#push-suppression), the [notification body](#notification-body), the [notification reply](#notification-reply), [mobile builds](#mobile-builds), [build-time extensions](#build-time-extension), [diagnostic reporting](#diagnostic-reporting), [sharing](#sharing), [quick send](#quick-send) and the [open-channel directory](#open-channel-directory); it is not a complete model of Buzz.

## Notifications

### Mobile push notification

A notification directed to a user's mobile installation through the platform's push service.

### Wake signal

The fixed push a [push gateway](#push-gateway) sends to an installation, telling it to fetch new events from its relays. It carries nothing about any event.

_Avoid_: Silent push, content push

### Push gateway

The service that holds one mobile app's platform push credentials (an [internal build](#internal-build), the [public build](#public-build) or a fork's app) and sends [wake signals](#wake-signal) to that app's installations on every platform. See [ADR 0004](https://github.com/block/buzz/blob/main/docs/adr/0004-push-gateway-hides-device-platform.md).

_Avoid_: Push server, APNs gateway

### Notification body

The text a [mobile push notification](#mobile-push-notification) shows for a message: the message's text with its Markdown syntax removed, cut only where the platform would cut it. See [ADR 0002](docs/adr/0002-notification-message-text.md).

### Notification reply

A reply the user types into a [mobile push notification](#mobile-push-notification) for a message and sends without opening the app. It goes in a subthread under that message and mentions its sender. See [ADR 0004](docs/adr/0004-notification-reply.md).

### Push suppression

Withholding an otherwise eligible [mobile push notification](#mobile-push-notification) based on [desktop activity](#desktop-activity) and a working connection to the relevant community. It does not depend on whether desktop alerts can be shown.

_Avoid_: Read receipt, mark as read, mute

### Desktop activity

User interaction with the computer running Buzz, including interaction with another application. It is the interaction itself, not a state that lasts afterward, and does not imply that a particular Buzz message was displayed or read.

_Avoid_: Message visibility, read activity

### In-app activity

User interaction inside Buzz. Recent in-app activity remains evidence of [desktop activity](#desktop-activity) after Buzz loses focus; current window focus is a separate condition.

### Desktop inactivity

The state reached when the duration specified in the spec has elapsed since the last observed [desktop activity](#desktop-activity).

### Additional notification delay

A waiting period after [desktop inactivity](#desktop-inactivity) begins before [mobile push notifications](#mobile-push-notification) resume. This is distinct from the inactivity threshold itself.

### Suppressed message

A message whose otherwise eligible [mobile push notification](#mobile-push-notification) was withheld. The term refers to its notification, not withholding the message itself, and says nothing about whether the message has been read.

### Suppression activity signal

Information communicated for deciding whether [desktop activity](#desktop-activity) warrants [push suppression](#push-suppression). It is distinct from [visible presence](#visible-presence) and is not a read receipt.

### Visible presence

The availability status shown to other members, such as online, away, or offline. A chosen visible presence status does not necessarily reflect actual [desktop activity](#desktop-activity).

### Suppression renewal

A [suppression activity signal](#suppression-activity-signal) that extends how long [push suppression](#push-suppression) applies based on activity on one desktop.

### Inactivity cutoff

The time of the last observed [desktop activity](#desktop-activity) plus the duration specified in the spec, when [desktop inactivity](#desktop-inactivity) begins. New desktop activity moves this cutoff forward.

## Mobile builds

### Internal build

A mobile app an organization distributes only to its own members, for example through device management. It uses only that organization's Builderlab and reaches only that organization's community.

_Avoid_: Dogfood build, enterprise build, org build

### Public build

The mobile app distributed through the App Store and TestFlight. It uses only the public Builderlab and cannot reach any organization's community.

_Avoid_: App Store build, external build

### Diagnostic reporting

Sending crash, error and performance data from a mobile installation to a [reporting destination](#reporting-destination). It exists to diagnose faults: it is not a record of how people use the app (beyond the SDK's session records, which say when each session started, how long it lasted from start to end, how it ended and how many errors it had), and it never includes what they write, except a value some code interpolates into a programmer error's message, which the filter can't always recognize. See [ADR 0007](docs/adr/0007-diagnostic-reporting-follows-the-destination.md).

_Avoid_: Telemetry, analytics, tracking, observability

### Reporting destination

Where a mobile build's [diagnostic reporting](#diagnostic-reporting) is sent, chosen at build time by whoever distributes the build. A build with no reporting destination reports nothing.

_Avoid_: DSN, Sentry project

### Build-time extension

A Dart package compiled into a mobile build that adds top-level destinations to the app through the extension API. Which extensions a build includes is chosen at build time by whoever distributes it; this repository's builds include none. See [ADR 0009](docs/adr/0009-build-time-extensions.md).

_Avoid_: Plugin, add-on, mini-app

## Sharing

### Share

Bringing content such as a screenshot, screen recording, URL or text from another app into a Buzz conversation through the system share sheet. A share ends in that conversation's composer, where the person adds their own text and sends it. Copying a message from one Buzz conversation to another is a [Forward](#forward), not a share.

_Avoid_: Post

### Forward

Copying a message from one conversation into another, from the message's long-press menu. A forward is one ordinary message in the destination, written by the person forwarding: their optional note, then a plain quoted copy of the original with its author and time. It also carries a hidden snapshot of the original, in a `buzz:forward` tag, so a client that knows forwards can show it as one and every other client shows the quote. The destination is any conversation the person can write in, a DM with picked people (one to eight), or a new Solo chat with the [Bestie](#bestie). Forwards are written the same way as on desktop, so each client reads the other's.

A forward is a copy. Edits and deletes of the original don't reach it, and it keeps no link back that the destination's readers can follow. When the original is private to people who aren't in the destination, the sheet says the destination's readers will be able to read it.

_Avoid_: Share, repost, resend

### Send to sheet

The sheet a [Forward](#forward) opens: a list of recent conversations with New Solo chat and the Bestie pinned first, a search that also finds people and agents, then a note step with the composer. It talks to the app only through a picker data source and a sender, so another host, such as a share extension, can reuse it.

_Avoid_: Forward picker, share sheet

### Share target

A conversation offered among the share sheet's suggested destinations: an existing channel or DM, or a new Solo chat. Share targets are learned from top-level messages a person sends in a conversation; thread replies and incoming messages never count.

_Avoid_: Recipient, contact, suggestion

## Agents and conversations

### Bestie

The one agent a person has chosen as their default in a community. A community has at most one Bestie per person.

_Avoid_: Default agent, main agent, assistant

### Quick send

Sending a message to Buzz from outside the app (Siri, Shortcuts, the Action button) without opening Buzz. A quick send to the [Bestie](#bestie) posts the message in the person's DM with the Bestie.

_Avoid_: Siri message, dictation, background send

## Channels

### Open-channel directory

The open, listed channels of a community that a person can find and preview without being a member. Private channels, DMs and unlisted channels are never in it. A client's saved copy is the set it last saw, so a channel that has since turned private, unlisted or deleted can linger in it until the next full read.

_Avoid_: Channel list, public channels, discovery
