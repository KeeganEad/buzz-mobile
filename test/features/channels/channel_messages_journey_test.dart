import 'package:buzz/features/channels/channel_messages_provider.dart';
import 'package:buzz/features/channels/channel_typing_provider.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/features/channels/pending_local_messages_provider.dart';
import 'package:buzz/features/channels/send_message_provider.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/theme_provider.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/fake_relay.dart';

const _channel = '11111111-1111-4111-8111-111111111111';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'a channel loads, follows, settles sends, recovers and detaches once left',
    () {
      fakeAsync((async) {
        final relay = FakeRelay();
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        NostrEvent message(String text, int createdAt) => relay.sign(
          kind: EventKind.streamMessage,
          content: text,
          createdAt: createdAt,
          tags: [
            ['h', _channel],
          ],
        );
        relay.seed([message('first', now - 20), message('second', now - 10)]);

        // The relay admits the live REQ only after its access checks.
        final admitted = relay.holdReq();
        final container = ProviderContainer(overrides: relay.overrides);
        addTearDown(container.dispose);
        var messages = container.listen(
          channelMessagesProvider(_channel),
          (_, _) {},
        );
        List<String> timeline() => [
          for (final event in messages.read().requireValue) event.content,
        ];
        Set<String> pending() =>
            container.read(pendingLocalMessagesProvider(_channel)).keys.toSet();
        void settle() => async.elapse(const Duration(milliseconds: 50));
        // The live subscription starts at the second it opens, so live
        // messages are dated from the filter it actually installed.
        int liveSince() =>
            relay.reqs
                    .expand((req) => req.skip(2).cast<Map<String, dynamic>>())
                    .lastWhere(
                      (filter) =>
                          (filter['kinds'] as List).contains(
                            EventKind.streamMessage,
                          ) &&
                          ((filter['#h'] as List?)?.contains(_channel) ??
                              false) &&
                          filter['since'] != null,
                    )['since']
                as int;

        settle();
        expect(
          container.read(relaySessionProvider).status,
          SessionStatus.connected,
        );
        // History waits for the live EOSE, so a message committed before the
        // relay admits the REQ is read, however long ago it was signed.
        expect(relay.queries, isEmpty);
        relay.seed([message('committed as it opened', now - 60)]);
        admitted.complete();
        settle();
        expect(timeline(), ['committed as it opened', 'first', 'second']);
        expect(
          relay.queries,
          hasLength(2),
          reason: 'read the channel window, then its system notices',
        );
        expect(
          relay.reqs.where((req) => (req[1] as String).startsWith('h-')),
          isEmpty,
          reason: 'no fallback to websocket history',
        );

        final since = liveSince();
        relay.deliver(message('from a teammate', since));
        relay.deliver(message('from before the subscription', since - 1));
        settle();
        expect(timeline(), contains('from a teammate'));
        expect(timeline(), isNot(contains('from before the subscription')));

        // Pending until OK, settled by OK alone, one row after the echo.
        final ok = relay.holdOk();
        final echo = relay.holdEcho();
        var sent = false;
        container
            .read(sendMessageProvider)(channelId: _channel, content: 'hello')
            .then((_) => sent = true);
        settle();
        final sentEvent = relay.published.single;
        expect(sentEvent.kind, EventKind.streamMessage);
        expect(sentEvent.pubkey, relay.pubkey);
        expect(sentEvent.getTagValue('h'), _channel);
        expect(pending(), {sentEvent.id});
        expect(timeline(), contains('hello'));

        ok.complete();
        settle();
        expect(sent, isTrue);
        expect(pending(), isEmpty);
        expect(timeline().where((text) => text == 'hello'), hasLength(1));

        echo.complete();
        settle();
        expect(timeline().where((text) => text == 'hello'), hasLength(1));

        // A rejected send leaves no row and is not stored by the relay.
        relay.rejectNext('blocked: not allowed');
        Object? failure;
        container
            .read(sendMessageProvider)(channelId: _channel, content: 'nope')
            .catchError((Object error) => failure = error);
        settle();
        expect(failure, isNotNull);
        expect(pending(), isEmpty);
        expect(timeline(), isNot(contains('nope')));
        expect(relay.stored.map((e) => e.content), isNot(contains('nope')));

        // After a network drop the session reconnects, recovers what it missed
        // and follows the channel again, without duplicating known rows.
        relay.drop();
        relay.seed([message('while offline', since)]);
        async.elapse(const Duration(seconds: 2));
        expect(relay.sockets, hasLength(2));
        expect(timeline(), contains('while offline'));
        relay.deliver(message('after reconnect', liveSince()));
        settle();
        expect(timeline(), contains('after reconnect'));
        expect(timeline().where((text) => text == 'hello'), hasLength(1));

        // A chat left for a while stops following live, typing included;
        // returning shows the cached rows at once and catches up on what
        // arrived meanwhile.
        bool follows({required bool typing}) => relay.liveFilters.any(
          (filters) => filters.any(
            (filter) =>
                ((filter['#h'] as List?)?.contains(_channel) ?? false) &&
                (filter['kinds'] as List).contains(EventKind.typingIndicator) ==
                    typing,
          ),
        );
        bool followsChannel() =>
            follows(typing: false) && follows(typing: true);
        bool followsNothing() =>
            !follows(typing: false) && !follows(typing: true);
        var typing = container.listen(
          channelTypingProvider(_channel),
          (_, _) {},
        );
        settle();
        expect(followsChannel(), isTrue);
        messages.close();
        typing.close();
        async.elapse(const Duration(seconds: 29));
        expect(followsChannel(), isTrue, reason: 'a brief cover keeps it');
        async.elapse(const Duration(seconds: 2));
        expect(followsNothing(), isTrue);
        // A reconnect while it's hidden must not strand it detached.
        relay.drop();
        async.elapse(const Duration(seconds: 2));
        expect(followsNothing(), isTrue);
        relay.deliver(message('while away', liveSince() + 1));
        messages = container.listen(
          channelMessagesProvider(_channel),
          (_, _) {},
        );
        typing = container.listen(channelTypingProvider(_channel), (_, _) {});
        expect(timeline(), contains('after reconnect'));
        settle();
        expect(followsChannel(), isTrue);
        expect(timeline(), contains('while away'));
        expect(timeline().where((text) => text == 'hello'), hasLength(1));
      });
    },
  );

  test('a member removed from an open private channel sees it again once '
      're-added, and a refusal still in force stays', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    fakeAsync((async) {
      final relay = FakeRelay();
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      var version = 0;
      NostrEvent roster({required bool withMe}) => relay.sign(
        kind: 39002,
        createdAt: 1700000000 + ++version,
        tags: [
          ['d', _channel],
          if (withMe) ['p', relay.pubkey],
        ],
      );
      NostrEvent message(String text, int createdAt) => relay.sign(
        kind: EventKind.streamMessage,
        content: text,
        createdAt: createdAt,
        tags: [
          ['h', _channel],
        ],
      );
      NostrEvent notice(int kind) => relay.sign(
        kind: kind,
        tags: [
          ['p', relay.pubkey],
          ['h', _channel],
        ],
      );
      bool channelRead(Map<String, dynamic> filter) =>
          (filter['kinds'] as List).contains(EventKind.streamMessage) &&
          ((filter['#h'] as List?)?.contains(_channel) ?? false) &&
          filter['since'] != null;
      void settle() => async.elapse(const Duration(milliseconds: 50));
      void remove() {
        relay.seed([roster(withMe: false)]);
        // The relay ends live delivery, then refuses the fresh read.
        relay.refuseReq(channelRead, 'restricted: not a channel member');
        relay.closeLive(channelRead, 'restricted: channel access revoked');
        relay.deliver(notice(EventKind.memberRemovedNotification));
        settle();
      }

      relay.seed([
        roster(withMe: true),
        relay.sign(
          kind: 39000,
          createdAt: 1700000000,
          tags: [
            ['d', _channel],
            ['name', 'secret'],
            ['t', 'stream'],
            ['private'],
          ],
        ),
        message('before', now - 20),
      ]);
      final container = ProviderContainer(
        overrides: [
          ...relay.overrides,
          savedPrefsProvider.overrideWithValue(prefs),
        ],
      );
      addTearDown(container.dispose);
      container.listen(channelsProvider, (_, _) {});
      final messages = container.listen(
        channelMessagesProvider(_channel),
        (_, _) {},
      );
      bool refused() {
        final error = messages.read().error;
        return error != null && isRelayChannelAccessDenied(error);
      }

      List<String> timeline() => [
        for (final event in messages.read().requireValue) event.content,
      ];
      settle();
      expect(timeline(), ['before']);
      // The chat page is on screen for the rest of the journey.
      addTearDown(relay.session.registerVisibleChannel(_channel));

      remove();
      expect(refused(), isTrue);
      expect(messages.read().value, isNull);

      // Being added back reads the channel again, with nothing to tap.
      relay.seed([roster(withMe: true), message('while away', now - 10)]);
      relay.deliver(notice(EventKind.memberAddedNotification));
      settle();
      expect(timeline(), ['before', 'while away']);

      // Removed again, and the relay still refuses when a re-add notice
      // arrives: the refusal stays, with no history behind it.
      remove();
      expect(refused(), isTrue);
      relay.refuseReq(channelRead, 'restricted: not a channel member');
      relay.deliver(notice(EventKind.memberAddedNotification));
      settle();
      expect(refused(), isTrue);
      expect(messages.read().value, isNull);

      // That notice spent the refusal, so the next re-add loads again.
      relay.seed([roster(withMe: true)]);
      relay.deliver(notice(EventKind.memberAddedNotification));
      settle();
      expect(timeline(), ['before', 'while away']);
    });
  });

  for (final reconnect in [true, false]) {
    test('a member-added notice for a chat the reader left reads nothing '
        '(${reconnect ? 'after a reconnect' : 'second notice'})', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      fakeAsync((async) {
        final relay = FakeRelay();
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        NostrEvent notice() => relay.sign(
          kind: EventKind.memberAddedNotification,
          tags: [
            ['p', relay.pubkey],
            ['h', _channel],
          ],
        );
        bool forChannel(Map<String, dynamic> filter) =>
            (filter['#h'] as List?)?.contains(_channel) ?? false;
        relay.seed([
          relay.sign(
            kind: 39002,
            createdAt: 1700000001,
            tags: [
              ['d', _channel],
              ['p', relay.pubkey],
            ],
          ),
          relay.sign(
            kind: 39000,
            createdAt: 1700000000,
            tags: [
              ['d', _channel],
              ['name', 'secret'],
              ['t', 'stream'],
              ['private'],
            ],
          ),
          relay.sign(
            kind: EventKind.streamMessage,
            content: 'before',
            createdAt: now - 20,
            tags: [
              ['h', _channel],
            ],
          ),
        ]);
        final container = ProviderContainer(
          overrides: [
            ...relay.overrides,
            savedPrefsProvider.overrideWithValue(prefs),
          ],
        );
        addTearDown(container.dispose);
        container.listen(channelsProvider, (_, _) {});
        final messages = container.listen(
          channelMessagesProvider(_channel),
          (_, _) {},
        );
        async.elapse(const Duration(milliseconds: 50));
        expect(messages.read().requireValue, hasLength(1));
        final release = relay.session.registerVisibleChannel(_channel);
        expect(relay.session.showsChannel(_channel), isTrue);

        // The reader leaves the chat; its live subscription detaches.
        messages.close();
        release();
        async.elapse(const Duration(seconds: 31));
        if (reconnect) {
          relay.drop();
          async.elapse(const Duration(seconds: 2));
        }
        int reqs() => relay.reqs
            .where(
              (r) => r
                  .skip(2)
                  .cast<Map<String, dynamic>>()
                  .any(
                    (f) =>
                        forChannel(f) &&
                        (f['kinds'] as List).contains(EventKind.streamMessage),
                  ),
            )
            .length;
        int queries() =>
            relay.queries.where((filters) => filters.any(forChannel)).length;
        final reqsBefore = reqs();
        final queriesBefore = queries();
        for (var i = 0; i < 2; i++) {
          relay.deliver(notice());
          async.elapse(const Duration(seconds: 1));
        }
        expect((reqs() - reqsBefore, queries() - queriesBefore), (0, 0));
      });
    });
  }
}
