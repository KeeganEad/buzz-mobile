import 'dart:async';

import 'package:buzz/shared/extensions/app_extension_host.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/theme_provider.dart';
import 'package:buzz_extension_api/buzz_extension_api.dart';
import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/fake_relay.dart';
import '../../helpers/widget_helpers.dart';

const _tag = 'example.verified';
const _filter = ExtensionFilter(
  kinds: [1],
  tags: {
    't': [_tag],
  },
);

int _nowSeconds() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

void main() {
  testWidgets('a verified subscription delivers only authentic events', (
    tester,
  ) async {
    final harness = _Harness(FakeRelay());
    final relay = harness.relay;
    final now = _nowSeconds();
    final authentic = harness.event(now - 60, content: 'signed by its author');
    final later = harness.event(now - 40, content: 'the real text');
    final impostor = nostr.Keys.generate().public;
    final shouted = harness.event(now - 55, content: 'shouted');
    relay.seed([
      authentic,
      // A bad signature, newer than anything real, which must not move where
      // the stream resumes.
      _copy(harness.event(now + 600), sig: _flipped(harness.event(now).sig)),
      // Edited after signing: the id no longer matches the content.
      _copy(
        harness.event(now - 50, content: 'as signed'),
        content: 'edited in transit',
      ),
      // The real event, claimed by another key: its id is recomputed, so
      // only the signature gives it away.
      _copy(
        authentic,
        pubkey: impostor,
        id: nostr.Event.unsigned(
          pubkey: impostor,
          kind: authentic.kind,
          content: authentic.content,
          createdAt: authentic.createdAt,
          tags: authentic.tags,
        ).id,
      ),
      // Valid once lowercased, which is what the nostr package checks, but
      // delivered as sent.
      _copy(shouted, pubkey: shouted.pubkey.toUpperCase()),
    ]);
    await harness.start(tester);
    final log = harness.listen(verified: true);
    await tester.pumpAndSettle();
    expect(log, ['signed by its author', 'stored']);

    relay.deliver(later);
    await tester.pumpAndSettle();
    expect(log, ['signed by its author', 'stored', 'the real text']);

    // A reconnect resumes from the newest event delivered, not from the
    // forged one the relay also sent.
    final reqsBefore = relay.reqs.length;
    relay.drop();
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(_sinces(relay.reqs.skip(reqsBefore)), [
      later.createdAt - relayReplaySkewSeconds,
    ]);
    expect(log, hasLength(3));
    await harness.finish(tester);
  });

  testWidgets('verification runs after the relay delivers, and keeps the '
      'arrival order and the stored signal after the stored events', (
    tester,
  ) async {
    final batches = <List<String>>[];
    final answers = <Completer<List<bool>>>[];
    final harness = _Harness(
      FakeRelay(),
      verify: (events) {
        batches.add([for (final event in events) event.content]);
        final answer = Completer<List<bool>>();
        answers.add(answer);
        return answer.future;
      },
    );
    final now = _nowSeconds();
    harness.relay.seed([
      harness.event(now - 30, content: 'first'),
      harness.event(now - 20, content: 'forged'),
      harness.event(now - 10, content: 'third'),
    ]);
    await harness.start(tester);
    final log = harness.listen(verified: true);
    await tester.pumpAndSettle();
    // The whole replay is one batch, still being verified: nothing,
    // including the stored signal, is delivered ahead of it.
    expect(batches, hasLength(1));
    expect(batches.single, unorderedEquals(['first', 'forged', 'third']));
    expect(log, isEmpty);

    // A live event arriving meanwhile waits for the batch before it.
    harness.relay.deliver(harness.event(now, content: 'live'));
    await tester.pumpAndSettle();
    expect(batches, hasLength(1));
    expect(log, isEmpty);

    final replay = batches.single;
    answers.single.complete([
      for (final content in replay) content != 'forged',
    ]);
    await tester.pumpAndSettle();
    expect(log, [...replay.where((content) => content != 'forged'), 'stored']);
    expect(batches.last, ['live']);

    answers.last.complete([true]);
    await tester.pumpAndSettle();
    expect(log, [
      ...replay.where((content) => content != 'forged'),
      'stored',
      'live',
    ]);
    await harness.finish(tester);
  });

  testWidgets('an event delivered or being verified is not verified again', (
    tester,
  ) async {
    final verified = <String>[];
    Completer<void>? hold;
    final harness = _Harness(
      FakeRelay(),
      verify: (events) async {
        verified.addAll(events.map((event) => event.content));
        await hold?.future;
        return verifyExtensionEvents(events);
      },
    );
    final now = _nowSeconds();
    // Within the replay skew, so a reopen asks for both again.
    final first = harness.event(now - 2, content: 'first');
    final second = harness.event(now - 1, content: 'second');
    harness.relay.seed([first, second]);
    await harness.start(tester);
    final log = harness.listen(verified: true);
    await tester.pumpAndSettle();
    expect(log, unorderedEquals(['first', 'second', 'stored']));
    expect(verified, unorderedEquals(['first', 'second']));

    // A live event is still being verified when the session is rebuilt.
    // The new session remembers nothing, so the relay's replay sends all
    // three again.
    hold = Completer<void>();
    final live = harness.event(now, content: 'live');
    harness.relay
      ..seed([live])
      ..deliver(live);
    await tester.pumpAndSettle();
    expect(verified, unorderedEquals(['first', 'second', 'live']));
    final reqsBefore = harness.relay.reqs.length;
    harness.rebuildSession();
    await tester.pumpAndSettle();
    expect(_sinces(harness.relay.reqs.skip(reqsBefore)), [
      second.createdAt - relayReplaySkewSeconds,
    ]);
    hold.complete();
    await tester.pumpAndSettle();
    expect(verified, unorderedEquals(['first', 'second', 'live']));
    expect(log, unorderedEquals(['first', 'second', 'stored', 'live']));
    await harness.finish(tester);
  });

  testWidgets('after a quiet live period a reconnect resumes from the end of '
      'the live window, not from the newest verified event', (tester) async {
    // The session's wall clock, which the test moves on to model a stream
    // that stays live long after its newest event.
    var wallOffset = Duration.zero;
    final harness = _Harness(
      FakeRelay(now: () => DateTime.now().add(wallOffset)),
    );
    final now = _nowSeconds();
    final old = harness.event(now - 3600, content: 'an hour old');
    harness.relay.seed([old]);
    await harness.start(tester);
    final log = harness.listen(verified: true);
    await tester.pumpAndSettle();
    expect(log, ['an hour old', 'stored']);

    // Twenty quiet minutes later the relay sends only a forged event, the
    // last frame before the connection drops.
    wallOffset = const Duration(minutes: 20);
    harness.relay.deliver(
      _copy(harness.event(now + 1200), sig: _flipped(old.sig)),
    );
    await tester.pumpAndSettle();
    final reqsBefore = harness.relay.reqs.length;
    harness.relay.drop();
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    final since = _sinces(harness.relay.reqs.skip(reqsBefore)).single!;
    expect(
      since,
      greaterThanOrEqualTo(now + 20 * 60 - relayLiveWindowSkewSeconds),
    );
    expect(
      since,
      lessThanOrEqualTo(_nowSeconds() + 20 * 60 - relayLiveWindowSkewSeconds),
    );
    expect(log, hasLength(2));
    await harness.finish(tester);
  });

  testWidgets('a long replay is verified in batches of at most '
      'extensionVerifyBatchSize events', (tester) async {
    final batches = <int>[];
    final harness = _Harness(
      FakeRelay(),
      verify: (events) async {
        batches.add(events.length);
        return verifyExtensionEvents(events);
      },
    );
    final now = _nowSeconds();
    final count = extensionVerifyBatchSize + 1;
    harness.relay.seed([
      for (var index = 0; index < count; index++)
        harness.event(now - index, content: '$index'),
    ]);
    await harness.start(tester);
    final log = harness.listen(verified: true);
    await tester.pumpAndSettle();
    expect(batches, [extensionVerifyBatchSize, 1]);
    expect(log, hasLength(count + 1));
    expect(log.last, 'stored');
    await harness.finish(tester);
  });

  testWidgets('a relay CLOSED ends the stream after the events still being '
      'verified', (tester) async {
    final answer = Completer<void>();
    final harness = _Harness(
      FakeRelay(),
      verify: (events) async {
        await answer.future;
        return verifyExtensionEvents(events);
      },
    );
    final now = _nowSeconds();
    harness.relay.seed([harness.event(now - 10, content: 'sent first')]);
    await harness.start(tester);
    final log = harness.listen(verified: true);
    await tester.pumpAndSettle();
    harness.relay.closeLive(
      (filter) => filter['#t'] is List,
      'restricted: not a member',
    );
    await tester.pumpAndSettle();
    expect(log, isEmpty);

    answer.complete();
    await tester.pumpAndSettle();
    expect(log, [
      'sent first',
      'stored',
      'error: Relay closed the subscription: restricted: not a member',
      'done',
    ]);
    await harness.finish(tester);
  });

  testWidgets('a fast-clock event moves the resume point no later than when '
      'it was received, however long verification takes', (tester) async {
    final answer = Completer<void>();
    final harness = _Harness(
      FakeRelay(),
      verify: (events) async {
        await answer.future;
        return verifyExtensionEvents(events);
      },
    );
    await harness.start(tester);
    final receivedBy = clock.now().millisecondsSinceEpoch ~/ 1000;
    final log = harness.listen(verified: true);
    await tester.pumpAndSettle();
    // Dated ten minutes ahead by its author's clock.
    harness.relay.deliver(
      harness.event(receivedBy + 600, content: 'from a fast clock'),
    );
    await tester.pumpAndSettle();
    await tester.pump(const Duration(minutes: 20));
    answer.complete();
    await tester.pumpAndSettle();
    expect(log, ['stored', 'from a fast clock']);

    final reqsBefore = harness.relay.reqs.length;
    harness.rebuildSession();
    await tester.pumpAndSettle();
    final since = _sinces(harness.relay.reqs.skip(reqsBefore)).single!;
    expect(since, lessThanOrEqualTo(receivedBy + 1 - relayReplaySkewSeconds));
    await harness.finish(tester);
  });

  for (final verified in [false, true]) {
    testWidgets('verified: $verified, a subscription cancelled before AUTH '
        'sends no REQ once AUTH completes', (tester) async {
      final harness = _Harness(FakeRelay());
      final auth = harness.relay.holdAuth();
      await harness.start(tester);
      final subscription = harness.host
          .subscribe(const [_filter], verified: verified)
          .listen((_) {});
      // Inside the session's 500 ms wait for EOSE.
      await tester.pump(const Duration(milliseconds: 350));
      unawaited(subscription.cancel());
      await tester.pump(const Duration(milliseconds: 50));

      auth.complete();
      await tester.pumpAndSettle();
      expect(_sinces(harness.relay.reqs), isEmpty);
      expect(harness.relay.liveFilters, isEmpty);
      expect(harness.relay.closes, isEmpty);
      await harness.finish(tester);
    });

    testWidgets('verified: $verified, a subscription cancelled before AUTH '
        'sends no CLOSE when the socket drops before AUTH', (tester) async {
      final harness = _Harness(FakeRelay());
      final auth = harness.relay.holdAuth();
      await harness.start(tester);
      final subscription = harness.host
          .subscribe(const [_filter], verified: verified)
          .listen((_) {});
      await tester.pump(const Duration(milliseconds: 350));
      unawaited(subscription.cancel());
      await tester.pump(const Duration(milliseconds: 50));
      harness.relay.drop();
      // Past the session's 500 ms wait for EOSE.
      await tester.pump(const Duration(milliseconds: 200));
      expect(harness.relay.closes, isEmpty);

      auth.complete();
      // Through the reconnect, so the replacement socket is covered too.
      await harness.finish(tester);
      expect(_sinces(harness.relay.reqs), isEmpty);
      expect(harness.relay.closes, isEmpty);
    });

    testWidgets('verified: $verified, a relay refusing the first REQ gets no '
        'CLOSE back', (tester) async {
      final harness = _Harness(FakeRelay());
      harness.relay.refuseReq(
        (filter) => filter['#t'] is List,
        'restricted: not a member',
      );
      await harness.start(tester);
      final log = harness.listen(verified: verified);
      await tester.pumpAndSettle();
      expect(log, [
        'error: Relay closed the subscription: restricted: not a member',
        'done',
      ]);
      expect(harness.relay.closes, isEmpty);
      await harness.finish(tester);
    });

    testWidgets('verified: $verified, a subscription cancelled after EOSE '
        'sends one CLOSE', (tester) async {
      final harness = _Harness(FakeRelay());
      await harness.start(tester);
      final subscription = harness.host
          .subscribe(const [_filter], verified: verified)
          .listen((_) {});
      await tester.pumpAndSettle();
      expect(harness.relay.liveFilters, isNotEmpty);
      unawaited(subscription.cancel());
      await tester.pumpAndSettle();
      expect(harness.relay.closes, hasLength(1));
      expect(harness.relay.liveFilters, isEmpty);
      await harness.finish(tester);
    });
  }

  test('the default verifier checks events in a background isolate', () async {
    final event = FakeRelay().sign(kind: 1, content: 'hello', tags: const []);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final verify = container.read(extensionEventVerifierProvider);
    expect(await verify([event, _copy(event, sig: _flipped(event.sig))]), [
      true,
      false,
    ]);
  });
}

class _Harness {
  _Harness(this.relay, {ExtensionEventVerifier? verify})
    : _verify = verify ?? ((events) async => verifyExtensionEvents(events));

  final FakeRelay relay;
  final ExtensionEventVerifier _verify;
  late ProviderContainer _container;

  ExtensionHost get host => _container.read(extensionHostProvider);

  Future<void> start(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    await tester.pumpWidget(
      WidgetHelpers.testable(
        overrides: [
          ...relay.overrides,
          savedPrefsProvider.overrideWithValue(prefs),
          appLifecycleProvider.overrideWith(_Resumed.new),
          // The production verifier runs in an isolate, whose result
          // `fakeAsync` cannot deliver.
          extensionEventVerifierProvider.overrideWithValue(_verify),
        ],
        child: const SizedBox(),
      ),
    );
    _container = ProviderScope.containerOf(
      tester.element(find.byType(SizedBox)),
    );
    await tester.pumpAndSettle();
  }

  void rebuildSession() => _container.invalidate(relaySessionProvider);

  NostrEvent event(int createdAt, {String content = ''}) => relay.sign(
    kind: 1,
    content: content,
    createdAt: createdAt,
    tags: const [
      ['t', _tag],
    ],
  );

  /// What the subscription delivers, in order: each event's content, and
  /// `stored` when the stored signal fires.
  List<String> listen({required bool verified}) {
    final log = <String>[];
    host
        .subscribe(
          const [_filter],
          onStoredEventsDelivered: () => log.add('stored'),
          verified: verified,
        )
        .listen(
          (event) => log.add(event.content),
          onError: (Object error) => log.add('error: $error'),
          onDone: () => log.add('done'),
        );
    return log;
  }

  Future<void> finish(WidgetTester tester) async {
    // Lets the session's timers finish before the test ends.
    await tester.pump(const Duration(seconds: 10));
  }
}

/// The `since` of each REQ for the subscription's filter.
List<int?> _sinces(Iterable<List<dynamic>> reqs) => [
  for (final req in reqs)
    for (final filter in req.skip(2).cast<Map<String, dynamic>>())
      if (filter['#t'] case [_tag]) filter['since'] as int?,
];

NostrEvent _copy(
  NostrEvent event, {
  String? id,
  String? pubkey,
  String? content,
  String? sig,
}) => NostrEvent(
  id: id ?? event.id,
  pubkey: pubkey ?? event.pubkey,
  createdAt: event.createdAt,
  kind: event.kind,
  tags: event.tags,
  content: content ?? event.content,
  sig: sig ?? event.sig,
);

String _flipped(String hex) =>
    '${hex.substring(0, hex.length - 1)}${hex.endsWith('0') ? '1' : '0'}';

class _Resumed extends AppLifecycleNotifier {
  @override
  AppLifecycleState build() => AppLifecycleState.resumed;
}
