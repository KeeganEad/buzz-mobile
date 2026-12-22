part of 'read_state_sync_test.dart';

extension on _SyncFixture {
  void devicesTests() {
    test(
      'a grouped read syncs a locally seeded mention at the same time',
      () async {
        final phone = await device('phone');
        final desktop = await device('desktop');
        final key = msgContextKey(root);
        final at = clock - 30;
        phone.seedContextRead(key, at);
        await sync(phone, desktop);
        expect(desktop.getEffectiveTimestamp(key) ?? 0, lessThan(at));

        phone.markMessagesRead({root: at});
        await sync(phone, desktop);
        expect(desktop.getEffectiveTimestamp(key), at);
        expect(desktop.getEffectiveTimestamp(channel) ?? 0, lessThan(at));
      },
    );

    test('whole-channel mark unread round-trips between devices', () async {
      final phone = await device('phone');
      final desktop = await device('desktop');
      phone.markContextRead(channel, clock - 100);
      await sync(phone, desktop);

      expect(phone.markChannelUnread(channel), isTrue);
      await sync(phone, desktop);
      expect(desktop.activeChannelOverrides, {channel});

      // A clear that moves no frontier still syncs, through the counter.
      desktop.clearChannelOverride(channel);
      await sync(desktop, phone);
      expect(phone.activeChannelOverrides, isEmpty);
      expect(phone.getEffectiveTimestamp(channel), clock - 100);
    });

    test('an explicit channel read clears the synced manual unread', () async {
      final phone = await device('phone');
      final desktop = await device('desktop');
      phone.markContextRead(channel, clock - 100);
      expect(phone.markChannelUnread(channel), isTrue);
      await sync(phone, desktop);

      desktop.markContextRead(channel, clock - 100, explicit: true);
      await sync(desktop, phone);

      expect(phone.activeChannelOverrides, isEmpty);
    });

    test('a read past the baseline stamps a clear with the advance', () async {
      final phone = await device('phone');
      phone.markContextRead(channel, clock - 100);
      expect(phone.markChannelUnread(channel), isTrue);
      await phone.flush();
      final set = ownGroup(phone)['ov_s:$channel']!;
      clock++;
      phone.markContextRead(channel, clock - 50);
      await phone.flush();
      final group = ownGroup(phone);
      expect(group[channel], clock - 50);
      // A fresh clear, not only the old max(S,C) floor: it defeats a peer's
      // equal-stamp set made concurrently at the newer baseline.
      expect(group['ov_c:$channel'], greaterThan(set));
    });

    test(
      'an own v2 head far ahead raises the next reservation above it',
      () async {
        final phone = await device('phone');
        phone.markContextRead(channel, clock - 100);
        expect(phone.markChannelUnread(channel), isTrue);
        await phone.flush();
        final journal = ReadStateStorage(prefs).readJournal(
          '${keys.public}:${Uri.encodeComponent(normalizeCommunityRelayUrl(phone.relayUrl))}',
        )!;
        final slot = journal['unreadSlot'] as String;
        // A restored or fast-clocked copy of this installation wrote ahead.
        final ahead = clock + 1000;
        final record = NostrEvent(
          id: 'event-ahead',
          pubkey: keys.public,
          createdAt: ahead,
          kind: EventKind.readState,
          tags: [
            ['d', '$readStateUnreadDTagPrefix$slot'],
            ['t', readStateUnreadTag],
          ],
          content: crypto.encrypt(
            jsonEncode(
              ReadStateBlob(
                clientId: journal['clientId'] as String,
                contexts: ownUnread(phone),
                version: 2,
              ).toJson(),
            ),
          ),
          sig: 'sig',
        );
        final signed = signedBy(keys, record);
        relay.retained['$readStateUnreadDTagPrefix$slot'] = signed;
        relay.deliver(signed);
        await pumpEventQueue();
        phone.clearChannelOverride(channel);
        await phone.flush();
        final head = relay.retained['$readStateUnreadDTagPrefix$slot']!;
        expect(head.createdAt, greaterThan(ahead));
        expect(phone.activeChannelOverrides, isEmpty);
      },
    );

    test('a journaled unread retry superseded by a newer own head is rebuilt '
        'above it after restart', () async {
      final phone = await device('phone');
      phone.markContextRead(channel, clock - 100);
      await phone.flush();
      final journalKey =
          '${keys.public}:${Uri.encodeComponent(normalizeCommunityRelayUrl(phone.relayUrl))}';
      relay.failNext = true;
      expect(phone.markChannelUnread(channel), isTrue);
      await phone.flush();
      final journal = ReadStateStorage(prefs).readJournal(journalKey)!;
      expect(journal['unreadPending'] as Map, hasLength(1));
      final coordinate = '$readStateUnreadDTagPrefix${journal['unreadSlot']}';
      phone.dispose(flushPending: false);
      // A newer own head without the mark lands while the packet is journaled.
      final ahead = clock + 100;
      relay.retained[coordinate] = signedBy(
        keys,
        NostrEvent(
          id: '',
          pubkey: keys.public,
          createdAt: ahead,
          kind: EventKind.readState,
          tags: [
            ['d', coordinate],
            ['t', readStateUnreadTag],
          ],
          content: crypto.encrypt(
            jsonEncode(
              ReadStateBlob(
                clientId: journal['clientId'] as String,
                contexts: const {},
                version: 2,
              ).toJson(),
            ),
          ),
          sig: '',
        ),
      );
      final restarted = await device('phone');
      await restarted.flush();
      await restarted.flush();
      expect(relay.retained[coordinate]!.createdAt, greaterThan(ahead));
      final desktop = await device('desktop');
      expect(desktop.activeChannelOverrides, {channel});
    });

    test('an unreadable own unread head refuses only the unread step', () async {
      final phone = await device('phone');
      phone.markContextRead(channel, clock - 100);
      await phone.flush();
      final journalKey =
          '${keys.public}:${Uri.encodeComponent(normalizeCommunityRelayUrl(phone.relayUrl))}';
      final journal = ReadStateStorage(prefs).readJournal(journalKey)!;
      final coordinate = '$readStateUnreadDTagPrefix${journal['unreadSlot']}';
      final unreadable = signedBy(
        keys,
        NostrEvent(
          id: '',
          pubkey: keys.public,
          createdAt: clock,
          kind: EventKind.readState,
          tags: [
            ['d', coordinate],
            ['t', readStateUnreadTag],
          ],
          content: crypto.encrypt('{"v":2}'),
          sig: '',
        ),
      );
      relay.retained[coordinate] = unreadable;
      expect(phone.markChannelUnread(channel), isTrue);
      phone.setThreadFollow(channel, root, true);
      await phone.flush();
      expect(relay.retained[coordinate]!.id, unreadable.id);
      expect(
        decodeThreadFollowsBlob(
          crypto.decrypt(relay.followEvents().single.content),
        )!.choices.keys,
        [threadFollowKey(channel, root)],
      );
      expect(phone.syncError, isA<StateError>());
    });

    test(
      'a snapshot read after dispose is neither decoded nor settled',
      () async {
        final phone = await device('phone');
        phone.markContextRead(channel, clock - 100);
        await phone.flush();
        expect(phone.snapshotRead, isTrue);
        // An own record that doesn't decode: walking it would mark the read
        // incomplete.
        final journalKey =
            '${keys.public}:${Uri.encodeComponent(normalizeCommunityRelayUrl(phone.relayUrl))}';
        final journal = ReadStateStorage(prefs).readJournal(journalKey)!;
        final coordinate = '$readStateUnreadDTagPrefix${journal['unreadSlot']}';
        relay.retained[coordinate] = signedBy(
          keys,
          NostrEvent(
            id: '',
            pubkey: keys.public,
            createdAt: clock,
            kind: EventKind.readState,
            tags: [
              ['d', coordinate],
              ['t', readStateUnreadTag],
            ],
            content: crypto.encrypt('{"v":2}'),
            sig: '',
          ),
        );
        phone.markContextRead(channel, clock - 50);
        final gate = Completer<void>();
        relay.hold = gate.future;
        final fetches = relay.fetches;
        final publish = phone.flush().catchError((Object _) {});
        await pumpEventQueue();
        expect(relay.fetches, fetches + 1);

        phone.dispose(flushPending: false);
        gate.complete();
        await publish;

        expect(phone.snapshotRead, isTrue);
      },
    );

    test('a journaled unread retry superseded by a newer own head and left '
        'out of an overfull fallback stays pending and fails visibly, without '
        'holding back the rest of the flush', () async {
      final phone = await device('phone');
      phone.markContextRead(channel, clock - 100);
      await phone.flush();
      final journalKey =
          '${keys.public}:${Uri.encodeComponent(normalizeCommunityRelayUrl(phone.relayUrl))}';
      relay.failNext = true;
      expect(phone.markChannelUnread(channel), isTrue);
      await phone.flush();
      final journal = ReadStateStorage(prefs).readJournal(journalKey)!;
      expect(journal['unreadPending'] as Map, hasLength(1));
      final coordinate = '$readStateUnreadDTagPrefix${journal['unreadSlot']}';
      phone.dispose(flushPending: false);
      // A newer own head without the mark lands while the packet is journaled.
      final ahead = clock + 100;
      relay.retained[coordinate] = signedBy(
        keys,
        NostrEvent(
          id: '',
          pubkey: keys.public,
          createdAt: ahead,
          kind: EventKind.readState,
          tags: [
            ['d', coordinate],
            ['t', readStateUnreadTag],
          ],
          content: crypto.encrypt(
            jsonEncode(
              ReadStateBlob(
                clientId: journal['clientId'] as String,
                contexts: const {},
                version: 2,
              ).toJson(),
            ),
          ),
          sig: '',
        ),
      );
      await overfill();
      final restarted = await device('phone');
      // A fresh read and a follow queued beside the held packet still go out.
      restarted.markContextRead('chan-2', clock - 50);
      final follow = restarted.setThreadFollow(channel, root, true);
      await restarted.flush();
      await follow;
      // The first pass already published the rest beside the held packet.
      expect(
        readStateBlobs().any((blob) => blob['chan-2'] == clock - 50),
        isTrue,
      );
      final desktop = await device('desktop');
      expect(
        desktop.threadFollows[threadFollowKey(channel, root)]?.follow,
        isTrue,
      );
      await restarted.flush();
      expect(relay.retained[coordinate]!.createdAt, ahead);
      expect(
        ReadStateStorage(prefs).readJournal(journalKey)!['unreadPending']
            as Map,
        hasLength(1),
      );
      expect(
        restarted.syncError,
        isA<StateError>().having(
          (e) => e.message,
          'message',
          readStateFullMessage,
        ),
      );
      expect(restarted.activeChannelOverrides, contains(channel));
    });

    test('an unread write superseded by a newer own head is rebuilt above it, '
        'not acknowledged', () async {
      final phone = await device('phone');
      phone.markContextRead(channel, clock - 100);
      await phone.flush();
      final journal = ReadStateStorage(prefs).readJournal(
        '${keys.public}:${Uri.encodeComponent(normalizeCommunityRelayUrl(phone.relayUrl))}',
      )!;
      final coordinate = '$readStateUnreadDTagPrefix${journal['unreadSlot']}';
      // A restored copy of this installation already holds a newer head that
      // lacks the mark, so the relay keeps it and the write is a no-op.
      final ahead = clock + 1000;
      relay.beforePublish = (event) {
        if (event.tags.first[1] != coordinate) return;
        relay.beforePublish = null;
        final head = signedBy(
          keys,
          NostrEvent(
            id: '',
            pubkey: keys.public,
            createdAt: ahead,
            kind: EventKind.readState,
            tags: event.tags,
            content: crypto.encrypt(
              jsonEncode(
                ReadStateBlob(
                  clientId: journal['clientId'] as String,
                  contexts: const {},
                  version: 2,
                ).toJson(),
              ),
            ),
            sig: '',
          ),
        );
        relay.retained[coordinate] = head;
        relay.deliver(head);
      };
      expect(phone.markChannelUnread(channel), isTrue);
      await phone.flush();
      await phone.flush();

      final head = relay.retained[coordinate]!;
      expect(head.createdAt, greaterThan(ahead));
      final desktop = await device('desktop');
      expect(desktop.activeChannelOverrides, {channel});
    });

    test('a follow that overflows the snapshot is refused, and reads still '
        'publish', () async {
      final phone = await device('phone');
      phone.markContextRead(channel, clock - 100);
      await phone.flush();
      // Fill the shared snapshot to its event ceiling with unrelated records.
      final free = readStateSnapshotMaxEvents - relay.retained.length;
      for (var i = 0; i < free; i++) {
        relay.retained['other-$i'] = NostrEvent(
          id: 'other-$i',
          pubkey: keys.public,
          createdAt: clock - 1000,
          kind: EventKind.readState,
          tags: [
            ['d', 'other-$i'],
          ],
          content: '',
          sig: 'sig',
        );
      }
      phone.markContextRead(channel, clock - 50);
      await phone.flush();
      expect(phone.syncError, isNull);

      expect(await phone.setThreadFollow(channel, 'a' * 64, true), isFalse);
      expect(
        (phone.syncError as StateError?)?.message,
        threadFollowsFullMessage,
      );
      expect(phone.threadFollows, isEmpty);
      phone.markContextRead(channel, clock - 10);
      await phone.flush();
      expect(phone.syncError, isNull);
      expect(relay.followEvents(), isEmpty);
    });

    test('a follow is refused at startup when the snapshot is already full, '
        'before any publication', () async {
      for (var i = 0; i < readStateSnapshotMaxEvents; i++) {
        relay.retained['other-$i'] = NostrEvent(
          id: 'other-$i',
          pubkey: keys.public,
          createdAt: clock - 1000,
          kind: EventKind.readState,
          tags: [
            ['d', 'other-$i'],
          ],
          content: '',
          sig: 'sig',
        );
      }
      final phone = await device('phone');

      expect(await phone.setThreadFollow(channel, 'a' * 64, true), isFalse);
      expect(
        (phone.syncError as StateError?)?.message,
        threadFollowsFullMessage,
      );
      expect(phone.threadFollows, isEmpty);
      expect(relay.followEvents(), isEmpty);
    });

    test('a peer read that never saw the mark unread deactivates it', () async {
      final phone = await device('phone');
      final desktop = await device('desktop');
      phone.markContextRead(channel, clock - 100);
      expect(phone.markChannelUnread(channel), isTrue);

      // The desktop, not yet merged, catches up past the baseline.
      desktop.markContextRead(channel, clock - 50);
      await sync(desktop, phone);
      await sync(phone, desktop);

      // Accepted limitation: the unread is lost and nothing restores it.
      expect(phone.activeChannelOverrides, isEmpty);
      expect(desktop.activeChannelOverrides, isEmpty);
    });

    test('a stray message or thread group from a peer is ignored and not '
        'carried', () async {
      final phone = await device('phone');
      final message = msgContextKey('b' * 64);
      final thread = threadContextKey(root);
      relay.retained['read-state-unread-v2:peer'] = _readStateEvent(
        unread: true,
        keys: keys,
        crypto: crypto,
        clientId: 'peer',
        slot: 'peer',
        contexts: {
          message: 10,
          'ov_s:$message': clock - 20,
          'ov_c:$message': 0,
          'ov_b:$message': 10,
          thread: 10,
          'ov_s:$thread': clock - 20,
          'ov_c:$thread': 0,
          'ov_b:$thread': 10,
        },
        createdAt: clock - 10,
      );
      await reconnect(phone);
      phone.markContextRead(channel, clock - 5);
      await phone.flush();

      expect(phone.activeChannelOverrides, isEmpty);
      final own = relay.retained.entries
          .where(
            (e) =>
                e.key != 'read-state-unread-v2:peer' &&
                hasValidReadStateTags(e.value),
          )
          .map((e) => decodeReadStateBlob(crypto.decrypt(e.value.content))!)
          .single
          .contexts;
      expect(own.keys.where((key) => key.startsWith('ov_')), isEmpty);
    });

    test('an Inbox mark unread goes stale once a peer reads past it', () async {
      final phone = await device('phone');
      final desktop = await device('desktop');
      final row = buildInboxItems([
        FeedItem(
          id: 'b' * 64,
          kind: 9,
          pubkey: 'alice',
          content: 'hi',
          createdAt: clock - 100,
          channelId: channel,
          channelName: '',
          tags: const [],
          category: 'mention',
        ),
      ]).single;
      phone.markContextRead(channel, clock - 100);
      int? marker(String context) => phone.getEffectiveTimestamp(context);
      // Marked unread on the phone, at the frontier the row was read at.
      final overrides = {row.id: inboxItemReadAt(row, markerOf: marker)};
      bool done() => isInboxItemDone(
        row,
        markerOf: marker,
        localUnreadOverrides: overrides,
        localDoneSet: const {},
      );
      expect(done(), isFalse);

      desktop.markContextRead(channel, clock - 10, explicit: true);
      await sync(desktop, phone);

      expect(done(), isTrue);
    });

    test('a first explicit message read publishes only its frontier', () async {
      final phone = await device('phone');
      final message = msgContextKey('c' * 64);
      phone.markContextRead(message, clock - 20, explicit: true);
      // Passive reading of another message stays on this device.
      phone.markContextRead(msgContextKey('d' * 64), clock - 20);
      await phone.flush();

      final published = readStateBlobs().single;
      expect(published, {message: clock - 20});
    });

    test(
      'channel mark unread fails visibly when the primary is full',
      () async {
        final phone = await device('phone');
        var failed = false;
        for (var index = 0; index < 1000 && !failed; index++) {
          failed = !phone.markChannelUnread(index.toString().padLeft(36, '0'));
        }
        expect(failed, isTrue);
        // Ordinary reading still works at the ceiling.
        phone.markContextRead(channel, clock - 1);
        expect(phone.getEffectiveTimestamp(channel), clock - 1);
      },
    );
  }
}
