/// Test doubles for an extension's own tests, with no app or relay.
///
/// ```dart
/// final host = FakeExtensionHost(
///   identity: const ExtensionIdentity(pubkey: 'ab…', relayUrl: 'wss://x'),
/// );
/// await tester.pumpWidget(
///   MaterialApp(home: Builder(builder: myDestination(host).builder)),
/// );
/// host.subscriptions.single
///   ..add(someEvent)
///   ..storedEventsDelivered();
/// ```
library;

import 'dart:async';

import 'package:flutter/widgets.dart';

import 'buzz_extension_api.dart';

/// An [ExtensionHost] a test drives by hand.
///
/// Subscriptions record their filters and emit what the test adds, and
/// publishing records the event and completes with it signed by a stand-in
/// signature. Changing [identity] ends every open subscription and drops
/// what a paused listener had not taken, as the app does.
///
/// It doesn't model the relay: [FakeExtensionSubscription.add] doesn't drop
/// repeated ids, identical publishes aren't joined, and published events
/// get counter ids and a stand-in signature rather than NIP-01 hashes.
final class FakeExtensionHost extends ExtensionHost {
  FakeExtensionHost({ExtensionIdentity? identity, ExtensionWidgets? widgets})
    : _identity = identity,
      widgets = widgets ?? const FakeExtensionWidgets();

  ExtensionIdentity? _identity;

  /// Increases when the identity changes, so streams drop what is still
  /// buffered for the previous one, including streams that already ended.
  var _identityEpoch = 0;
  final _identityChanges = StreamController<ExtensionIdentity?>.broadcast();
  final _publishErrors = <Object>[];
  var _published = 0;

  @override
  final ExtensionWidgets widgets;

  /// Subscriptions still open, oldest first.
  final List<FakeExtensionSubscription> subscriptions = [];

  /// Every event published successfully, oldest first.
  final List<ExtensionEvent> published = [];

  @override
  ExtensionIdentity? get identity => _identity;

  /// Switches the active identity. Ends every open subscription, then emits
  /// on [identityChanges]; setting the same identity does nothing.
  set identity(ExtensionIdentity? value) {
    if (value == _identity) return;
    _identity = value;
    _identityEpoch++;
    for (final subscription in subscriptions.toList()) {
      subscription.close();
    }
    _identityChanges.add(value);
  }

  @override
  Stream<ExtensionIdentity?> get identityChanges => _identityChanges.stream;

  @override
  Stream<ExtensionEvent> subscribe(
    List<ExtensionFilter> filters, {
    void Function()? onStoredEventsDelivered,
    bool verified = false,
  }) {
    if (filters.length > maxExtensionFilters) {
      throw ArgumentError.value(
        filters.length,
        'filters',
        'At most $maxExtensionFilters filters per subscription',
      );
    }
    final epoch = _identityEpoch;
    final subscription = FakeExtensionSubscription._(
      List.unmodifiable(filters),
      verified,
      onStoredEventsDelivered,
      subscriptions.remove,
      () => _identityEpoch == epoch,
    );
    if (_identity == null) {
      subscription.fail(StateError('No active identity to subscribe as'));
    } else {
      subscriptions.add(subscription);
    }
    return subscription._stream;
  }

  /// Makes the next [publish] throw [error], for example an
  /// [ExtensionPublishRejected] or an [ExtensionRelayUnavailable]. Calls
  /// queue up, one error per publish.
  void failNextPublish(Object error) => _publishErrors.add(error);

  @override
  Future<ExtensionEvent> publish(ExtensionUnsignedEvent event) async {
    final identity = _identity;
    if (identity == null) {
      throw StateError('No active identity to publish as');
    }
    if (_publishErrors.isNotEmpty) throw _publishErrors.removeAt(0);
    final signed = ExtensionEvent(
      id: (++_published).toRadixString(16).padLeft(64, '0'),
      pubkey: identity.pubkey,
      kind: event.kind,
      createdAt:
          event.createdAt ?? DateTime.now().millisecondsSinceEpoch ~/ 1000,
      tags: event.tags,
      content: event.content,
      sig: '0' * 128,
    );
    published.add(signed);
    return signed;
  }
}

/// One [FakeExtensionHost.subscribe] call, for the test to feed.
final class FakeExtensionSubscription {
  FakeExtensionSubscription._(
    this.filters,
    this.verified,
    void Function()? onStoredEventsDelivered,
    void Function(FakeExtensionSubscription) onDone,
    bool Function() sameIdentity,
  ) : _onDone = onDone {
    _controller = StreamController<Object>(onCancel: close);
    // The marker travels in the stream, so the callback runs after the
    // listener has every event added before it, as in the app. Once the
    // identity changes, what a paused listener still holds is dropped, even
    // after the subscription has ended.
    _stream = _controller.stream.transform(
      StreamTransformer.fromHandlers(
        handleData: (item, sink) {
          if (!sameIdentity()) return;
          if (item is ExtensionEvent) {
            sink.add(item);
          } else {
            onStoredEventsDelivered?.call();
          }
        },
        handleError: (error, stackTrace, sink) {
          if (sameIdentity()) sink.addError(error, stackTrace);
        },
      ),
    );
  }

  /// The filters the extension subscribed with.
  final List<ExtensionFilter> filters;

  /// Whether the extension asked for verified events. The fake checks
  /// nothing: it delivers what the test adds, so a test of a verified
  /// subscription adds only events the app would pass.
  final bool verified;

  final void Function(FakeExtensionSubscription) _onDone;
  late final StreamController<Object> _controller;
  late final Stream<ExtensionEvent> _stream;
  var _storedDelivered = false;

  /// Whether the subscription has ended: cancelled by the extension, failed,
  /// closed by the test, or ended by an identity change.
  bool get isClosed => _controller.isClosed;

  /// Delivers [event] to the extension.
  void add(ExtensionEvent event) {
    if (!isClosed) _controller.add(event);
  }

  /// Reports that every stored match has been delivered. Only the first
  /// call has an effect.
  void storedEventsDelivered() {
    if (isClosed || _storedDelivered) return;
    _storedDelivered = true;
    _controller.add(const _StoredEventsDelivered());
  }

  /// Emits [error], for example an [ExtensionSubscriptionClosed], and ends
  /// the subscription.
  void fail(Object error) {
    if (isClosed) return;
    _controller.addError(error);
    close();
  }

  /// Ends the subscription without an error.
  void close() {
    if (isClosed) return;
    _onDone(this);
    unawaited(_controller.close());
  }
}

final class _StoredEventsDelivered {
  const _StoredEventsDelivered();
}

/// [ExtensionWidgets] drawn as plain text, for tests.
final class FakeExtensionWidgets extends ExtensionWidgets {
  const FakeExtensionWidgets();

  /// The text itself, unrendered.
  @override
  Widget markdown(String text) => Text(text);

  /// An empty square of [size].
  @override
  Widget avatar(String pubkey, {double size = 32}) =>
      SizedBox.square(dimension: size);

  /// The key itself.
  @override
  Widget displayName(String pubkey, {TextStyle? style}) =>
      Text(pubkey, style: style);
}
