import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:buzz/shared/push/android_push_wake.dart';
import 'package:buzz/shared/push/push_avatar_cache.dart';
import 'package:buzz/shared/push/push_wake_resolver.dart';
import 'package:buzz/shared/push/push_wake_runner.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../../helpers/push_wake_fixture.dart';

void main() {
  late Directory directory;
  late PushWakeFixture fixture;

  setUp(() {
    directory = Directory.systemTemp.createTempSync('android-push-wake-');
    fixture = PushWakeFixture(directory);
  });
  tearDown(() => directory.deleteSync(recursive: true));

  group('the wake the native handler receives', () {
    test('keeps two senders with one name apart', () async {
      final relay = fixture.addCommunity();
      final room = relay.channel();
      final picture =
          'data:image/png;base64,${base64.encode(utf8.encode('png'))}';
      final pictured = relay.person('Alex', picture: picture);
      final other = relay.person('Alex');
      final avatar = Uint8List.fromList(utf8.encode('thumb:png'));
      await PushAvatarCache(
        fixture.avatarDirectory(relay.community),
      ).write(picture, avatar);
      relay.message(room, pictured, 'one', mention: relay.me);
      relay.message(room, other, 'two', mention: relay.me);

      final payload = await PushWakeChannelHandler(
        PushWakeRunner((_, _) => fixture.wake()),
      ).wake();

      final keys = {
        for (final n in payload['notifications']! as List)
          (n as Map)['body']: n['senderKey'],
      };
      expect(keys, {
        'one': '${relay.communityId}:${pictured.pubkey}',
        'two': '${relay.communityId}:${other.pubkey}',
      });
      expect(payload['avatars'], {keys['one']: avatar});
    });

    test('carries each notification with where its tap leads', () async {
      final relay = fixture.addCommunity();
      final room = relay.channel();
      // The sender's saved picture goes to the handler once for all of the
      // sender's notifications.
      final picture =
          'data:image/png;base64,${base64.encode(utf8.encode('png'))}';
      final friend = relay.person('Friend', picture: picture);
      final avatar = Uint8List.fromList(utf8.encode('thumb:png'));
      await PushAvatarCache(
        fixture.avatarDirectory(relay.community),
      ).write(picture, avatar);
      final dm = relay.dmChannel();
      final mention = relay.message(room, friend, 'look', mention: relay.me);
      final direct = relay.message(dm, friend, 'hello');
      final handler = PushWakeChannelHandler(
        PushWakeRunner((_, _) => fixture.wake()),
      );

      final payload = await handler.wake();

      expect(payload['incomplete'], isFalse);
      expect(payload['failedCommunityIds'], isEmpty);
      final senderKey = '${relay.communityId}:${friend.pubkey}';
      expect(payload['avatars'], {senderKey: avatar});
      expect(payload['notifications'], [
        {
          'eventId': direct.id,
          'createdAtMillis': direct.createdAt * 1000,
          'title': 'Friend',
          'body': 'hello',
          'conversationId': '${relay.communityId}:${dm.id}',
          'category': 'directMessage',
          'target': {
            'communityId': relay.communityId,
            'channelId': dm.id,
            'eventId': direct.id,
          },
          'senderKey': senderKey,
        },
        {
          'eventId': mention.id,
          'createdAtMillis': mention.createdAt * 1000,
          'title': 'Friend',
          'body': 'look',
          'conversationId': '${relay.communityId}:${room.id}',
          'conversationTitle': '#${room.name}',
          'category': 'mention',
          'target': {
            'communityId': relay.communityId,
            'channelId': room.id,
            'eventId': mention.id,
          },
          'senderKey': senderKey,
        },
      ]);
    });

    test('reports a wake that could not read every community', () async {
      final relay = fixture.addCommunity();
      relay.unreachable = true;
      final handler = PushWakeChannelHandler(
        PushWakeRunner((_, _) => fixture.wake()),
      );

      final payload = await handler.wake();

      expect(payload['notifications'], isEmpty);
      expect(payload['incomplete'], isTrue);
      expect(payload['failedCommunityIds'], [relay.communityId]);
      expect(payload['unreported'], isFalse);
      // Only a busy relay keeps the generic beside named notifications.
      expect(payload['relayBusy'], isFalse);

      // A wake that read another community still names the one it could not,
      // so the handler keeps a generic notification that waits on it.
      final reachable = fixture.addCommunity();
      reachable.message(
        reachable.dmChannel(),
        reachable.person('Friend'),
        'hello',
      );
      final partial = await handler.wake();
      expect(
        [for (final n in partial['notifications']! as List) (n as Map)['body']],
        ['hello'],
      );
      expect(partial['incomplete'], isTrue);
      expect(partial['failedCommunityIds'], [relay.communityId]);

      // A wake that failed before it looked anywhere can't name what it
      // missed: incomplete, with no community named.
      final interrupted = await PushWakeChannelHandler(
        PushWakeRunner(
          (_, _) async =>
              const PushWakeResult(notifications: [], interrupted: true),
        ),
      ).wake();
      expect(interrupted['incomplete'], isTrue);
      expect(interrupted['failedCommunityIds'], isEmpty);

      // A message the wake lost track of is reported too, so the handler
      // shows its generic notification beside any named ones.
      final lost = await PushWakeChannelHandler(
        PushWakeRunner(
          (_, _) async =>
              const PushWakeResult(notifications: [], unreported: true),
        ),
      ).wake();
      expect(lost['unreported'], isTrue);
    });

    test('reports a relay too busy to answer beside named ones', () async {
      final busy = fixture.addCommunity();
      busy.message(busy.dmChannel(), busy.person('Friend'), 'hello');
      busy.hostileResponse = () =>
          http.Response('{"error":"database unavailable"}', 503);
      final reachable = fixture.addCommunity();
      reachable.message(reachable.dmChannel(), reachable.person('Other'), 'hi');
      final handler = PushWakeChannelHandler(
        PushWakeRunner((_, _) => fixture.wake()),
      );

      final payload = await handler.wake();

      expect(
        [for (final n in payload['notifications']! as List) (n as Map)['body']],
        ['hi'],
      );
      expect(payload['incomplete'], isTrue);
      expect(payload['relayBusy'], isTrue);
    });

    test(
      'gives a wake that arrives mid-run no notifications of its own',
      () async {
        final relay = fixture.addCommunity();
        final dm = relay.dmChannel();
        final friend = relay.person('Friend');
        relay.message(dm, friend, 'hello');
        final hold = Completer<void>();
        relay.hold = hold;
        final handler = PushWakeChannelHandler(
          PushWakeRunner((_, _) => fixture.wake()),
        );

        final first = handler.wake();
        final second = handler.wake();
        hold.complete();
        final payloads = await Future.wait([first, second]);

        expect((payloads[0]['notifications'] as List), hasLength(1));
        expect(payloads[1], joinedWake);

        // The first pass reads one community and not another, and a second
        // wake joins the run. What the run can say then depends on whether
        // that wake was looked up.
        final down = fixture.addCommunity()..unreachable = true;
        final partial = PushWakeResult(
          notifications: const [],
          failedCommunityIds: [down.communityId],
        );
        for (final (name, minimumPass, rerun, passes, named) in [
          // The rerun reads the same community and fails on the same one, so
          // the run still names it.
          (
            'a rerun that completes',
            Duration.zero,
            () => fixture.wake(),
            2,
            [down.communityId],
          ),
          // Too little of the budget is left for a rerun, so the second wake
          // was never looked up. Its message may be in the community the
          // first pass read: naming only the other would say that one was.
          ('no rerun', const Duration(minutes: 1), null, 1, const <String>[]),
          // The rerun fails before it looks anywhere.
          (
            'a rerun that throws',
            Duration.zero,
            () => Future<PushWakeResult>.error(StateError('no storage')),
            2,
            const <String>[],
          ),
        ]) {
          final firstPass = Completer<PushWakeResult>();
          var pass = 0;
          final cutShort = PushWakeChannelHandler(
            PushWakeRunner(
              (_, _) => pass++ == 0 ? firstPass.future : rerun!(),
              minimumPass: minimumPass,
            ),
          );
          final started = cutShort.wake();
          final joined = cutShort.wake();
          firstPass.complete(partial);
          final payload = await started;

          expect(pass, passes, reason: name);
          expect(await joined, joinedWake, reason: name);
          expect(payload['incomplete'], isTrue, reason: name);
          expect(payload['failedCommunityIds'], named, reason: name);
        }
      },
    );

    test('after a run ends, the next wake gets its own result', () async {
      final relay = fixture.addCommunity();
      final dm = relay.dmChannel();
      final friend = relay.person('Friend');
      final handler = PushWakeChannelHandler(
        PushWakeRunner((_, _) => fixture.wake()),
      );
      relay.message(dm, friend, 'one');
      expect((await handler.wake())['notifications'] as List, hasLength(1));

      relay.message(dm, friend, 'two', age: const Duration(minutes: 4));
      final next = await handler.wake();

      expect(
        [for (final n in next['notifications'] as List) (n as Map)['body']],
        ['two'],
      );
    });

    test('a run looks up no longer than the handler has left', () async {
      fixture.addCommunity();
      final budgets = <Duration>[];
      final handler = PushWakeChannelHandler(
        PushWakeRunner((timeouts, _) {
          budgets.add(timeouts.total);
          return fixture.wake(timeouts: timeouts);
        }),
      );
      // A slow engine start leaves less than the runner's own budget; a sent
      // time past it, a missing one, or one already spent fall back to the
      // budget, or to nothing.
      for (final (arguments, expected) in [
        ({'remainingMillis': 1200}, const Duration(milliseconds: 1200)),
        ({'remainingMillis': 60000}, const Duration(seconds: 5)),
        (null, const Duration(seconds: 5)),
        ({'remainingMillis': -5}, Duration.zero),
      ]) {
        budgets.clear();
        await handler.wake(remaining: wakeRemaining(arguments));
        // The pass gets what is left of the run's budget, a hair under it.
        expect(
          (expected - budgets.single).inMilliseconds,
          inInclusiveRange(0, 100),
          reason: '$arguments',
        );
      }
    });
  });

  test('each pass knows how long until the generic notification', () async {
    fixture.addCommunity();
    final generics = <Duration?>[];
    final handler = PushWakeChannelHandler(
      PushWakeRunner((timeouts, _) {
        generics.add(timeouts.untilGeneric);
        return fixture.wake(timeouts: timeouts);
      }),
    );
    for (final (arguments, expected) in [
      ({'genericMillis': 1500}, const Duration(milliseconds: 1500)),
      ({'genericMillis': -5}, Duration.zero),
      (<String, Object?>{}, null),
    ]) {
      generics.clear();
      await handler.wake(untilGeneric: wakeUntilGeneric(arguments));
      final sent = generics.single;
      if (expected == null) {
        expect(sent, isNull);
      } else {
        expect(
          (expected - sent!).inMilliseconds,
          inInclusiveRange(0, 100),
          reason: '$arguments',
        );
      }
    }
  });

  test('a busy relay stays reported until a rerun reads everything', () async {
    Future<bool> busyAfterRerun(PushWakeResult rerun) async {
      final busy = Completer<PushWakeResult>();
      final passes = [busy.future, Future.value(rerun)];
      var pass = 0;
      final runner = PushWakeRunner((_, _) => passes[pass++]);
      final run = runner.wake();
      // A wake that arrives during the first pass coalesces into a rerun.
      unawaited(runner.wake());
      busy.complete(
        const PushWakeResult(
          notifications: [],
          failedCommunityIds: ['a'],
          relayBusy: true,
        ),
      );
      final result = await run;
      expect(pass, 2);
      return result.relayBusy;
    }

    // The rerun timed out on the busy community, or could not load the
    // community list, so it never read it again.
    expect(
      await busyAfterRerun(
        const PushWakeResult(notifications: [], failedCommunityIds: ['a']),
      ),
      isTrue,
    );
    expect(
      await busyAfterRerun(
        const PushWakeResult(notifications: [], interrupted: true),
      ),
      isTrue,
    );
    // The rerun read everything, so nothing is waiting.
    expect(
      await busyAfterRerun(const PushWakeResult(notifications: [])),
      isFalse,
    );
  });

  test('a run knows what the user dismissed with the generic '
      'notification, and where the app took it over', () async {
    fixture.addCommunity();
    final told = <PushWakeWithheld?>[];
    final handler = PushWakeChannelHandler(
      PushWakeRunner((timeouts, withheld) {
        told.add(withheld);
        return fixture.wake(timeouts: timeouts, withheld: withheld);
      }),
    );
    final through = pushWakeClock.subtract(const Duration(minutes: 4));
    final millis = through.millisecondsSinceEpoch;
    final seen = pushWakeClock.subtract(const Duration(minutes: 3));
    final seenMillis = seen.millisecondsSinceEpoch;
    // The communities the dismissal names, or null when the arguments name
    // no dismissal, and the communities the app took over in. Arguments
    // that are not what the handler sends name neither, so no notification
    // is withheld on a guess, and a run told of neither is told nothing.
    for (final (arguments, communities, seenThrough)
        in <(Object?, Set<String>?, Map<String, DateTime>)>[
          (
            {
              'dismissedThroughMillis': millis,
              'dismissedCommunityIds': ['community-1', 'community-0'],
            },
            {'community-0', 'community-1'},
            {},
          ),
          // One that could not say which communities it waited on.
          (
            {
              'dismissedThroughMillis': millis,
              'dismissedCommunityIds': <String>[],
            },
            <String>{},
            {},
          ),
          ({'remainingMillis': 4000}, null, {}),
          (null, null, {}),
          ({'dismissedThroughMillis': millis}, null, {}),
          (
            {
              'dismissedThroughMillis': '$millis',
              'dismissedCommunityIds': <String>[],
            },
            null,
            {},
          ),
          (
            {
              'dismissedThroughMillis': millis,
              'dismissedCommunityIds': ['community-0', 7],
            },
            null,
            {},
          ),
          (
            {
              'dismissedCommunityIds': ['community-0'],
            },
            null,
            {},
          ),
          // The app took the notification over in two communities.
          (
            {
              'seenThroughMillis': {
                'community-0': seenMillis,
                'community-1': millis,
              },
            },
            null,
            {'community-0': seen, 'community-1': through},
          ),
          // And the user dismissed one beside that. Either is read
          // whatever the other is.
          (
            {
              'dismissedThroughMillis': millis,
              'dismissedCommunityIds': ['community-1'],
              'seenThroughMillis': {'community-0': seenMillis},
            },
            {'community-1'},
            {'community-0': seen},
          ),
          (
            {
              'dismissedThroughMillis': millis,
              'seenThroughMillis': {'community-0': seenMillis},
            },
            null,
            {'community-0': seen},
          ),
          (
            {
              'dismissedThroughMillis': millis,
              'dismissedCommunityIds': <String>[],
              'seenThroughMillis': ['community-0'],
            },
            <String>{},
            {},
          ),
          ({'seenThroughMillis': <String, int>{}}, null, {}),
          ({'seenThroughMillis': seenMillis}, null, {}),
          (
            {
              'seenThroughMillis': {
                'community-0': seenMillis,
                'community-1': '$millis',
              },
            },
            null,
            {},
          ),
          (
            {
              'seenThroughMillis': {'community-0': seenMillis, 7: millis},
            },
            null,
            {},
          ),
        ]) {
      told.clear();
      await handler.wake(withheld: wakeWithheld(arguments));
      final sent = told.single;
      if (communities == null && seenThrough.isEmpty) {
        expect(sent, isNull, reason: '$arguments');
        continue;
      }
      expect(sent!.seenThrough, seenThrough, reason: '$arguments');
      if (communities == null) {
        expect(sent.dismissed, isNull, reason: '$arguments');
      } else {
        expect(sent.dismissed!.through, through, reason: '$arguments');
        expect(sent.dismissed!.communityIds, communities, reason: '$arguments');
      }
    }
  });

  test('a wake sends the relay the headers the community needs', () async {
    final relay = fixture.addCommunity();
    final dm = relay.dmChannel();
    relay.message(dm, relay.person('Friend'), 'hello');
    final seen = <String?>[];
    final client = MockClient((request) async {
      seen.add(request.headers['Nostr-Federated-Identity']);
      return relay.handle(request);
    });
    final asked = <String>[];

    final result = await resolvePushWake(
      store: fixture.openStore(),
      loadCommunities: () async => [relay.community],
      httpClient: client,
      relayHeaders: (community) async {
        asked.add(community.id);
        return {'Nostr-Federated-Identity': 'Bearer assertion'};
      },
      now: () => pushWakeClock,
    );

    expect(result.notifications, hasLength(1));
    // Once for the wake, whichever queries follow.
    expect(asked, [relay.communityId]);
    expect(seen, isNotEmpty);
    expect(seen.toSet(), {'Bearer assertion'});
  });

  test(
    'a community whose headers cannot be read is reported incomplete',
    () async {
      final refused = fixture.addCommunity();
      refused.message(refused.dmChannel(), refused.person('Friend'), 'hello');
      final reachable = fixture.addCommunity();
      final other = reachable.dmChannel();
      reachable.message(other, reachable.person('Other'), 'hi');

      final result = await resolvePushWake(
        store: fixture.openStore(),
        loadCommunities: () async => [refused.community, reachable.community],
        httpClient: fixture.client,
        relayHeaders: (community) async => community.id == refused.communityId
            ? throw StateError('no session')
            : const {},
        now: () => pushWakeClock,
      );

      expect(result.failedCommunityIds, [refused.communityId]);
      expect([for (final n in result.notifications) n.body], ['hi']);
    },
  );
}
