import 'dart:convert';

import 'package:buzz/features/channels/channel_messages_provider.dart';
import 'package:buzz/features/home/catch_up_feed.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

const _channel = 'mobile';
final _opener = 'ab${'0' * 61}5';

class _WindowRelay extends RelaySessionNotifier {
  _WindowRelay({this.served = true, this.failure});
  final bool served;
  final Exception? failure;
  final queries = <List<NostrFilter>>[];
  void setStatus(SessionStatus status) => state = SessionState(status: status);

  @override
  SessionState build() => const SessionState(status: SessionStatus.connected);

  @override
  Future<List<NostrEvent>> queryRelay(
    List<NostrFilter> filters, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    queries.add(filters);
    if (failure case final failure?) throw failure;
    return [
      NostrEvent(
        id: _opener,
        pubkey: 'reader',
        createdAt: 50,
        kind: EventKind.streamMessage,
        tags: const [
          ['h', _channel],
        ],
        content: 'Opener',
        sig: '',
      ),
      NostrEvent(
        id: 'summary',
        pubkey: 'relay',
        createdAt: 60,
        kind: EventKind.channelThreadSummary,
        tags: [
          ['e', _opener],
        ],
        content: jsonEncode({
          'reply_count': 2,
          'descendant_count': 7,
          'last_reply_at': 60,
          'participants': const [],
        }),
        sig: '',
      ),
      if (served)
        NostrEvent(
          id: 'bounds',
          pubkey: 'relay',
          createdAt: 60,
          kind: EventKind.channelWindowBounds,
          tags: [
            ['d', '$_channel:50:${filters.single.extensions['before_id']}'],
          ],
          content: jsonEncode({'has_more': false, 'next_cursor': null}),
          sig: '',
        ),
    ];
  }
}

void main() {
  test('Home reads an opener summary from a one-row window page '
      'without opening the channel timeline', () async {
    final relay = _WindowRelay();
    final container = ProviderContainer(
      overrides: [relaySessionProvider.overrideWith(() => relay)],
    );
    addTearDown(container.dispose);
    final target = (
      channelId: _channel,
      messageId: _opener,
      createdAt: 50,
      newestReply: 'reply',
    );
    final sub = container.listen(homeThreadSummaryProvider(target), (_, _) {});

    final summary = await container.read(
      homeThreadSummaryProvider(target).future,
    );

    expect(summary?.replyCount, 7);
    final filter = relay.queries.single.single;
    // Rows run created_at DESC, id ASC; the cursor sits just before the opener.
    expect(filter.limit, 1);
    expect(filter.until, 50);
    expect(filter.extensions['before_id'], 'ab${'0' * 61}4');
    expect(container.exists(channelMessagesProvider(_channel)), isFalse);

    // A found summary outlives the card while Home is covered.
    sub.close();
    await container.pump();
    await container.read(homeThreadSummaryProvider(target).future);
    expect(relay.queries, hasLength(1));
  });

  test('an unserved window returns no summary without retrying', () async {
    final relay = _WindowRelay(served: false);
    final container = ProviderContainer(
      overrides: [relaySessionProvider.overrideWith(() => relay)],
    );
    addTearDown(container.dispose);
    final target = (
      channelId: _channel,
      messageId: _opener,
      createdAt: 50,
      newestReply: 'reply',
    );

    expect(
      await container.read(homeThreadSummaryProvider(target).future),
      isNull,
    );
    await container.pump();
    expect(relay.queries, hasLength(1));
  });

  final target = (
    channelId: _channel,
    messageId: _opener,
    createdAt: 50,
    newestReply: 'reply',
  );

  test('a refused lookup returns no summary without retrying', () {
    fakeAsync((time) {
      final relay = _WindowRelay(
        failure: RelayQueryException(
          429,
          '{"error":"rate-limited: quota exceeded; retry in 4s"}',
        ),
      );
      final container = ProviderContainer(
        retry: relayProviderRetry,
        overrides: [relaySessionProvider.overrideWith(() => relay)],
      );
      addTearDown(container.dispose);
      final sub = container.listen(
        homeThreadSummaryProvider(target),
        (_, _) {},
      );

      time.elapse(const Duration(seconds: 60));

      expect(relay.queries, hasLength(1));
      expect(sub.read().value, isNull);
    });
  });

  test('a settled count survives a reconnect', () async {
    final relay = _WindowRelay();
    final container = ProviderContainer(
      overrides: [relaySessionProvider.overrideWith(() => relay)],
    );
    addTearDown(container.dispose);
    final seen = <int?>[];
    container.listen(
      homeThreadSummaryProvider(target),
      (_, next) => seen.add(next.value?.replyCount),
    );
    await container.read(homeThreadSummaryProvider(target).future);

    relay.setStatus(SessionStatus.connecting);
    await container.pump();
    relay.setStatus(SessionStatus.connected);
    await container.pump();

    expect(relay.queries, hasLength(1));
    expect(seen, everyElement(anyOf(isNull, 7)));
    expect(seen.last, 7);
    expect(seen.skipWhile((count) => count != 7), everyElement(7));
  });
}
