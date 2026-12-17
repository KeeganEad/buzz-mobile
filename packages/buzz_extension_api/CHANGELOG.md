# Changelog

The package version is the extension API's contract. Until 1.0 it is a
preview: a minor version (0.1 to 0.2) may break extensions, and a patch
version won't. Each entry says what changed in meaning, not just in shape.
The compiler catches renames and removals; read the entry for the rest.

## 0.1.3

- `BuzzExtension.quietAgentConversations` lets an extension name
  conversations, whole channels or threads, where agents' messages are
  quiet for the active identity: they don't count as unread, earn
  attention (mentions of the user included), show in Activity or the Home
  recap, or move the conversation up the list. They still draw normally, and
  people's messages there are unaffected. Direct messages are never quiet:
  a named DM, or a thread in one, is ignored. The app decides who is an agent,
  and a message it found quiet stays quiet for the rest of the run, among
  the newest 10,000 it found per community and identity. Push
  notifications don't change. It defaults to `null`, so existing extensions
  are unchanged.

## 0.1.2

- `ExtensionHost.subscribe` takes `verified`, `false` unless set. With it,
  the app checks that each event's pubkey is lowercase hex, its id matches
  its content and its signature matches its id and pubkey, and drops any
  that fail, so a delivered event's `pubkey` is its author. The checks run
  off the UI thread; events still arrive in order, and
  `onStoredEventsDelivered` still follows the stored ones. It doesn't guarantee nothing is missing:
  a forged event that reuses a real event's id can hide the real one.
  `FakeExtensionSubscription.verified` records the request. Existing
  subscriptions are unchanged.

## 0.1.1

- `ExtensionDestination.visibleByDefault`, `true` unless set, says whether
  a destination's navigation entry shows before the user chooses. Settings
  lists every destination with a switch to show or hide it on that device,
  and hiding an open destination closes its page. Existing destinations are
  unchanged.

## 0.1.0

First preview.

- `BuzzExtension` contributes top-level `ExtensionDestination`s.
- `ExtensionHost` gives the active identity, identity changes, relay
  subscriptions (one REQ for up to `maxExtensionFilters` filters, deduplicated
  and resumed across reconnects, ending when the identity changes), publishing
  signed by the active identity, and lent `ExtensionWidgets`.
- `ExtensionWidgets.markdown` renders plain Markdown, without chat semantics.
- `package:buzz_extension_api/testing.dart` provides `FakeExtensionHost` and
  `FakeExtensionWidgets` for extensions' own tests. Like the app, the fake
  host ends every subscription when the identity changes and drops what a
  paused listener hadn't taken, even from a subscription that had already
  ended.
