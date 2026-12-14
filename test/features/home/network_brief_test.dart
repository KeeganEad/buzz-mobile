import 'dart:async';

import 'package:buzz/features/home/network_brief.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;

import '../../helpers/fake_relay.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('counts visible messages from device-local midnight to now', () async {
    final midnight = DateTime(2026, 12, 9);
    final now = DateTime(2026, 12, 9, 19);
    final relay = FakeRelay(now: () => now);
    final author = nostr.Keys.generate();
    NostrEvent message(DateTime at, String channel, {bool quiet = false}) =>
        relay.sign(
          author: author,
          kind: EventKind.streamMessage,
          createdAt: at.millisecondsSinceEpoch ~/ 1000,
          content: 'A channel message',
          tags: [
            ['h', channel],
            if (channel == 'launch') ['p', relay.pubkey],
            if (quiet) ['audience', 'agents'],
          ],
        );
    relay.seed([
      message(midnight.subtract(const Duration(seconds: 1)), 'previous-day'),
      message(midnight, 'general'),
      message(now, 'launch'),
      message(now.add(const Duration(seconds: 1)), 'future'),
      message(now, 'agent-coordination', quiet: true),
    ]);
    final container = ProviderContainer(overrides: relay.overrides);
    addTearDown(container.dispose);
    final result = await withClock(Clock.fixed(now), () async {
      final connected = Completer<void>();
      final session = container.listen(relaySessionProvider, (_, next) {
        if (next.status == SessionStatus.connected && !connected.isCompleted) {
          connected.complete();
        }
      }, fireImmediately: true);
      addTearDown(session.close);
      await connected.future;
      final subscription = container.listen(networkBriefProvider, (_, _) {});
      try {
        return await container.read(networkBriefProvider.future);
      } finally {
        subscription.close();
      }
    });

    expect(result?.date, now);
    expect(result?.messages, 2);
    expect(result?.channels, {'general': 1, 'launch': 1});
    expect(result?.authors, 1);
    expect(result?.mentions, 1);
  });
}
