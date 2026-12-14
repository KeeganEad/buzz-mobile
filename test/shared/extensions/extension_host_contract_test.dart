import 'dart:async';

import 'package:buzz/shared/extensions/app_extension_host.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/theme_provider.dart';
import 'package:buzz_extension_api/buzz_extension_api.dart';
import 'package:buzz_extension_api/testing.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/fake_relay.dart';
import '../../helpers/widget_helpers.dart';

const _tag = 'example.contract';
const _filter = ExtensionFilter(
  kinds: [1],
  tags: {
    't': [_tag],
  },
);

/// The guarantees an extension relies on, held by the app's host and by the
/// fake extensions test with, so the two can't drift apart.
void main() {
  for (final (name, make) in <(String, _Harness Function())>[
    ('FakeExtensionHost', _FakeHarness.new),
    ('AppExtensionHost', _AppHarness.new),
  ]) {
    testWidgets('$name: an identity change drops what a paused listener '
        'holds', (tester) async {
      final harness = make();
      await harness.start(tester);
      final events = <String>[];
      var ended = false;
      final listener = harness.host
          .subscribe(const [_filter])
          .listen(
            (event) => events.add(event.content),
            onError: (Object error) => events.add('error: $error'),
            onDone: () => ended = true,
          );
      await harness.settle(tester);
      listener.pause();
      await harness.deliver(tester, 'held');
      await harness.switchIdentity(tester);
      listener.resume();
      await tester.pump();
      expect(events, isEmpty);
      expect(ended, isTrue);
      await harness.finish(tester);
    });

    testWidgets('$name: an identity change drops what a paused listener '
        'holds from a subscription that already ended', (tester) async {
      final harness = make();
      await harness.start(tester);
      final events = <String>[];
      var ended = false;
      final listener = harness.host
          .subscribe(const [_filter])
          .listen(
            (event) => events.add(event.content),
            onError: (Object error) => events.add('error: $error'),
            onDone: () => ended = true,
          );
      await harness.settle(tester);
      listener.pause();
      await harness.deliver(tester, 'held');
      await harness.end(tester, 'error: going away');
      await harness.switchIdentity(tester);
      listener.resume();
      await tester.pump();
      expect(events, isEmpty);
      expect(ended, isTrue);
      await harness.finish(tester);
    });

    testWidgets('$name: a subscription made right after an identity switch '
        'belongs to the new identity', (tester) async {
      final harness = make();
      await harness.start(tester);
      for (final listenLater in [false, true]) {
        // Not awaited: the extension subscribes in the same turn as the
        // switch, before anything has delivered it.
        unawaited(harness.switchIdentity(tester, settle: false));
        final events = <String>[];
        var ended = false;
        final stream = harness.host.subscribe(const [_filter]);
        if (listenLater) await tester.pump();
        final listener = stream.listen(
          (event) => events.add(event.content),
          onDone: () => ended = true,
        );
        await harness.settle(tester);
        // The relay also replays what the previous round stored.
        await harness.deliver(tester, 'live, listened later: $listenLater');
        await harness.settle(tester);
        expect(ended, isFalse, reason: 'listened later: $listenLater');
        expect(events.last, 'live, listened later: $listenLater');
        unawaited(listener.cancel());
        await tester.pump();
      }
      await harness.finish(tester);
    });

    testWidgets('$name: with no identity a subscription fails with a '
        'StateError', (tester) async {
      final harness = make();
      await harness.start(tester);
      await harness.signOut(tester);
      final errors = <Object>[];
      harness.host
          .subscribe(const [_filter])
          .listen((_) {}, onError: errors.add);
      await tester.pump();
      expect(errors.single, isA<StateError>());
      await harness.finish(tester);
    });

    testWidgets('$name: more than maxExtensionFilters filters throw', (
      tester,
    ) async {
      final harness = make();
      await harness.start(tester);
      expect(
        () => harness.host.subscribe(
          List.filled(maxExtensionFilters + 1, _filter),
        ),
        throwsArgumentError,
      );
      await harness.finish(tester);
    });

    testWidgets('$name: the stored signal fires once, after the stored '
        'events', (tester) async {
      final harness = make();
      await harness.start(tester);
      harness.seed('stored');
      final events = <String>[];
      final signals = <List<String>>[];
      final listener = harness.host
          .subscribe(const [
            _filter,
          ], onStoredEventsDelivered: () => signals.add([...events]))
          .listen((event) => events.add(event.content));
      await harness.settle(tester);
      await harness.deliver(tester, 'live');
      await harness.settle(tester);
      expect(events, ['stored', 'live']);
      expect(signals, [
        ['stored'],
      ]);
      unawaited(listener.cancel());
      await tester.pump();
      await harness.finish(tester);
    });
  }
}

/// Drives one host implementation through the contract.
abstract class _Harness {
  ExtensionHost get host;
  Future<void> start(WidgetTester tester);

  /// Adds a stored event that a later subscription replays.
  void seed(String content);

  /// Lets open subscriptions take in what the relay has, and signal it.
  Future<void> settle(WidgetTester tester);

  /// Delivers a live event that matches [_filter].
  Future<void> deliver(WidgetTester tester, String content);

  /// Ends the open subscriptions with a CLOSED [message].
  Future<void> end(WidgetTester tester, String message);

  /// Switches to another key; with [settle] false, the host is given no
  /// chance to hear of it first.
  Future<void> switchIdentity(WidgetTester tester, {bool settle = true});
  Future<void> signOut(WidgetTester tester);
  Future<void> finish(WidgetTester tester) async {}
}

class _FakeHarness extends _Harness {
  final _seeded = <String>[];
  var _ids = 0;

  @override
  final FakeExtensionHost host = FakeExtensionHost(identity: _identity());

  static ExtensionIdentity _identity() => ExtensionIdentity(
    pubkey: nostr.Keys.generate().public,
    relayUrl: 'wss://relay.test',
  );

  ExtensionEvent _event(String content) => ExtensionEvent(
    id: (++_ids).toRadixString(16).padLeft(64, '0'),
    pubkey: host.identity?.pubkey ?? '',
    kind: 1,
    createdAt: 0,
    tags: const [
      ['t', _tag],
    ],
    content: content,
    sig: '',
  );

  @override
  Future<void> start(WidgetTester tester) async {}

  @override
  void seed(String content) => _seeded.add(content);

  @override
  Future<void> settle(WidgetTester tester) async {
    for (final subscription in host.subscriptions) {
      for (final content in _seeded) {
        subscription.add(_event(content));
      }
      subscription.storedEventsDelivered();
    }
    _seeded.clear();
    await tester.pump();
  }

  @override
  Future<void> deliver(WidgetTester tester, String content) async {
    for (final subscription in host.subscriptions) {
      subscription.add(_event(content));
    }
    await tester.pump();
  }

  @override
  Future<void> end(WidgetTester tester, String message) async {
    for (final subscription in host.subscriptions.toList()) {
      subscription.fail(ExtensionSubscriptionClosed(message));
    }
    await tester.pump();
  }

  @override
  Future<void> switchIdentity(WidgetTester tester, {bool settle = true}) async {
    host.identity = _identity();
    if (settle) await tester.pump();
  }

  @override
  Future<void> signOut(WidgetTester tester) async {
    host.identity = null;
    await tester.pump();
  }
}

class _AppHarness extends _Harness {
  final relay = FakeRelay();
  late ProviderContainer _container;

  @override
  ExtensionHost get host => _container.read(extensionHostProvider);

  @override
  Future<void> start(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    await tester.pumpWidget(
      WidgetHelpers.testable(
        overrides: [
          ...relay.overrides,
          savedPrefsProvider.overrideWithValue(prefs),
          appLifecycleProvider.overrideWith(_Resumed.new),
        ],
        child: const SizedBox(),
      ),
    );
    _container = ProviderScope.containerOf(
      tester.element(find.byType(SizedBox)),
    );
    await tester.pumpAndSettle();
  }

  NostrEvent _event(String content) => relay.sign(
    kind: 1,
    tags: const [
      ['t', _tag],
    ],
    content: content,
  );

  @override
  void seed(String content) => relay.seed([_event(content)]);

  @override
  Future<void> settle(WidgetTester tester) => tester.pumpAndSettle();

  @override
  Future<void> deliver(WidgetTester tester, String content) async {
    relay.deliver(_event(content));
    await tester.pump();
  }

  @override
  Future<void> end(WidgetTester tester, String message) async {
    relay.closeLive((_) => true, message);
    await tester.pump();
  }

  @override
  Future<void> switchIdentity(WidgetTester tester, {bool settle = true}) async {
    _container
        .read(relayConfigProvider.notifier)
        .update(
          baseUrl: 'https://relay.test',
          nsec: nostr.Keys.generate().nsec,
        );
    if (settle) await tester.pumpAndSettle();
  }

  @override
  Future<void> signOut(WidgetTester tester) async {
    _container
        .read(relayConfigProvider.notifier)
        .update(baseUrl: 'https://relay.test');
    await tester.pumpAndSettle();
  }

  @override
  Future<void> finish(WidgetTester tester) async {
    // Lets the session's timers finish before the test ends.
    await tester.pump(const Duration(seconds: 10));
  }
}

class _Resumed extends AppLifecycleNotifier {
  @override
  AppLifecycleState build() => AppLifecycleState.resumed;
}
