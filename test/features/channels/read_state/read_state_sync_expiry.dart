part of 'read_state_sync_test.dart';

extension on _SyncFixture {
  void expiryTests() {
    group('expiring unread (version 2)', () {
      const lifetime = 30 * 24 * 3600;

      test('a mark expires 30 days after it was made, even unread', () async {
        final phone = await device('phone');
        phone.markContextRead(channel, clock - 100);
        final marked = clock;
        expect(phone.markChannelUnread(channel), isTrue);
        await phone.flush();

        clock = marked + lifetime;
        expect(phone.activeChannelOverrides, {channel});
        clock += 1;
        expect(phone.activeChannelOverrides, isEmpty);
        await phone.flush();
        expect(ownGroup(phone), {
          channel: marked - 100,
          'ov_c:$channel': marked,
        });
        final desktop = await device('desktop');
        expect(desktop.activeChannelOverrides, isEmpty);
      });

      test(
        'a dead group is discarded only past the lifetime and guard, and its '
        'replay stays dead',
        () async {
          final phone = await device('phone');
          phone.markContextRead(channel, clock - 100);
          final marked = clock;
          expect(phone.markChannelUnread(channel), isTrue);
          await phone.flush();
          final replay = relay.retained.entries
              .firstWhere((e) => e.key.startsWith(readStateUnreadDTagPrefix))
              .value;

          clock = marked + lifetime + 600;
          await phone.flush();
          expect(ownUnread(phone), {
            channel: marked - 100,
            'ov_c:$channel': marked,
          });
          clock += 1;
          await phone.flush();
          expect(ownUnread(phone), isEmpty);

          // The old live group, replayed by a peer, is too old to merge.
          relay.retained['${readStateUnreadDTagPrefix}peer'] = replay;
          await reconnect(phone);
          expect(phone.activeChannelOverrides, isEmpty);
          relay.offline = true;
          final restarted = await device('phone');
          expect(restarted.activeChannelOverrides, isEmpty);
          // A new mark is newer than the discarded ceiling.
          relay.offline = false;
          await reconnect(restarted);
          expect(restarted.markChannelUnread(channel), isTrue);
          expect(restarted.activeChannelOverrides, {channel});
        },
      );

      test('a clock rollback does not revive an expired mark', () async {
        final phone = await device('phone');
        phone.markContextRead(channel, clock - 100);
        final marked = clock;
        expect(phone.markChannelUnread(channel), isTrue);
        await phone.flush();
        clock = marked + lifetime + 1;
        expect(phone.activeChannelOverrides, isEmpty);
        await phone.flush();

        clock = marked;
        expect(phone.activeChannelOverrides, isEmpty);
        relay.offline = true;
        final restarted = await device('phone');
        expect(restarted.activeChannelOverrides, isEmpty);
      });

      test('a group stamped too far ahead is deferred, and the view is '
          'incomplete until the clock reaches it', () async {
        final other = '${channel}b';
        relay.retained['${readStateUnreadDTagPrefix}peer'] = _readStateEvent(
          unread: true,
          keys: keys,
          crypto: crypto,
          clientId: 'peer',
          slot: 'peer',
          contexts: {
            other: clock - 100,
            'ov_s:$other': clock + 700,
            'ov_c:$other': 0,
            'ov_b:$other': clock - 100,
          },
          createdAt: clock - 10,
        );
        final phone = await device('phone');
        expect(phone.activeChannelOverrides, isEmpty);
        expect(phone.markChannelUnread(channel), isFalse);

        expect(phone.snapshotRead, isFalse);
        clock += 100;
        phone.maintainOverrideClock();
        expect(phone.snapshotRead, isTrue);
        expect(phone.markChannelUnread(channel), isTrue);
        expect(phone.activeChannelOverrides, {channel, other});
      });

      test('a held-back own group survives an unrelated flush and restart, '
          'and upkeep resolves it', () async {
        final phone = await device('phone');
        phone.markContextRead(channel, clock - 100);
        final marked = clock;
        expect(phone.markChannelUnread(channel), isTrue);
        await phone.flush();
        final published = Map.of(ownUnread(phone));

        clock = marked - 700;
        final rolledBack = await device('phone');
        expect(rolledBack.activeChannelOverrides, isEmpty);
        rolledBack.markContextRead('${channel}b', clock);
        await rolledBack.flush();
        expect(ownUnread(rolledBack), published);

        relay.offline = true;
        final restarted = await device('phone');
        clock = marked;
        restarted.maintainOverrideClock();
        expect(restarted.activeChannelOverrides, {channel});
      });

      test('a clear refused by a held-back group fails visibly', () async {
        final phone = await device('phone');
        phone.markContextRead(channel, clock - 100);
        expect(phone.markChannelUnread(channel), isTrue);
        final other = '${channel}b';
        relay.retained['${readStateUnreadDTagPrefix}peer'] = _readStateEvent(
          unread: true,
          keys: keys,
          crypto: crypto,
          clientId: 'peer',
          slot: 'peer',
          contexts: {
            other: clock - 100,
            'ov_s:$other': clock + 700,
            'ov_c:$other': 0,
            'ov_b:$other': clock - 100,
          },
          createdAt: clock - 10,
        );
        await reconnect(phone);
        expect(phone.clearChannelOverride(channel), isFalse);
        expect(phone.failedClears, {channel});
        expect(phone.activeChannelOverrides, {channel});
      });

      group('a reading clear refused offline', () {
        late int marked;

        /// A phone restarted offline with [channel] marked: reading to the
        /// bottom is refused and reported. The relay is back afterwards.
        Future<ReadStateManager> refused({
          bool reading = true,
          int readOffset = 10,
        }) async {
          final phone = await device('phone');
          phone.markContextRead(channel, clock - 100);
          marked = clock;
          expect(phone.markChannelUnread(channel), isTrue);
          await phone.flush();
          relay.offline = true;
          final restarted = await device('phone');
          clock += readOffset;
          expect(
            restarted.clearChannelOverride(channel, reading: reading),
            isFalse,
          );
          expect(restarted.failedClears, {channel});
          expect(restarted.activeChannelOverrides, {channel});
          relay.offline = false;
          return restarted;
        }

        Future<void> expectCleared(ReadStateManager phone) async {
          expect(phone.activeChannelOverrides, isEmpty);
          expect(phone.failedClears, isEmpty);
          expect(phone.syncError, isNull);
          await phone.flush();
          expect(ownGroup(phone), {
            channel: marked - 100,
            'ov_c:$channel': marked + 10,
          });
          final desktop = await device('desktop');
          expect(desktop.activeChannelOverrides, isEmpty);
        }

        test('is retried after the next sync read', () async {
          final phone = await refused();
          await reconnect(phone);
          await expectCleared(phone);
        });

        test('is retried after the next publish read', () async {
          final phone = await refused();
          await phone.flush();
          await expectCleared(phone);
        });

        test('an explicit clear is not retried', () async {
          final phone = await refused(reading: false);
          await reconnect(phone);
          expect(phone.activeChannelOverrides, {channel});
        });

        test('keeps a newer mark made elsewhere', () async {
          final phone = await refused();
          final desktop = await device('desktop');
          clock += 10;
          expect(desktop.markChannelUnread(channel), isTrue);
          await desktop.flush();
          await reconnect(phone);
          expect(phone.activeChannelOverrides, {channel});
          expect(phone.failedClears, {channel});
        });

        void enableRelayReads() {
          final previous = BuzzV1ActivitySwitch.debugEnabledOverride;
          BuzzV1ActivitySwitch.debugEnabledOverride = true;
          addTearDown(
            () => BuzzV1ActivitySwitch.debugEnabledOverride = previous,
          );
        }

        for (final legacy in [true, false]) {
          test(
            'a missing stamp retries after restart (legacy: $legacy)',
            () async {
              enableRelayReads();
              // A mark too far ahead cannot allocate until the clock catches up.
              final phone = await refused(readOffset: legacy ? 10 : -61);
              await pumpEventQueue();
              phone.dispose(flushPending: false);
              if (legacy) {
                final key = journalKeyOf(prefs);
                final journal = jsonDecode(prefs.getString(key)!) as Map;
                journal.remove('readingClearStamps');
                await prefs.setString(key, jsonEncode(journal));
              }
              await reopenPrefs();
              clock = marked + 30;
              final reader = await device('phone');
              await reader.flush();
              expect(ownGroup(reader)['ov_c:$channel'], clock);
              expect(reader.syncFailed, isFalse);
            },
          );
        }

        test(
          'a read uses the observed mark when the clock is behind',
          () async {
            enableRelayReads();
            final phone = await refused(readOffset: -10);
            clock += 30;
            await reconnect(phone);
            await phone.flush();
            expect(ownGroup(phone)['ov_c:$channel'], marked + 1);
            expect(phone.syncFailed, isFalse);
          },
        );

        for (final restart in [false, true]) {
          test(
            'a later mark published after retry survives (restart: $restart)',
            () async {
              enableRelayReads();
              final phone = await refused();
              await pumpEventQueue();
              if (restart) {
                phone.dispose(flushPending: false);
                await reopenPrefs();
              }
              final desktop = await device('desktop');
              clock += 5;
              expect(desktop.markChannelUnread(channel), isTrue);
              // The desktop hasn't published when the phone catches up.
              clock += 5;
              final reader = restart ? await device('phone') : phone;
              if (!restart) await reconnect(reader);
              await reader.flush();
              expect(reader.activeChannelOverrides, isEmpty);
              expect(reader.syncFailed, isFalse);
              await desktop.flush();
              await pumpEventQueue();
              expect(reader.activeChannelOverrides, {channel});
              expect((await device('other')).activeChannelOverrides, {channel});
            },
          );
        }

        test('keeps a mark with the same stamp and another baseline', () async {
          final phone = await refused();
          relay.retained['${readStateUnreadDTagPrefix}peer'] = _readStateEvent(
            unread: true,
            keys: keys,
            crypto: crypto,
            clientId: 'peer',
            slot: 'peer',
            contexts: {
              channel: marked - 50,
              'ov_s:$channel': marked,
              'ov_c:$channel': 0,
              'ov_b:$channel': marked - 50,
            },
            createdAt: clock - 5,
          );
          await reconnect(phone);
          expect(phone.activeChannelOverrides, {channel});
          expect(phone.failedClears, {channel});
        });

        for (final snapshotInGap in [false, true]) {
          test('a running phone that loses its socket keeps a mark made '
              'elsewhere meanwhile (snapshot in gap: $snapshotInGap)', () async {
            final phone = await device('phone');
            phone.markContextRead(channel, clock - 100);
            marked = clock;
            expect(phone.markChannelUnread(channel), isTrue);
            await phone.flush();
            // The socket drops, as the provider reports it.
            phone.liveInterrupted();
            if (snapshotInGap) {
              // An unrelated read publishes, and its snapshot reads the relay.
              final fetches = relay.fetches;
              phone.markContextRead('other', clock - 50);
              await phone.flush();
              expect(relay.fetches, greaterThan(fetches));
            }
            // A peer marks it again during the gap; the phone does not see it.
            clock += 5;
            relay.retained['${readStateUnreadDTagPrefix}peer'] =
                _readStateEvent(
                  unread: true,
                  keys: keys,
                  crypto: crypto,
                  clientId: 'peer',
                  slot: 'peer',
                  contexts: {
                    channel: marked - 100,
                    'ov_s:$channel': clock,
                    'ov_c:$channel': 0,
                    'ov_b:$channel': marked - 100,
                  },
                  createdAt: clock,
                );
            clock += 5;
            expect(phone.clearChannelOverride(channel, reading: true), isFalse);
            await reconnect(phone);
            await phone.flush();
            expect(phone.activeChannelOverrides, {channel});
            final desktop = await device('desktop');
            expect(desktop.activeChannelOverrides, {channel});
          });
        }

        test('drops a mark already cleared elsewhere', () async {
          final phone = await refused();
          final desktop = await device('desktop');
          clock += 10;
          expect(desktop.clearChannelOverride(channel), isTrue);
          await desktop.flush();
          await reconnect(phone);
          expect(phone.activeChannelOverrides, isEmpty);
          await phone.flush();
          // The desktop's clear, not a second one from the phone.
          expect(ownUnread(phone)['ov_c:$channel'], isNot(greaterThan(clock)));
          expect(phone.syncError, isNull);
        });

        test('stays failed when the recovered record is overfull', () async {
          final phone = await refused();
          await overfill();
          await reconnect(phone);
          expect(phone.activeChannelOverrides, contains(channel));
          expect(phone.failedClears, {channel});
          expect(phone.syncError, isNotNull);
        });

        test('waits for a held-back group to resolve', () async {
          final phone = await refused();
          final other = '${channel}b';
          relay.retained['${readStateUnreadDTagPrefix}peer'] = _readStateEvent(
            unread: true,
            keys: keys,
            crypto: crypto,
            clientId: 'peer',
            slot: 'peer',
            contexts: {
              other: clock - 100,
              'ov_s:$other': clock + 700,
              'ov_c:$other': 0,
              'ov_b:$other': clock - 100,
            },
            createdAt: clock - 10,
          );
          await reconnect(phone);
          expect(phone.activeChannelOverrides, {channel});
          expect(phone.failedClears, {channel});

          clock += 700;
          await phone.flush();
          expect(phone.activeChannelOverrides, {other});
        });

        test('waits when a newer read failed', () async {
          final phone = await refused();
          final gate = Completer<void>();
          relay.hold = gate.future;
          final older = phone.flush();
          await pumpEventQueue();
          relay.hold = null;
          relay.offline = true;
          await reconnect(phone);
          relay.offline = false;
          gate.complete();
          await older;
          expect(phone.activeChannelOverrides, {channel});
          expect(phone.failedClears, {channel});

          await reconnect(phone);
          expect(phone.activeChannelOverrides, isEmpty);
        });

        test('stays failed while publishing is shut off', () async {
          final phone = await device('phone');
          phone.markContextRead(channel, clock - 100);
          expect(phone.markChannelUnread(channel), isTrue);
          await phone.flush();
          final published = Map.of(ownGroup(phone));
          relay.beforePublish = (_) =>
              throw Exception('restricted: missing users:write');
          phone.markContextRead('${channel}b', clock);
          await phone.flush();

          relay.offline = true;
          relay.ready();
          await pumpEventQueue();
          clock += 10;
          expect(phone.clearChannelOverride(channel, reading: true), isFalse);
          // Reading recovers; writing still cannot.
          relay.offline = false;
          relay.ready();
          await pumpEventQueue();
          expect(phone.activeChannelOverrides, {channel});
          expect(phone.failedClears, {channel});
          expect(phone.syncError, isNotNull);
          expect(ownGroup(phone), published);
          relay.beforePublish = null;
          final desktop = await device('desktop');
          expect(desktop.activeChannelOverrides, {channel});
        });

        test(
          'a failed journal save retries on reconnect without another visit',
          () async {
            final previous = BuzzV1ActivitySwitch.debugEnabledOverride;
            BuzzV1ActivitySwitch.debugEnabledOverride = true;
            addTearDown(
              () => BuzzV1ActivitySwitch.debugEnabledOverride = previous,
            );
            final store = await recordJournalWrites();
            final phone = await device('phone');
            phone.markContextRead(channel, clock - 100);
            marked = clock;
            expect(phone.markChannelUnread(channel), isTrue);
            await phone.flush();
            relay.offline = true;
            final offline = await device('phone');
            store.fail = true;
            clock += 10;
            offline.clearChannelOverride(
              channel,
              reading: true,
              automatic: true,
            );
            await pumpEventQueue();
            expect(offline.failedClears, {channel});
            expect(offline.syncError, isNotNull);
            store.fail = false;
            relay.offline = false;
            await reconnect(offline);
            await expectCleared(offline);
          },
        );

        for (final open in [true, false]) {
          for (final newer in [true, false]) {
            test(
              'offline resume keeps the pending notice for ${open ? "DM open" : "channel bottom"}, newer mark: $newer',
              () async {
                final previous = BuzzV1ActivitySwitch.debugEnabledOverride;
                BuzzV1ActivitySwitch.debugEnabledOverride = true;
                addTearDown(
                  () => BuzzV1ActivitySwitch.debugEnabledOverride = previous,
                );
                final phone = await device(
                  'phone',
                  isConnected: () => !relay.offline,
                );
                phone.markContextRead(channel, clock - 100);
                expect(phone.markChannelUnread(channel), isTrue);
                await phone.flush();
                expect(phone.syncFailed, isFalse);
                // No dirty slots and no frontier movement. The background
                // flush can finish without attempting a network request.
                relay.offline = true;
                phone.liveInterrupted();
                if (open) {
                  phone.markContextRead(channel, clock - 100, fromOpen: true);
                } else {
                  phone.clearChannelOverride(
                    channel,
                    reading: true,
                    automatic: true,
                  );
                }
                void expectWaiting() {
                  expect(phone.syncFailed, isTrue);
                  expect(phone.failedClears, isEmpty);
                  expect(phone.activeChannelOverrides, {channel});
                }

                expectWaiting();
                await phone.flush(foldViewportReads: true);
                expectWaiting();
                phone.maintainOverrideClock();
                await phone.retrySync(automatic: true);
                expectWaiting();
                relay.offline = false;
                // Connectivity can return before the subscription is ready.
                await phone.retrySync();
                expectWaiting();
                clock += 10;
                if (newer) {
                  final peer = await device('peer');
                  expect(peer.markChannelUnread(channel), isTrue);
                  await peer.flush();
                }
                await reconnect(phone);
                expect(phone.syncFailed, isFalse);
                expect(
                  phone.activeChannelOverrides,
                  newer ? {channel} : isEmpty,
                );
                await phone.flush();
                expect(phone.syncFailed, isFalse);
              },
            );
          }
        }

        test(
          'automatic offline open and dwell keep a sync error without asking for a retry',
          () async {
            final previous = BuzzV1ActivitySwitch.debugEnabledOverride;
            BuzzV1ActivitySwitch.debugEnabledOverride = true;
            addTearDown(
              () => BuzzV1ActivitySwitch.debugEnabledOverride = previous,
            );
            final store = await recordJournalWrites();
            final phone = await device('phone');
            phone.markContextRead(channel, clock - 100);
            expect(phone.markChannelUnread(channel), isTrue);
            await phone.flush();
            relay.offline = true;
            final offline = await device('phone');
            var writes = 0;
            store.onJournal = (_) async {
              writes++;
            };
            offline.markContextRead(channel, clock - 100, fromOpen: true);
            expect(offline.failedClears, isEmpty);
            await pumpEventQueue();
            offline.clearChannelOverride(
              channel,
              reading: true,
              automatic: true,
            );
            offline.markContextRead(
              channel,
              clock - 100,
              fromReadingDwell: true,
            );
            await pumpEventQueue();
            expect(writes, 1);
            expect(offline.failedClears, isEmpty);
            expect(offline.syncError, isNotNull);
            expect(
              offline.clearChannelOverride(channel, reading: true),
              isFalse,
            );
            expect(offline.failedClears, {channel});
          },
        );

        for (final (newer, failSave) in [
          (false, false),
          (true, false),
          (false, true),
        ]) {
          test(
            'relay reads retry offline clear across restart, newer mark: $newer, save failure: $failSave',
            () async {
              final previous = BuzzV1ActivitySwitch.debugEnabledOverride;
              BuzzV1ActivitySwitch.debugEnabledOverride = true;
              addTearDown(
                () => BuzzV1ActivitySwitch.debugEnabledOverride = previous,
              );
              final store = await recordJournalWrites();
              final phone = await device('phone');
              phone.markContextRead(channel, clock - 100);
              marked = clock;
              expect(phone.markChannelUnread(channel), isTrue);
              await phone.flush();
              relay.offline = true;
              final offline = await device('phone');
              store.fail = failSave;
              clock += 10;
              expect(
                offline.clearChannelOverride(channel, reading: true),
                isFalse,
              );
              expect(offline.activeChannelOverrides, {channel});
              expect(offline.failedClears, {channel});
              await pumpEventQueue();
              if (failSave) {
                expect(offline.failedClears, {channel});
                expect(offline.syncError, isNotNull);
                store.fail = false;
                var writes = 0;
                store.onJournal = (_) async {
                  writes++;
                };
                for (var i = 0; i < 2; i++) {
                  offline.markContextRead(
                    channel,
                    marked - 100,
                    fromReadingDwell: true,
                  );
                  await pumpEventQueue();
                }
                expect(writes, 1);
              }
              offline.dispose(flushPending: false);
              await reopenPrefs();
              relay.offline = false;
              if (newer) {
                final peer = await device('peer');
                clock += 10;
                expect(peer.markChannelUnread(channel), isTrue);
                await peer.flush();
              }
              final rebuilt = await device('phone');
              if (newer) {
                expect(rebuilt.activeChannelOverrides, {channel});
              } else {
                await expectCleared(rebuilt);
              }
            },
          );
        }

        test('legacy retry is dropped with its manager', () async {
          final previous = BuzzV1ActivitySwitch.debugEnabledOverride;
          BuzzV1ActivitySwitch.debugEnabledOverride = false;
          addTearDown(
            () => BuzzV1ActivitySwitch.debugEnabledOverride = previous,
          );
          final phone = await refused();
          phone.dispose(flushPending: false);
          await reconnect(phone);
          final rebuilt = await device('phone');
          expect(rebuilt.activeChannelOverrides, {channel});
          expect(
            relay.retained.values.where(hasValidUnreadStateTags),
            hasLength(1),
          );
        });
      });

      for (final (offset, kept) in [
        (lifetime + 1, true),
        (lifetime + 600, true),
        (lifetime + 601, false),
      ]) {
        test('a restart at marked+$offset ${kept ? 'keeps' : 'discards'} the '
            'dead group', () async {
          final phone = await device('phone');
          phone.markContextRead(channel, clock - 100);
          final marked = clock;
          expect(phone.markChannelUnread(channel), isTrue);
          await phone.flush();
          relay.offline = true;
          clock = marked + offset;
          final restarted = await device('phone');
          relay.offline = false;
          await reconnect(restarted);
          await restarted.flush();
          expect(
            ownUnread(restarted),
            kept ? {channel: marked - 100, 'ov_c:$channel': marked} : isEmpty,
          );
        });
      }

      test('an expiry seen only on display survives a crash and a one-second '
          'rollback', () async {
        final phone = await device('phone');
        phone.markContextRead(channel, clock - 100);
        final marked = clock;
        expect(phone.markChannelUnread(channel), isTrue);
        await phone.flush();

        clock = marked + lifetime + 1;
        expect(phone.activeChannelOverrides, isEmpty);
        await pumpEventQueue();

        clock = marked + lifetime;
        relay.offline = true;
        final restarted = await device('phone');
        expect(restarted.activeChannelOverrides, isEmpty);
      });

      /// A peer group stamped [ahead] seconds past the clock, so it is held.
      NostrEvent heldPeer(String target, {int ahead = 700, int? frontier}) =>
          _readStateEvent(
            unread: true,
            keys: keys,
            crypto: crypto,
            clientId: 'peer',
            slot: 'peer',
            contexts: {
              target: frontier ?? clock - 100,
              'ov_s:$target': clock + ahead,
              'ov_c:$target': 0,
              'ov_b:$target': frontier ?? clock - 100,
            },
            createdAt: clock - 10,
          );

      bool ownRecordPublished() => relay.retained.values.any(
        (event) =>
            hasValidUnreadStateTags(event) &&
            decodeReadStateBlob(
                  crypto.decrypt(event.content),
                  version: 2,
                )!.clientId !=
                'peer',
      );

      test(
        'a pending unread packet waits while a group is held back',
        () async {
          final phone = await device('phone');
          phone.markContextRead(channel, clock - 100);
          await phone.flush();
          expect(phone.markChannelUnread(channel), isTrue);
          relay.failNext = true;
          await phone.flush().catchError((_) {});
          expect(ownRecordPublished(), isFalse);

          relay.deliver(heldPeer('${channel}b'));
          await phone.flush().catchError((_) {});
          expect(ownRecordPublished(), isFalse);

          clock += 100;
          phone.maintainOverrideClock();
          await phone.flush();
          expect(ownRecordPublished(), isTrue);
        },
      );

      test(
        'a group held back mid-pass stops that pass sending unread state',
        () async {
          final phone = await device('phone');
          phone.markContextRead(channel, clock - 100);
          expect(phone.markChannelUnread(channel), isTrue);
          relay.beforePublish = (event) {
            if (hasValidReadStateTags(event)) {
              relay.beforePublish = null;
              relay.deliver(heldPeer('${channel}b'));
            }
          };
          await phone.flush().catchError((_) {});
          expect(ownRecordPublished(), isFalse);

          clock += 100;
          phone.maintainOverrideClock();
          await phone.flush();
          expect(ownRecordPublished(), isTrue);
        },
      );

      test('a mark admitted during the signing save never lets the older '
          'record replace its only carrier', () async {
        final store = _FailingStore();
        SharedPreferencesStorePlatform.instance = store;
        SharedPreferences.resetStatic();
        prefs = await SharedPreferences.getInstance();
        final phone = await device('phone');
        phone.markContextRead(channel, clock - 100);
        await phone.flush();
        expect(phone.markChannelUnread(channel), isTrue);
        final journal = ReadStateStorage(prefs).readJournal(
          '${keys.public}:${Uri.encodeComponent(normalizeCommunityRelayUrl(phone.relayUrl))}',
        )!;
        final coordinate = '$readStateUnreadDTagPrefix${journal['unreadSlot']}';
        final other = '${channel}b';
        final release = Completer<void>();
        store.onJournal = (encoded) async {
          final pending = (jsonDecode(encoded) as Map)['unreadPending'] as Map;
          if (!pending.containsKey(coordinate)) return;
          store.onJournal = null;
          // Our own coordinate, already the only carrier of a held mark.
          final carrier = NostrEvent(
            id: 'carrier',
            pubkey: keys.public,
            createdAt: clock - 10,
            kind: EventKind.readState,
            tags: [
              ['d', coordinate],
              ['t', readStateUnreadTag],
            ],
            content: crypto.encrypt(
              jsonEncode(
                ReadStateBlob(
                  clientId: journal['clientId'] as String,
                  contexts: {
                    other: clock - 100,
                    'ov_s:$other': clock + 700,
                    'ov_c:$other': 0,
                    'ov_b:$other': clock - 100,
                  },
                  version: 2,
                ).toJson(),
              ),
            ),
            sig: 'sig',
          );
          final signed = signedBy(keys, carrier);
          relay.retained[coordinate] = signed;
          relay.deliver(signed);
          clock += 800;
          store.fail = true;
          await release.future;
        };
        final flushed = phone.flush().catchError((_) {});
        await pumpEventQueue();
        release.complete();
        await flushed;
        await phone.flush().catchError((_) {});
        expect(
          decodeReadStateBlob(
            crypto.decrypt(relay.retained[coordinate]!.content),
            version: 2,
          )!.contexts,
          contains('ov_s:$other'),
        );
      });

      test('a repeated held delivery is held once', () async {
        final phone = await device('phone');
        relay.deliver(heldPeer('${channel}b'));
        relay.deliver(heldPeer('${channel}b'));
        await phone.flush();
        final journal = ReadStateStorage(prefs).readJournal(
          '${keys.public}:${Uri.encodeComponent(normalizeCommunityRelayUrl(phone.relayUrl))}',
        )!;
        expect(journal['deferredOverrides'], hasLength(1));
      });

      test('a held-back incoming group meets the replay cutoff, not the local '
          'grace', () async {
        final other = '${channel}b';
        final phone = await device('phone');
        relay.deliver(heldPeer(other));
        final stamp = clock + 700;
        clock = stamp + lifetime + 300;
        phone.maintainOverrideClock();
        expect(phone.markChannelUnread(channel), isTrue);
        await phone.flush();
        expect(ownUnread(phone).keys, isNot(contains('ov_c:$other')));
      });

      test('a failed expiry save is retried by idle upkeep', () async {
        final store = _FailingStore();
        SharedPreferencesStorePlatform.instance = store;
        SharedPreferences.resetStatic();
        prefs = await SharedPreferences.getInstance();
        final phone = await device('phone');
        phone.markContextRead(channel, clock - 100);
        final marked = clock;
        expect(phone.markChannelUnread(channel), isTrue);
        await phone.flush();

        clock = marked + lifetime + 1;
        store.fail = true;
        expect(phone.activeChannelOverrides, isEmpty);
        await pumpEventQueue();
        store.fail = false;
        phone.maintainOverrideClock();
        await pumpEventQueue();

        // A crash: only what reached storage survives.
        SharedPreferences.resetStatic();
        prefs = await SharedPreferences.getInstance();
        clock = marked + lifetime;
        relay.offline = true;
        final restarted = await device('phone');
        expect(restarted.activeChannelOverrides, isEmpty);
      });

      test(
        'a held group keeps its old read position across a restart',
        () async {
          final old = clock - lifetime - 1000;
          final phone = await device('phone');
          relay.deliver(heldPeer(channel, frontier: old - 500));
          phone.markContextRead(channel, old);
          await phone.flush();
          expect(phone.getEffectiveTimestamp(channel), old);

          relay.offline = true;
          final restarted = await device('phone');
          clock += 100;
          restarted.maintainOverrideClock();
          expect(restarted.activeChannelOverrides, isEmpty);
        },
      );

      test('a v1 override group is not imported', () async {
        relay.retained['read-state:old'] = _readStateEvent(
          keys: keys,
          crypto: crypto,
          clientId: 'old',
          slot: 'old',
          contexts: {
            channel: clock - 100,
            'ov_s:$channel': clock - 50,
            'ov_c:$channel': 0,
            'ov_b:$channel': clock - 100,
          },
          createdAt: clock - 10,
        );
        final phone = await device('phone');
        expect(phone.activeChannelOverrides, isEmpty);
        expect(phone.getEffectiveTimestamp(channel), clock - 100);
      });
    });

    group('follow slot packing', () {
      Map<String, Map<String, Object?>> entries(int count) => {
        for (var index = 0; index < count; index++)
          threadFollowKey(
            '00000000-0000-0000-0000-000000000000',
            index.toRadixString(16).padLeft(64, '0'),
          ): {
            'follow': false,
            'at': 1794612408,
          },
      };

      test('spills to more slots without moving placed keys', () {
        final first = packThreadFollowKeys(entries(200), clientId: 'c');
        expect(first, hasLength(1));
        final second = packThreadFollowKeys(
          entries(700),
          clientId: 'c',
          previous: first,
        );
        expect(second.length, greaterThan(1));
        expect(second.first.containsAll(first.first), isTrue);
      });

      test('measures each slot with its own unknown fields', () {
        final first = packThreadFollowKeys(entries(200), clientId: 'c');
        final all = entries(260);
        final extras = [
          {'future': 'x' * 10000},
          {'future': ''},
        ];
        final placed = packThreadFollowKeys(
          all,
          clientId: 'c',
          previous: [first.first, {}],
          extras: extras,
        );
        for (var index = 0; index < placed.length; index++) {
          final plaintext = ThreadFollowsBlob(
            clientId: 'c',
            entries: {for (final key in placed[index]) key: all[key]!},
            extra: index < extras.length ? extras[index] : const {},
          ).encode();
          expect(
            utf8.encode(plaintext).length,
            lessThanOrEqualTo(readStatePlaintextBytes),
          );
        }
      });

      test('refuses past the slot ceiling', () {
        expect(
          () => packThreadFollowKeys(
            entries(threadFollowsMaxSlots * 320),
            clientId: 'c',
          ),
          throwsStateError,
        );
      });
    });
  }
}
