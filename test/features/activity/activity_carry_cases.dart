part of 'activity_provider_test.dart';

class _CarryConfig extends _FixedRelayConfigNotifier {
  void switchCommunity() {
    state = const RelayConfig(baseUrl: 'https://another.example', nsec: null);
  }
}

void _activityCarryCases() {
  test('partial replacement excludes a departed DM', () async {
    final session = _RecordingSessionNotifier();
    for (final id in ['a', 'b']) {
      session.seed(
        NostrEvent(
          id: id,
          pubkey: 'other_pk',
          kind: 9,
          createdAt: 100,
          tags: [
            ['h', id],
          ],
          content: id,
          sig: '',
        ),
      );
    }
    final channels = _FixedChannelsNotifier([_dmChannel('a'), _dmChannel('b')]);
    final c = ProviderContainer(
      overrides: [
        relayConfigProvider.overrideWith(_FixedRelayConfigNotifier.new),
        myPubkeyProvider.overrideWithValue('me_pk'),
        relaySessionProvider.overrideWith(() => session),
        channelsProvider.overrideWith(() => channels),
      ],
    );
    addTearDown(c.dispose);
    await c.read(channelsProvider.future);
    expect(
      (await c.read(activityProvider.future)).activity.map((i) => i.id),
      unorderedEquals(['a', 'b']),
    );
    session.failDmHistory = true;
    session.batchGate = Completer<void>();
    final wait = CarryInboxWait();
    addTearDown(wait.reset);
    channels.publish([_dmChannel('b')]);
    final ready = Provider((ref) => wait.ready(ref, null));
    expect(c.read(ready), isFalse);
    session.batchGate!.complete();
    final next = await c.read(activityProvider.future);
    expect(next.complete, isFalse);
    expect(next.activity, isEmpty);
    c.invalidate(ready);
    expect(c.read(ready), isTrue);
    final rows = c.read(Provider((ref) => wait.takeRows(ref)));
    expect(rows.expand((row) => row.groupItems).map((item) => item.id), ['b']);
    expect(c.read(inboxItemsProvider), isEmpty);
  });

  for (final change in ['none', 'account', 'community']) {
    test(
      'replacement keeps a reopened mention only within its scope ($change)',
      () async {
        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        final session = _RecordingSessionNotifier()
          ..failDmHistory = true
          ..seed(_mentionEvent('held', 100));
        final config = _CarryConfig();
        var account = 'me_pk';
        final c = ProviderContainer(
          overrides: [
            savedPrefsProvider.overrideWithValue(prefs),
            relayConfigProvider.overrideWith(() => config),
            myPubkeyProvider.overrideWith((ref) => account),
            relaySessionProvider.overrideWith(() => session),
            channelsProvider.overrideWith(
              () => _FixedChannelsNotifier([_dmChannel('dm1')]),
            ),
          ],
        );
        addTearDown(c.dispose);
        await c.read(channelsProvider.future);
        final first = await c.read(activityProvider.future);
        expect(first.complete, isFalse);
        expect(first.mentions.single.id, 'held');
        c
            .read(inboxLocalStateProvider.notifier)
            .markUnread(['held'], baseline: 100, scope: 'channel-1');
        final wait = CarryInboxWait();
        addTearDown(wait.reset);
        final carry = Provider(
          (ref) => ThreadCarry(
            ref,
            ReadStateState(
              isReady: true,
              pubkey: ref.read(myPubkeyProvider)!,
              contexts: const {'channel-1': 100},
              version: 1,
            ),
            wait,
          ).reopened,
        );
        expect(c.read(carry), contains('channel-1'));
        session.failDmHistory = false;
        session.failKinds = {40002};
        session.batchGate = Completer<void>();
        session.setStatus(
          const SessionState(status: SessionStatus.disconnected),
        );
        session.setStatus(const SessionState(status: SessionStatus.connected));
        expect(c.read(activityProvider).isLoading, isTrue);

        final ready = Provider((ref) => wait.ready(ref, null));
        expect(c.read(ready), isFalse);

        if (change == 'community') {
          config.switchCommunity();
          c.read(activityProvider);
        }
        if (change == 'account') {
          account = 'another_pk';
          c.invalidate(myPubkeyProvider);
          c.read(activityProvider);
        }
        session.batchGate!.complete();
        final next = await c.read(activityProvider.future);
        expect(next.complete, isFalse);
        c.invalidate(ready);
        expect(c.read(ready), isTrue);
        c.invalidate(carry);
        expect(
          c.read(inboxLocalStateProvider).unreadIds.contains('held'),
          change == 'none',
        );
        if (change == 'none') {
          expect(c.read(carry), contains('channel-1'));
        } else {
          expect(c.read(Provider((ref) => wait.takeRows(ref))), isEmpty);
        }
        expect(next.mentions, isEmpty);
        expect(c.read(inboxItemsProvider), isEmpty);
      },
    );
  }
}
