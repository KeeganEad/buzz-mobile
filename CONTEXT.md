# Buzz domain language

Shared terminology for Buzz product behavior. This glossary starts with the everyday nouns for [communities](#communities) and [conversations](#conversations). Beyond those it covers the [notification body](#notification-body), the [notification reply](#notification-reply), [mobile builds](#mobile-builds), [build-time extensions](#build-time-extension), [diagnostic reporting](#diagnostic-reporting), [sharing](#sharing), [quick send](#quick-send) and the [open-channel directory](#open-channel-directory); it is not a complete model of Buzz. [Push suppression](#push-suppression) terms are defined in block/buzz.

## Communities

### Community

A group of people and [agents](#agent) with its own members and [conversations](#conversation), hosted by a [relay](#relay). A person can belong to several communities at once.

_Avoid_: Workspace, server

### Relay

The server that hosts a [community](#community). It stores the community's messages, decides who may read and send them, and delivers them to each member's apps.

_Avoid_: Server, backend

### Builderlab

A service that gives people accounts and hosts [communities](#community) for them. A person signs in to their Builderlab account to create or join its communities. A mobile build uses at most one Builderlab; see [ADR 0001](docs/adr/0001-internal-and-public-mobile-builds.md).

### Installation

One installed copy of the mobile app on one device. A person with the app on a phone and a tablet has two installations.

_Avoid_: Device

## Conversations

### Conversation

A place in a [community](#community) where its members exchange messages: a [channel](#channel), a [DM](#direct-message) or a [Solo chat](#solo-chat).

### Direct message

A [conversation](#conversation) among up to nine people, with no name of its own. Each member sees it named for the other people in it, or for its [agents](#agent) when no other person is in it, as in a DM with a [Bestie](#bestie). DM for short.

### Solo chat

A [conversation](#conversation) that a person starts in order to work with [agents](#agent). It is private until its owner gives others access, and its messages take no [thread](#thread) replies. Chat for short.

### Thread

A message posted at the top level of a [channel](#channel) or [DM](#direct-message), together with the replies under it.

### Subthread

A reply in a [thread](#thread), together with the replies under it. It exists as soon as the reply does, before anyone has replied to it.

_Avoid_: Sub-thread, nested thread

### Composer

The part of a [conversation](#conversation) or [thread](#thread) where a person writes a message, adds attachments and [mentions](#mention), and sends it.

_Avoid_: Message box, text box, input box

### Draft

What a person has put in a [composer](#composer) and not yet sent. Each conversation and each thread has its own draft, saved on the device so that it survives leaving the page and restarting the app.

### Mention

A reference to a person or [agent](#agent) that a message carries, which notifies them if they are in the [conversation](#conversation) or the mention adds them to it. A person writes one with `@`, and the app adds one itself to a [notification reply](#notification-reply).

_Avoid_: Tag

### Unread

The state of a [conversation](#conversation) or [thread](#thread) that holds something the person has yet to read: a message that counts toward their unread state, or their own mark as unread. Not every message counts: a reply in someone else's thread that the person does not follow can leave the conversation read. A person's read state synchronizes across their devices.

## Notifications

### Mobile push notification

A notification directed to a user's mobile [installation](#installation) through the platform's push service.

### Wake signal

The fixed push a [push gateway](#push-gateway) sends to an [installation](#installation), telling it to fetch new events from its [relays](#relay). It carries nothing about any event.

_Avoid_: Silent push, content push

### Push gateway

The service that holds one mobile app's platform push credentials (an [internal build](#internal-build), the [public build](#public-build) or a fork's app) and sends [wake signals](#wake-signal) to that app's [installations](#installation) on every platform. See [ADR 0004](https://github.com/block/buzz/blob/main/docs/adr/0004-push-gateway-hides-device-platform.md).

_Avoid_: Push server, APNs gateway

### Notification body

The text a [mobile push notification](#mobile-push-notification) shows for a message: the message's text with its Markdown syntax removed, cut only where the platform would cut it. See [ADR 0002](docs/adr/0002-notification-message-text.md).

### Notification reply

A reply the user types into a [mobile push notification](#mobile-push-notification) for a message and sends without opening the app. It goes in a [subthread](#subthread) under that message and [mentions](#mention) its sender. In a [Solo chat](#solo-chat) it goes at the top level. See [ADR 0004](docs/adr/0004-notification-reply.md).

### Push suppression

Defined in [block/buzz's glossary](https://github.com/block/buzz/blob/main/CONTEXT.md#push-suppression), along with the other terms that only the [mobile push suppression spec](https://github.com/block/buzz/blob/main/docs/mobile-push-suppression.md) uses. The spec and its terms live there, so they are not repeated here.

## Mobile builds

### Internal build

A mobile app an organization distributes only to its own members, for example through device management. It uses only that organization's [Builderlab](#builderlab) and reaches only that organization's [community](#community).

_Avoid_: Dogfood build, enterprise build, org build

### Public build

The mobile app distributed through the App Store and TestFlight. It uses only the public [Builderlab](#builderlab) and cannot reach any organization's [community](#community).

_Avoid_: App Store build, external build

### Diagnostic reporting

Sending crash, error and performance data from a mobile [installation](#installation) to a [reporting destination](#reporting-destination). It exists to diagnose faults: it is not a record of how people use the app (beyond the SDK's session records, which say when each session started, how long it lasted from start to end, how it ended and how many errors it had), and it never includes what they write, except a value some code interpolates into a programmer error's message, which the filter can't always recognize. See [ADR 0007](docs/adr/0007-diagnostic-reporting-follows-the-destination.md).

_Avoid_: Telemetry, analytics, tracking, observability

### Reporting destination

Where a mobile build's [diagnostic reporting](#diagnostic-reporting) is sent, chosen at build time by whoever distributes the build. A build with no reporting destination reports nothing.

_Avoid_: DSN, Sentry project

### Build-time extension

A Dart package compiled into a mobile build that adds top-level destinations to the app through the extension API. Which extensions a build includes is chosen at build time by whoever distributes it; this repository's builds include none. See [ADR 0009](docs/adr/0009-build-time-extensions.md).

_Avoid_: Plugin, add-on, mini-app

## Sharing

### Share

Bringing content such as a screenshot, screen recording, URL or text from another app into a Buzz [conversation](#conversation) through the system share sheet. A share ends in that conversation's [composer](#composer), where the person adds their own text and sends it. Copying a message between Buzz conversations is a [Forward](#forward).

_Avoid_: Post

### Forward

Copying a message from one conversation into another, from the message's long-press menu. A forward is one ordinary message in the destination, written by the person forwarding: their optional note, then a plain quoted copy of the original with its author and time. It also carries a hidden snapshot of the original, in a `buzz:forward` tag, so a client that knows forwards can show it as one and every other client shows the quote. The destination is any conversation the person can write in, a DM with picked people (one to eight), or a new Solo chat with the [Bestie](#bestie). Forwards are written the same way as on desktop, so each client reads the other's.

A forward is a copy. Edits and deletes of the original don't reach it, and it keeps no link back that the destination's readers can follow. When the original is private to people who aren't in the destination, the sheet says the destination's readers will be able to read it.

_Avoid_: Share, repost, resend

### Send to sheet

The sheet a [Forward](#forward) opens: a list of recent conversations with New Solo chat and the Bestie pinned first, a search that also finds people and agents, then a note step with the composer. It talks to the app only through a picker data source and a sender, so another host, such as a share extension, can reuse it.

_Avoid_: Forward picker, share sheet

### Share target

A [conversation](#conversation) offered among the share sheet's suggested destinations: an existing [channel](#channel) or [DM](#direct-message), or a new [Solo chat](#solo-chat). Share targets are learned from top-level messages a person sends in a conversation; [thread](#thread) replies and incoming messages never count.

_Avoid_: Recipient, contact, suggestion

## Agents and conversations

### Agent

A participant in a [community](#community) that is run by software, usually an AI model, instead of being a person. An agent's owner is the person it acts for.

_Avoid_: Bot

### Bestie

The one [agent](#agent) a person has chosen as their default in a [community](#community). A community has at most one Bestie per person.

_Avoid_: Default agent, main agent, assistant

### Quick send

Sending a message to Buzz from outside the app (Siri, Shortcuts, the Action button) without opening Buzz. A quick send to the [Bestie](#bestie) posts the message in the person's [DM](#direct-message) with the Bestie.

_Avoid_: Siri message, dictation, background send

## Channels

### Channel

A named [conversation](#conversation) that members of a [community](#community) join. Members can join an open channel without being added to it. Only the people and [agents](#agent) added to a private channel can see it.

### Open-channel directory

The open, listed [channels](#channel) of a [community](#community) that a person can find and preview without being a member. Private channels, [DMs](#direct-message) and unlisted channels are never in it. A client's saved copy is the set it last saw, so a channel that has since turned private, unlisted or deleted can linger in it until the next full read.

_Avoid_: Channel list, public channels, discovery
