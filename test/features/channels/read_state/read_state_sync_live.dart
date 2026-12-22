part of 'read_state_sync_test.dart';

extension on _SyncFixture {
  void liveTests() {
    group('thread follows', () {
      test(
        'a complete snapshot drops a peer coordinate its owner deleted',
        () async {
          final phone = await device('phone');
          final desktop = await device('desktop');
          expect(await desktop.setThreadFollow(channel, root, false), isTrue);
          await sync(desktop, phone);
          final key = threadFollowKey(channel, root);
          expect(phone.threadFollows[key]?.follow, isFalse);

          // The desktop's installation retires its own coordinate.
          relay.retained.removeWhere(
            (d, _) => d.startsWith(threadFollowsDTagPrefix),
          );
          // Only a complete read proves deletion.
          await reconnect(phone);
          expect(phone.threadFollows.containsKey(key), isTrue);
          clock += readStateCompleteReadInterval.inSeconds;
          await reconnect(phone);

          expect(phone.threadFollows.containsKey(key), isFalse);
          // Nor does a restart bring the cached choice back.
          relay.offline = true;
          final restarted = await device('phone');
          expect(restarted.threadFollows.containsKey(key), isFalse);
        },
      );

      test('a follow on one device reaches the other', () async {
        final phone = await device('phone');
        final desktop = await device('desktop');
        expect(await phone.setThreadFollow(channel, root, true), isTrue);
        await sync(phone, desktop);

        expect(desktop.threadFollows[threadFollowKey(channel, root)], (
          follow: true,
          at: clock,
        ));
        expect(desktop.threadFollowsIncomplete, isFalse);
      });

      test('a newer unfollow on another device wins, and a same-second tie '
          'resolves to unfollow', () async {
        final phone = await device('phone');
        final desktop = await device('desktop');
        final key = threadFollowKey(channel, root);
        phone.setThreadFollow(channel, root, true);
        clock++;
        desktop.setThreadFollow(channel, root, false);
        await sync(phone, desktop);
        await sync(desktop, phone);
        expect(phone.threadFollows[key]!.follow, isFalse);

        // Same second, opposite choices.
        clock++;
        phone.setThreadFollow(channel, root, true);
        desktop.setThreadFollow(channel, root, false);
        await sync(phone, desktop);
        await sync(desktop, phone);
        expect(phone.threadFollows[key]!.follow, isFalse);
        expect(desktop.threadFollows[key]!.follow, isFalse);
      });

      test('a legacy import at at = 0 never beats a real choice', () async {
        final phone = await device('phone');
        final desktop = await device('desktop');
        final key = threadFollowKey(channel, root);
        desktop.setThreadFollow(channel, root, false);
        await sync(desktop, phone);

        // Already synced: settled without writing.
        expect(await phone.importLegacyFollows({key: true}), {key});
        expect(phone.threadFollows[key]!.follow, isFalse);

        final other = threadFollowKey(channel, 'e' * 64);
        expect(await phone.importLegacyFollows({other: true}), {other});
        expect(phone.threadFollows[other], (follow: true, at: 0));
      });

      test('a backward clock still publishes a newer event', () async {
        final phone = await device('phone');
        phone.setThreadFollow(channel, root, true);
        await phone.flush();
        final first = relay.followEvents().single.createdAt;

        clock -= 3600;
        phone.setThreadFollow(channel, root, false);
        await phone.flush();

        final second = relay.followEvents().single;
        expect(second.createdAt, greaterThan(first));
        expect(
          decodeThreadFollowsBlob(
            crypto.decrypt(second.content),
          )!.choices[threadFollowKey(channel, root)],
          (follow: false, at: clock),
        );
      });

      test('a failed publication is retried after restart', () async {
        final phone = await device('phone');
        relay.failNext = true;
        phone.setThreadFollow(channel, root, true);
        await phone.flush();
        expect(phone.syncError, isNotNull);
        phone.dispose(flushPending: false);

        final restarted = await device('phone');
        await restarted.flush();
        expect(restarted.syncError, isNull);
        expect(
          decodeThreadFollowsBlob(
            crypto.decrypt(relay.followEvents().single.content),
          )!.choices.keys,
          [threadFollowKey(channel, root)],
        );
      });

      test('an unreadable follow coordinate leaves state incomplete', () async {
        final phone = await device('phone');
        relay.retained['thread-follows:${'f' * 32}'] = NostrEvent(
          id: 'x',
          pubkey: keys.public,
          createdAt: clock,
          kind: EventKind.readState,
          tags: [
            ['d', 'thread-follows:${'f' * 32}'],
            ['t', threadFollowsTag],
          ],
          content: crypto.encrypt('{"v":2}'),
          sig: 'sig',
        );
        await reconnect(phone);
        expect(phone.threadFollowsIncomplete, isTrue);
      });
    });

    group('live event authentication', () {
      final key = threadFollowKey(channel, root);
      final stranger = nostr.Keys.generate();

      /// The forgeries a relay could send in place of [event]: altered
      /// content, a stolen signature, another author, and another kind.
      List<NostrEvent> forgeries(NostrEvent event, NostrEvent other) => [
        NostrEvent.fromJson({...event.toJson(), 'content': other.content}),
        NostrEvent.fromJson({...event.toJson(), 'sig': other.sig}),
        signedBy(stranger, event),
        signedBy(keys, NostrEvent.fromJson({...event.toJson(), 'kind': 1})),
      ];

      /// What [publish] put on the relay, withheld so only live delivery
      /// brings it to the next device.
      Future<NostrEvent> withheld(Future<void> Function() publish) async {
        final before = Map.of(relay.retained);
        await publish();
        final [d] = [
          for (final MapEntry(:key, :value) in relay.retained.entries)
            if (before[key]?.id != value.id) key,
        ];
        return relay.retained.remove(d)!;
      }

      test('a forged live follow is ignored, and does not displace a later '
          'valid one or the state it set', () async {
        final desktop = await device('desktop');
        final follow = await withheld(() async {
          await desktop.setThreadFollow(channel, root, true);
          await desktop.flush();
        });
        clock += 10;
        final unfollow = await withheld(() async {
          await desktop.setThreadFollow(channel, root, false);
          await desktop.flush();
        });

        final phone = await device('phone');
        forgeries(follow, unfollow).forEach(relay.deliver);
        expect(phone.threadFollows[key], isNull);
        relay.deliver(follow);
        expect(phone.threadFollows[key]!.follow, isTrue);
        forgeries(unfollow, follow).forEach(relay.deliver);
        expect(phone.threadFollows[key]!.follow, isTrue);
        relay.deliver(unfollow);
        expect(phone.threadFollows[key]!.follow, isFalse);
      });

      test('a forged live unread record is ignored, and does not displace a '
          'later valid one or the mark it set', () async {
        final desktop = await device('desktop');
        desktop.markContextRead(channel, clock - 100);
        await desktop.flush();
        final mark = await withheld(() async {
          expect(desktop.markChannelUnread(channel), isTrue);
          await desktop.flush();
        });
        clock += 10;
        final clear = await withheld(() async {
          desktop.clearChannelOverride(channel);
          await desktop.flush();
        });

        final phone = await device('phone');
        forgeries(mark, clear).forEach(relay.deliver);
        expect(phone.activeChannelOverrides, isEmpty);
        relay.deliver(mark);
        expect(phone.activeChannelOverrides, {channel});
        forgeries(clear, mark).forEach(relay.deliver);
        expect(phone.activeChannelOverrides, {channel});
        relay.deliver(clear);
        expect(phone.activeChannelOverrides, isEmpty);
      });
    });

    group('sync seams', () {
      final key = threadFollowKey(channel, root);
      final slot = 'b' * 32;
      NostrEvent peerFollow(bool follow, int at, {String? content}) =>
          _followEvent(
            crypto: crypto,
            keys: keys,
            slot: slot,
            choices: {key: (follow: follow, at: at)},
            createdAt: at,
            content: content,
          );

      test('a stale follow delivery never replaces a newer head, in either '
          'order', () async {
        final phone = await device('phone');
        final older = peerFollow(true, clock - 20);
        final newer = peerFollow(false, clock - 10);
        relay
          ..deliver(newer)
          ..deliver(older);
        expect(phone.threadFollows[key]!.follow, isFalse);

        final desktop = await device('desktop');
        relay
          ..deliver(older)
          ..deliver(newer);
        expect(desktop.threadFollows[key]!.follow, isFalse);

        // A stale unreadable event does not hide its readable successor.
        relay.deliver(peerFollow(true, clock - 30, content: '{"v":2}'));
        expect(desktop.threadFollowsIncomplete, isFalse);
        expect(desktop.threadFollows[key]!.follow, isFalse);
      });

      test(
        'restoring an older journal keeps a newer accepted choice',
        () async {
          final phone = await device('phone');
          phone.setThreadFollow(channel, root, true);
          await phone.flush();
          final backup = {
            for (final name in prefs.getKeys()) name: prefs.getString(name),
          };
          clock += 10;
          phone.setThreadFollow(channel, root, false);
          await phone.flush();
          phone.dispose(flushPending: false);
          for (final MapEntry(:key, :value) in backup.entries) {
            if (value != null) await prefs.setString(key, value);
          }

          final restored = await device('phone');
          await restored.flush();
          expect(restored.threadFollows[key], (follow: false, at: clock));
          expect(
            decodeThreadFollowsBlob(
              crypto.decrypt(relay.followEvents().single.content),
            )!.choices[key],
            (follow: false, at: clock),
          );
        },
      );

      test('restoring a backup taken before a send keeps the newer accepted '
          'choice', () async {
        final phone = await device('phone');
        clock += 10;
        phone.setThreadFollow(channel, root, true);
        await phone.flush();
        clock += 10;
        phone.setThreadFollow(channel, root, false);
        await Future<void>.delayed(Duration.zero);
        final backup = {
          for (final name in prefs.getKeys()) name: prefs.getString(name),
        };
        await phone.flush();
        clock += 10;
        phone.setThreadFollow(channel, root, true);
        await phone.flush();
        phone.dispose(flushPending: false);
        for (final MapEntry(:key, :value) in backup.entries) {
          if (value != null) await prefs.setString(key, value);
        }

        final restored = await device('phone');
        restored.markContextRead(channel, clock - 1);
        await restored.flush();
        final accepted = (follow: true, at: clock);
        expect(
          decodeThreadFollowsBlob(
            crypto.decrypt(relay.followEvents().single.content),
          )!.choices[key],
          accepted,
        );
        expect((await device('reader')).threadFollows[key], accepted);
      });

      test('an unreadable head is decoded again after a restart', () async {
        final phone = await device('phone');
        phone.setThreadFollow(channel, root, true);
        await phone.flush();
        final own = relay.followEvents().single;
        final ownSlot = threadFollowsSlotOf(own)!;
        NostrEvent unreadable(String slot) => NostrEvent(
          id: 'unreadable-$slot',
          pubkey: keys.public,
          createdAt: clock + 5,
          kind: EventKind.readState,
          tags: [
            ['d', '$threadFollowsDTagPrefix$slot'],
            ['t', threadFollowsTag],
          ],
          content: crypto.encrypt('{"v":2}'),
          sig: 'sig',
        );
        relay.retained['$threadFollowsDTagPrefix$ownSlot'] = unreadable(
          ownSlot,
        );
        relay.retained['${threadFollowsDTagPrefix}peer'] = unreadable(slot);
        await reconnect(phone);
        expect(phone.threadFollowsIncomplete, isTrue);
        phone.dispose(flushPending: false);

        final restarted = await device('phone');
        expect(restarted.threadFollowsIncomplete, isTrue);
        clock += 10;
        restarted.setThreadFollow(channel, 'c' * 64, true);
        await restarted.flush();
        expect(
          relay.retained['$threadFollowsDTagPrefix$ownSlot']!.id,
          'unreadable-$ownSlot',
        );
      });

      test('an unreadable peer head alone keeps follows incomplete after a '
          'restart', () async {
        final phone = await device('phone');
        relay.retained['${threadFollowsDTagPrefix}peer'] = NostrEvent(
          id: 'unreadable-peer',
          pubkey: keys.public,
          createdAt: clock,
          kind: EventKind.readState,
          tags: [
            ['d', '$threadFollowsDTagPrefix$slot'],
            ['t', threadFollowsTag],
          ],
          content: crypto.encrypt('{"v":2}'),
          sig: 'sig',
        );
        await reconnect(phone);
        expect(phone.threadFollowsIncomplete, isTrue);
        phone.dispose(flushPending: false);

        relay.offline = true;
        final restarted = await device('phone');
        expect(restarted.threadFollowsIncomplete, isTrue);
        relay.offline = false;
        await reconnect(restarted);
        expect(restarted.threadFollowsIncomplete, isTrue);
      });

      test('a choice made before a retry is sent after it', () async {
        final phone = await device('phone');
        relay.failNext = true;
        phone.setThreadFollow(channel, root, true);
        await phone.flush();
        clock++;
        phone.setThreadFollow(channel, root, false);
        await phone.flush();

        expect(
          decodeThreadFollowsBlob(
            crypto.decrypt(relay.followEvents().single.content),
          )!.choices[key],
          (follow: false, at: clock),
        );
      });

      test('peer follow choices survive an offline restart', () async {
        final desktop = await device('desktop');
        final other = threadFollowKey(channel, 'c' * 64);
        desktop.setThreadFollow(channel, root, true);
        desktop.setThreadFollow(channel, 'c' * 64, false);
        final phone = await device('phone');
        await sync(desktop, phone);
        phone.dispose(flushPending: false);

        relay.offline = true;
        final restarted = await device('phone');
        expect(restarted.threadFollows[key]!.follow, isTrue);
        expect(restarted.threadFollows[other]!.follow, isFalse);
      });

      test(
        'an older build replays the journal without a follow event',
        () async {
          final phone = await device('phone');
          relay.failNext = true;
          phone.setThreadFollow(channel, root, true);
          await phone.flush();
          final journal = [
            for (final name in prefs.getKeys())
              if (prefs.getString(name) case final raw?
                  when raw.contains('"followPending"'))
                jsonDecode(raw) as Map<String, dynamic>,
          ].single;
          expect(journal['followPending'] as Map, isNotEmpty);
          // The older build decodes every `pending` entry as read state.
          for (final event in (journal['pending'] as Map).values) {
            final content = NostrEvent.fromJson(
              Map<String, dynamic>.from(event as Map),
            ).content;
            expect(decodeReadStateBlob(crypto.decrypt(content)), isNotNull);
          }
        },
      );

      test(
        'a retained v2 unread packet never enters the v1 `pending` field',
        () async {
          final phone = await device('phone');
          await phone.flush();
          relay.failNext = true;
          expect(phone.markChannelUnread(channel), isTrue);
          await phone.flush();
          final name = [
            for (final name in prefs.getKeys())
              if (prefs.getString(name) case final raw?
                  when raw.contains('"unreadPending"'))
                name,
          ].single;
          Map<String, dynamic> journal() =>
              jsonDecode(prefs.getString(name)!) as Map<String, dynamic>;
          expect(journal()['unreadPending'] as Map, isNotEmpty);
          // The older build decodes every `pending` entry as read state.
          for (final event in (journal()['pending'] as Map).values) {
            final content = NostrEvent.fromJson(
              Map<String, dynamic>.from(event as Map),
            ).content;
            expect(decodeReadStateBlob(crypto.decrypt(content)), isNotNull);
          }
          // A journal from before the field: the v2 packet sits in `pending`.
          phone.dispose(flushPending: false);
          final legacy = journal();
          final v2 = Map.of(legacy['unreadPending'] as Map);
          legacy['pending'] = {
            ...legacy['pending'] as Map,
            ...legacy['unreadPending'] as Map,
          };
          legacy.remove('unreadPending');
          await prefs.setString(name, jsonEncode(legacy));
          relay.offline = true;
          final restarted = await device('phone');
          await restarted.flush();
          expect(journal()['unreadPending'], v2);
          for (final key in v2.keys) {
            expect(journal()['pending'] as Map, isNot(contains(key)));
          }
        },
      );

      test(
        'an overfull merged primary still publishes reads and follows',
        () async {
          for (var peer = 0; peer < 3; peer++) {
            relay.retained['read-state-unread-v2:peer$peer'] = _readStateEvent(
              unread: true,
              keys: keys,
              crypto: crypto,
              clientId: 'peer$peer',
              slot: 'peer$peer',
              contexts: {
                for (var index = 0; index < 160; index++)
                  for (final id in ['$peer-$index'.padLeft(36, '0')]) ...{
                    id: clock - 100,
                    'ov_s:$id': clock - 90,
                    'ov_c:$id': 0,
                    'ov_b:$id': clock - 100,
                  },
              },
              createdAt: clock - 50,
            );
          }
          final phone = await device('phone');
          expect(phone.activeChannelOverrides, hasLength(480));
          expect(phone.markChannelUnread(channel), isFalse);
          phone.markContextRead(channel, clock - 1);
          phone.setThreadFollow(channel, root, true);
          await phone.flush();

          expect(phone.syncError, isNull);
          final desktop = await device('desktop');
          expect(desktop.getEffectiveTimestamp(channel), clock - 1);
          expect(desktop.threadFollows[key]!.follow, isTrue);
        },
      );

      test(
        'an overfull fallback publishes a dead own group as a tombstone',
        () async {
          final phone = await device('phone');
          phone.markContextRead(channel, clock - 100);
          final marked = clock;
          expect(phone.markChannelUnread(channel), isTrue);
          await phone.flush();
          await overfill();
          await reconnect(phone);

          phone.markContextRead(channel, clock - 1);
          await phone.flush();
          final own = ownUnread(phone);
          expect(own[channel], clock - 1);
          expect(own.containsKey('ov_s:$channel'), isFalse);
          expect(own['ov_c:$channel'], marked);
        },
      );

      test('a clear the primary cannot carry, or an exhausted counter, '
          'fails visibly', () async {
        final phone = await device('phone');
        phone.markContextRead(channel, clock - 100);
        expect(phone.markChannelUnread(channel), isTrue);
        await phone.flush();
        await overfill();
        await reconnect(phone);
        expect(phone.clearChannelOverride(channel), isFalse);
        expect(phone.syncError, isNotNull);
        expect(phone.activeChannelOverrides, contains(channel));

        relay.retained.clear();
        final other = 'f' * 36;
        // A peer stamped 10 minutes ahead: within the deferral bound, but no
        // later stamp can be allocated within a minute of this clock.
        relay.retained['read-state-unread-v2:max'] = _readStateEvent(
          unread: true,
          keys: keys,
          crypto: crypto,
          clientId: 'max',
          slot: 'max',
          contexts: {
            other: clock - 100,
            'ov_s:$other': clock + 600,
            'ov_c:$other': 0,
            'ov_b:$other': clock - 100,
          },
          createdAt: clock - 50,
        );
        final desktop = await device('desktop');
        expect(desktop.clearChannelOverride(other), isFalse);
        expect(desktop.syncError, isNotNull);
        expect(desktop.activeChannelOverrides, {other});
      });

      test('a failed clear stays reported until a clear succeeds', () async {
        final phone = await device('phone');
        phone.markContextRead(channel, clock - 100);
        expect(phone.markChannelUnread(channel), isTrue);
        await phone.flush();
        await overfill();
        await reconnect(phone);
        expect(phone.clearChannelOverride(channel), isFalse);

        // Unrelated syncing, with nothing else to send, does not hide it.
        await phone.flush();
        await reconnect(phone);
        await phone.flush();
        expect(phone.syncError, isNotNull);
        expect(phone.activeChannelOverrides, contains(channel));
      });

      test('a live peer group schedules a canonical publish', () async {
        final phone = await device('phone');
        final desktop = await device('desktop');
        phone.markContextRead(channel, clock - 100);
        expect(phone.markChannelUnread(channel), isTrue);
        await phone.flush();
        expect(desktop.activeChannelOverrides, {channel});

        // The debounced publish carries the merged group in the desktop's
        // own primary.
        await Future<void>.delayed(const Duration(seconds: 6));
        expect(
          readStateBlobs().where((blob) => blob['ov_s:$channel'] != null),
          hasLength(2),
        );
      });

      for (final (name, frontier) in [
        ('never read', null),
        ('read over 30 days ago', 1800000000 - 40 * 24 * 3600),
      ]) {
        test('mark unread on a channel $name publishes a live group after the '
            'debounce', () async {
          final phone = await device('phone');
          if (frontier != null) phone.markContextRead(channel, frontier);
          expect(phone.markChannelUnread(channel), isTrue);
          clock += 6;
          await Future<void>.delayed(const Duration(seconds: 6));

          final base = frontier ?? 0;
          expect(ownGroup(phone), {
            channel: base,
            'ov_s:$channel': clock - 6,
            'ov_c:$channel': 0,
            'ov_b:$channel': base,
          });
          final desktop = await device('desktop');
          expect(desktop.activeChannelOverrides, {channel});
          // The floor still reads the channel's old messages.
          final state = ReadStateState(
            isReady: true,
            pubkey: keys.public,
            contexts: phone.effectiveContexts,
            version: 1,
            retentionFloor: readStateFloor(clock),
          );
          expect(state.effectiveTimestamp(channel), readStateFloor(clock));
        });
      }

      test('a peer group with a zero frontier survives receive, journal and an '
          'offline restart', () async {
        relay.retained['read-state-unread-v2:peer'] = _readStateEvent(
          unread: true,
          keys: keys,
          crypto: crypto,
          clientId: 'peer',
          slot: 'peer',
          contexts: {
            channel: 0,
            'ov_s:$channel': clock - 20,
            'ov_c:$channel': 0,
            'ov_b:$channel': 0,
          },
          createdAt: clock - 10,
        );
        final phone = await device('phone');
        expect(phone.activeChannelOverrides, {channel});
        await phone.flush();
        expect(ownGroup(phone), {
          channel: 0,
          'ov_s:$channel': clock - 20,
          'ov_c:$channel': 0,
          'ov_b:$channel': 0,
        });

        relay.offline = true;
        final restarted = await device('phone');
        expect(restarted.activeChannelOverrides, {channel});
      });

      test('a real advance, or a same-frontier clear, still ends a mark on a '
          'never-read channel', () async {
        final phone = await device('phone');
        expect(phone.markChannelUnread(channel), isTrue);
        phone.markContextRead(channel, clock - 1);
        expect(phone.activeChannelOverrides, isEmpty);

        final other = '${channel}b';
        expect(phone.markChannelUnread(other), isTrue);
        expect(phone.clearChannelOverride(other), isTrue);
        expect(phone.activeChannelOverrides, isEmpty);
        await phone.flush();
        final blob = ownUnread(phone);
        expect(blob[other], 0);
        // The clear takes a fresh stamp, after the mark's in the same second.
        expect(blob['ov_c:$other'], clock + 1);
        expect(blob.containsKey('ov_s:$other'), isFalse);
      });

      test('the overfull fallback keeps live groups with a zero or old '
          'frontier', () async {
        final phone = await device('phone');
        final old = clock - 40 * 24 * 3600;
        final stale = '${channel}b';
        phone.markContextRead(stale, old);
        expect(phone.markChannelUnread(channel), isTrue);
        expect(phone.markChannelUnread(stale), isTrue);
        await phone.flush();
        await overfill();
        await reconnect(phone);

        clock += 3600;
        phone.markContextRead('${channel}c', clock - 1);
        await phone.flush();
        expect(phone.syncError, isNull);
        final own = ownUnread(phone);
        expect(
          {
            for (final key in [
              channel,
              'ov_s:$channel',
              'ov_b:$channel',
              stale,
              'ov_s:$stale',
              'ov_b:$stale',
            ])
              key: own[key],
          },
          {
            channel: 0,
            'ov_s:$channel': clock - 3600,
            'ov_b:$channel': 0,
            stale: old,
            'ov_s:$stale': clock - 3600,
            'ov_b:$stale': old,
          },
        );
      });
    });
  }
}
