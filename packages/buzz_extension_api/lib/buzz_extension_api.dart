/// Compile-time extension API for Buzz mobile.
///
/// A build of the app lists its extensions in the app's extension registry
/// (`lib/extensions.dart`). Each [BuzzExtension] contributes top-level
/// [ExtensionDestination]s, and the app gives it an [ExtensionHost]: a narrow
/// facade over the active identity, its relay, and a few of the app's
/// widgets. The API never hands an extension a key, a relay session or app
/// state.
///
/// That is a property of the API, not a sandbox. There is no runtime loading:
/// extensions are ordinary Dart packages compiled into the app and run in its
/// process, so they can read anything the app can and act as its user. Trust
/// an extension's author as you trust the app's, and review it as part of the
/// build that includes it.
///
/// No type here can be implemented outside this package: extensions extend
/// [BuzzExtension], the app supplies [ExtensionHost] and [ExtensionWidgets],
/// and the rest are final. A later version can therefore add members without
/// breaking extensions; each one added to [BuzzExtension] comes with a
/// default. Extension tests use `package:buzz_extension_api/testing.dart`.
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// The most filters one [ExtensionHost.subscribe] call may pass, the limit
/// the app's relay accepts for one subscription.
const int maxExtensionFilters = 10;

/// One extension compiled into the app.
///
/// Extend it, for example `final class MyExtension extends BuzzExtension`.
/// Extensions are usually `const` and stateless; per-session state belongs to
/// the widgets their destinations build.
abstract base class BuzzExtension {
  const BuzzExtension();

  /// Stable, unique identifier, for example `'example.dashboard'`. It names
  /// the extension in accessibility identifiers and diagnostics, so keep it
  /// unchanged across releases.
  String get id;

  /// The top-level destinations this extension adds to the app's navigation.
  ///
  /// Called by the app when it builds its navigation. Keep it cheap and free
  /// of side effects; do work in the destination's widgets instead.
  ///
  /// Every destination the user hasn't hidden (see
  /// [ExtensionDestination.visibleByDefault]) is listed in the app's
  /// community menu. Where there is room, it also gets a navigation button;
  /// the order here sets which get one first.
  List<ExtensionDestination> destinations(ExtensionHost host);

  /// Conversations where messages written by agents are quiet, for the
  /// active identity, or `null` (the default) to name none.
  ///
  /// In a quiet conversation an agent's message doesn't count as unread,
  /// doesn't earn attention (even when it mentions the user), isn't listed in
  /// Activity or the Home recap, and doesn't move its conversation up the
  /// list. It still draws as an ordinary message. People's messages there are
  /// unaffected. Push notifications are unchanged.
  ///
  /// Direct messages are never quiet: the app ignores a named channel, or a
  /// thread in one, that is a direct message, and treats a channel whose
  /// type it doesn't know yet the same way, so an agent's DM always counts.
  ///
  /// The extension only names conversations; the app decides who is an
  /// agent. A sender is an agent when its agent directory entry or its
  /// profile's verified owner attestation says so, or when a message carries
  /// one `relayed-from` tag naming an agent whose verified owner signed it.
  /// Anyone else is a person, including a sender whose profile hasn't loaded:
  /// their messages count until it loads and shows an agent. A message the
  /// app has found quiet stays quiet until the app quits, even after its
  /// conversation leaves every list, so removing a conversation doesn't turn
  /// old messages unread. The app remembers the newest 10,000 quiet messages
  /// per community and identity; once a conversation leaves every list, a
  /// message older than those can count again when the app reads it next.
  /// Changes apply to messages the app reads afterwards
  /// and to unread messages it already holds.
  ///
  /// The app calls this at most once per run, with the host the destinations
  /// get, and applies the listenable's value only while that value's
  /// [QuietAgentConversations.identity] is active. Keep the value current
  /// for the identity: list the conversations again after
  /// [ExtensionHost.identityChanges] emits, or set the value to `null`.
  ///
  /// It is input, not authority: naming a conversation grants and hides
  /// nothing. A call or a value that throws names nothing.
  ValueListenable<QuietAgentConversations?>? quietAgentConversations(
    ExtensionHost host,
  ) => null;
}

/// The conversations an extension names for [identity] (see
/// [BuzzExtension.quietAgentConversations]).
final class QuietAgentConversations {
  const QuietAgentConversations({
    required this.identity,
    required this.conversations,
  });

  /// The identity these conversations are for. The app ignores the value
  /// while another identity is active.
  final ExtensionIdentity identity;

  final List<QuietAgentConversation> conversations;
}

/// A whole channel, or one thread in it.
final class QuietAgentConversation {
  /// Every message in the channel, threads included.
  const QuietAgentConversation.channel(this.channelId) : rootId = null;

  /// The thread whose root event is [rootId] (64 lowercase hex characters):
  /// the root message and every reply under it. The app ignores a thread
  /// whose root isn't a root event id of that form.
  const QuietAgentConversation.thread(this.channelId, String this.rootId);

  /// The channel's id, its `h` tag.
  final String channelId;

  /// The thread's root event id, or `null` for the whole channel.
  final String? rootId;

  @override
  bool operator ==(Object other) =>
      other is QuietAgentConversation &&
      other.channelId == channelId &&
      other.rootId == rootId;

  @override
  int get hashCode => Object.hash(channelId, rootId);

  @override
  String toString() => rootId == null
      ? 'QuietAgentConversation.channel($channelId)'
      : 'QuietAgentConversation.thread($channelId, $rootId)';
}

/// A top-level entry an extension adds to the app's navigation.
final class ExtensionDestination {
  const ExtensionDestination({
    required this.id,
    required this.label,
    required this.icon,
    required this.builder,
    this.visibleByDefault = true,
  });

  /// Identifier unique within its extension, for example `'home'`. The app
  /// also keys the user's choice to show or hide the destination by it, so
  /// keep it stable across releases.
  final String id;

  /// Short, user-visible label for the navigation entry.
  final String label;

  /// Icon for the navigation entry.
  final IconData icon;

  /// Builds the destination's page when the entry is selected.
  final WidgetBuilder builder;

  /// Whether the navigation entry shows before the user has chosen.
  ///
  /// Settings lists every destination with a switch to show or hide it on
  /// that device, which starts at this value and overrides it once changed.
  /// A hidden destination has no navigation entry and isn't in the community
  /// menu, and its page closes if it is open. Pass `false` for a destination people opt in to.
  final bool visibleByDefault;
}

/// What the app offers an extension.
///
/// The app supplies it; extensions receive it and don't extend it, because
/// members may be added. Tests use `FakeExtensionHost` from
/// `package:buzz_extension_api/testing.dart`.
abstract base class ExtensionHost {
  const ExtensionHost();

  /// The active identity, or `null` when there is no active community or
  /// identity.
  ExtensionIdentity? get identity;

  /// Emits whenever [identity] changes, including to `null`.
  Stream<ExtensionIdentity?> get identityChanges;

  /// Historical matches, then live events, deduplicated by id, from the
  /// active identity's relay. All [filters] go to the relay as one
  /// subscription, so an event that matches several arrives once, and each
  /// filter keeps its own [ExtensionFilter.limit]. Passing more than
  /// [maxExtensionFilters] filters throws an [ArgumentError] at once.
  ///
  /// Unless [verified] is true, events are delivered as the relay sent
  /// them: the app does not check their ids or signatures, so verify them
  /// before trusting an author. With [verified], the app drops every event
  /// whose pubkey isn't lowercase hex, whose id does not match its content
  /// or whose signature does not match its id and pubkey, so a delivered
  /// event's [ExtensionEvent.pubkey] is its author. It checks them off the
  /// UI thread and still emits them in the order they arrived, with
  /// [onStoredEventsDelivered] after the stored ones. It guarantees that what arrives is authentic, not that
  /// nothing is missing: repeats are dropped by id before verification, so
  /// a forged event that reuses a real event's id can hide the real one.
  ///
  /// [onStoredEventsDelivered] is called once, after the relay has sent
  /// every stored match (its EOSE) and those events have been emitted, so an
  /// extension can tell "still loading" from "nothing stored". If the
  /// connection drops before the relay's EOSE, the host asks again for
  /// everything, and the callback waits for that answer. It is not called again when the
  /// host reopens the subscription, and never after the stream has emitted
  /// an error or closed.
  ///
  /// Cancelling the subscription closes the relay subscription. The stream
  /// survives reconnects: once stored events have been delivered, it resumes
  /// from shortly before the newest event it has seen instead of fetching
  /// history again, and with [verified] only from events that passed;
  /// live-only filters (`limit: 0`) are asked for as given. It ends when the
  /// active identity changes, without emitting anything still buffered for
  /// the previous identity: subscribe again after [identityChanges] emits.
  ///
  /// The stream emits these errors, then closes:
  ///
  /// - [StateError] when there is no active identity.
  /// - [ExtensionSubscriptionClosed] when the relay refuses or ends the
  ///   subscription.
  /// - Other errors when the subscription can't be opened, or, with
  ///   [verified], when verification itself fails (not when an event fails
  ///   it: that event is only dropped).
  Stream<ExtensionEvent> subscribe(
    List<ExtensionFilter> filters, {
    void Function()? onStoredEventsDelivered,
    bool verified = false,
  });

  /// Signs [event] with the active identity (the API never hands the
  /// extension its key),
  /// sends it to the active relay, and completes with the signed event once
  /// the relay accepts it. Publishing an identical event while the first is
  /// still on its way completes both calls with the same event.
  ///
  /// Throws:
  ///
  /// - [StateError] when there is no active identity.
  /// - [ExtensionRelayUnavailable] when the app is not connected to the
  ///   relay, for example offline or before it has signed in to the relay.
  ///   The event was not sent, so publishing it again later is safe while
  ///   the same identity is active. If [identityChanges] has emitted since,
  ///   publishing again signs the event as the new identity and sends it to
  ///   that identity's relay; check [identity] before retrying.
  /// - [ExtensionPublishRejected] when the relay refuses the event. It was
  ///   not stored.
  /// - Other errors when the connection drops or the relay doesn't answer in
  ///   time. The event may or may not have been stored.
  Future<ExtensionEvent> publish(ExtensionUnsignedEvent event);

  /// The app's own widgets, so extension pages match the rest of the app.
  ExtensionWidgets get widgets;
}

/// The identity an extension acts as.
final class ExtensionIdentity {
  const ExtensionIdentity({required this.pubkey, required this.relayUrl});

  /// Public key, lowercase hex.
  final String pubkey;

  /// The WebSocket URL of the relay this identity's community uses.
  final String relayUrl;

  @override
  bool operator ==(Object other) =>
      other is ExtensionIdentity &&
      other.pubkey == pubkey &&
      other.relayUrl == relayUrl;

  @override
  int get hashCode => Object.hash(pubkey, relayUrl);

  @override
  String toString() => 'ExtensionIdentity($pubkey, $relayUrl)';
}

/// A relay filter (NIP-01).
final class ExtensionFilter {
  const ExtensionFilter({
    this.ids,
    this.authors,
    this.kinds,
    this.tags,
    this.since,
    this.until,
    this.limit,
  });

  final List<String>? ids;
  final List<String>? authors;
  final List<int>? kinds;

  /// Tag filters keyed by the tag letter without `#`, for example
  /// `{'d': ['example'], 'h': ['<channel id>']}`.
  final Map<String, List<String>>? tags;

  /// Unix seconds.
  final int? since;

  /// Unix seconds.
  final int? until;

  /// Most stored events to return before live ones; `null` leaves it to the
  /// relay, and `0` asks for live events only. Omitted fields are omitted
  /// from the relay filter too, so a filter without [kinds] matches every
  /// kind.
  final int? limit;
}

/// A signed relay event (NIP-01), as the relay sent it. The app verifies
/// [id] and [sig] only for a subscription that asks it to (see
/// [ExtensionHost.subscribe]).
final class ExtensionEvent {
  const ExtensionEvent({
    required this.id,
    required this.pubkey,
    required this.kind,
    required this.createdAt,
    required this.tags,
    required this.content,
    required this.sig,
  });

  final String id;
  final String pubkey;
  final int kind;

  /// Unix seconds.
  final int createdAt;
  final List<List<String>> tags;
  final String content;
  final String sig;
}

/// An event for the app to sign and publish.
final class ExtensionUnsignedEvent {
  const ExtensionUnsignedEvent({
    required this.kind,
    required this.tags,
    required this.content,
    this.createdAt,
  });

  final int kind;
  final List<List<String>> tags;
  final String content;

  /// Unix seconds; the app uses the current time when `null`.
  final int? createdAt;
}

/// Widgets the app lends to extensions. The app supplies them, as with
/// [ExtensionHost].
abstract base class ExtensionWidgets {
  const ExtensionWidgets();

  /// Renders [text] as plain Markdown in the app's text style.
  ///
  /// It has none of the chat's message semantics: no mention or channel
  /// pills, no media. Web links open in the browser; `nostr:` and other links
  /// show as their label, and images as their address, without being
  /// fetched. Richer rendering may come later.
  Widget markdown(String text);

  /// The avatar for [pubkey].
  Widget avatar(String pubkey, {double size = 32});

  /// The display name for [pubkey], resolved as the rest of the app resolves
  /// names: a verified name first, then the profile's, then an agent
  /// directory's, then a short form of the key.
  Widget displayName(String pubkey, {TextStyle? style});
}

/// The relay refused or ended a subscription, with its CLOSED [message], for
/// example `restricted: not a member`.
final class ExtensionSubscriptionClosed implements Exception {
  const ExtensionSubscriptionClosed(this.message);

  final String message;

  @override
  String toString() => 'Relay closed the subscription: $message';
}

/// The relay refused a published event, with its OK [message], for example
/// `blocked: not allowed`. The event was not stored.
final class ExtensionPublishRejected implements Exception {
  const ExtensionPublishRejected(this.message);

  final String message;

  @override
  String toString() => 'Relay rejected the event: $message';
}

/// The app had no connection to the relay it could publish on, for example
/// offline or before it signed in to the relay. The event was not sent, so
/// publishing it again later is safe while the same identity is active (see
/// [ExtensionHost.publish]).
final class ExtensionRelayUnavailable implements Exception {
  const ExtensionRelayUnavailable([this.message = 'not connected']);

  final String message;

  @override
  String toString() => 'Relay unavailable: $message';
}
