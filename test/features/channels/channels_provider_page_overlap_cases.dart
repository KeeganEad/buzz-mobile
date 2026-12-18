part of 'channels_provider_test.dart';

enum _PageOverlap { membership, takeover, sameSecond, grant }

void _pageOverlapCases() {
  for (final scenario in _PageOverlap.values) {
    test(
      switch (scenario) {
        _PageOverlap.membership =>
          'ordinary page confirmation survives a membership wait',
        _PageOverlap.takeover =>
          'foreground takes ownership before a retired page read finishes',
        _PageOverlap.sameSecond =>
          'same second overlap preserves the first confirmation',
        _PageOverlap.grant => 'a detached page check defers the grant',
      },
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'buzz-takeover',
        );
        addTearDown(() => directory.delete(recursive: true));
        final session = _GrantRelay();
        final entered = Completer<void>();
        final resume = Completer<void>();
        var stall = false;
        var clock = DateTime.now();
        final container = _containerWithSavedPages(
          session,
          directory,
          clock: () => clock,
          root: () async {
            if (stall) {
              stall = false;
              entered.complete();
              await resume.future;
            }
            return directory;
          },
        );
        await container.read(channelsProvider.future);
        final notifier = container.read(channelsProvider.notifier);
        await notifier.waitForUnreadCatchUp();
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        session.memberships.add(_membership(_channelB, _activityPk));
        session.metadata.add(_meta(id: _channelB, name: 'new'));
        final saved = _othersPost(_channelB, now - 3600, 'saved');
        await _savePage(container, _channelB, [saved]);
        session.recentMessages = [
          _othersPost(
            _channelB,
            now,
            'thread',
            tags: [
              ['e', 'a' * 64, '', 'reply'],
            ],
          ),
        ];
        final run = BackgroundRefresh(
          prepare: () async => true,
          refresh: notifier.refreshForBackgroundRun,
        );
        stall = true;
        final later = _othersPost(_channelB, now + 1, 'later');
        if (scenario == _PageOverlap.sameSecond ||
            scenario == _PageOverlap.grant) {
          await notifier.refresh();
          await notifier.waitForUnreadCatchUp();
          await entered.future.timeout(const Duration(seconds: 4));
          await _settle();
          try {
            if (scenario == _PageOverlap.sameSecond) {
              await notifier.refresh();
              await notifier.waitForUnreadCatchUp();
            } else {
              final outcome = await run.run().timeout(
                const Duration(seconds: 2),
                onTimeout: () {
                  run.expire();
                  fail('grant waited for ordinary storage');
                },
              );
              expect(outcome, BackgroundRefreshOutcome.incomplete);
              expect(session.history, isEmpty);
            }
          } finally {
            resume.complete();
          }
          await _pageIds(container, _channelB);
          await _settle();
          session.recentMessages = [later];
          await notifier.refresh();
        } else if (scenario == _PageOverlap.membership) {
          await notifier.refresh();
          await notifier.waitForUnreadCatchUp();
          await entered.future.timeout(const Duration(seconds: 4));
          session.membership = Completer<void>();
          session.recentMessages = [later];
          final refresh = notifier.refresh();
          try {
            await session.membershipEntered.future.timeout(
              const Duration(seconds: 4),
            );
            resume.complete();
            await _pageIds(container, _channelB);
            await _settle();
          } finally {
            if (!resume.isCompleted) resume.complete();
            session.membership!.complete();
          }
          await refresh;
        } else {
          final result = run.run();
          try {
            await entered.future.timeout(const Duration(seconds: 4));
            run.expire();
            expect(await result, BackgroundRefreshOutcome.expired);
            // Give the second read a distinct whole-second history cursor.
            clock = clock.add(const Duration(seconds: 1));
            await notifier.refresh();
            await notifier.waitForUnreadCatchUp();
          } finally {
            resume.complete();
          }
          expect(await _pageIds(container, _channelB), [saved.id]);
          await _settle();
          session.recentMessages = [later];
          await notifier.refresh();
        }
        await notifier.waitForUnreadCatchUp();
        await _waitForPageLength(container, _channelB, 2);
        expect(await _pageIds(container, _channelB), [saved.id, later.id]);
      },
    );
  }
  test('a purge marker leaves history free to advance', () async {
    final directory = await Directory.systemTemp.createTemp('buzz-purge');
    addTearDown(() => directory.delete(recursive: true));
    final marker = await File('${directory.path}/saved_message_purge').create();
    final session = _GrantRelay();
    final container = _containerWithSavedPages(session, directory);
    await container.read(channelsProvider.future);
    final notifier = container.read(channelsProvider.notifier);
    await notifier.waitForUnreadCatchUp();
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    session.recentMessages = [_othersPost(_channelA, now, 'new')];
    final run = BackgroundRefresh(
      prepare: () async => true,
      refresh: notifier.refreshForBackgroundRun,
    );
    expect(await run.run(), BackgroundRefreshOutcome.completed);
    expect(marker.existsSync(), isTrue);
    expect(await _pageIds(container, _channelA), isNull);
  });

  test(
    'pages in the same response advance before a later write stalls',
    () async {
      final directory = await Directory.systemTemp.createTemp('buzz-stall');
      addTearDown(() => directory.delete(recursive: true));
      final session = _GrantRelay();
      final entered = Completer<void>();
      final resume = Completer<void>();
      var count = 0;
      var stall = -1;
      final container = _containerWithSavedPages(
        session,
        directory,
        root: () async {
          if (++count == stall) {
            entered.complete();
            await resume.future;
          }
          return directory;
        },
      );
      await container.read(channelsProvider.future);
      final notifier = container.read(channelsProvider.notifier);
      await notifier.waitForUnreadCatchUp();
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      for (final id in [_channelB, _channelC, _channelE, _channelF]) {
        session.memberships.add(_membership(id, _activityPk));
        session.metadata.add(_meta(id: id, name: id));
        await _savePage(container, id, [_othersPost(id, now - 3600, 'saved')]);
      }
      session.memberships.add(_membership(_channelD, _activityPk));
      session.metadata.add(_meta(id: _channelD, name: 'missing'));
      session.recentMessages = [
        for (var i = 0; i < 200; i++)
          NostrEvent(
            id: (30000 + i).toRadixString(16).padLeft(64, '0'),
            pubkey: 'another',
            createdAt: now - 2400,
            kind: 9,
            tags: [
              ['h', _channelF],
              ['e', 'c' * 64, '', 'reply'],
            ],
            content: 'a' * 1024,
            sig: '',
          ),
        for (final id in [_channelB, _channelC, _channelD, _channelE])
          _othersPost(id, now, 'new'),
        _othersPost(
          _channelD,
          now,
          'thread',
          tags: [
            ['e', 'b' * 64, '', 'reply'],
          ],
        ),
      ];
      final run = BackgroundRefresh(
        prepare: () async => true,
        refresh: notifier.refreshForBackgroundRun,
      );
      stall = count + 3;
      final result = run.run();
      try {
        await entered.future.timeout(const Duration(seconds: 4));
        await _settle();
        expect(session.lookups, isNotEmpty);
        run.expire();
        expect(await result, BackgroundRefreshOutcome.expired);
      } finally {
        resume.complete();
      }
      await _settle();
      // The queued write for C never reached the worker and E never queued.
      expect(count, stall);
      expect(await _pageIds(container, _channelC), hasLength(1));
      expect(await _pageIds(container, _channelE), hasLength(1));
      final previous = Map.of(session.starts);
      final later = _othersPost(_channelF, now, 'after replies');
      session.recentMessages = [later];
      await run.run();
      expect(session.starts[_channelF], greaterThan(previous[_channelF]!));
      expect(await _pageIds(container, _channelF), contains(later.id));
      expect(session.starts[_channelD], greaterThan(previous[_channelD]!));
      expect([
        for (final id in [_channelB, _channelC])
          if (session.starts[id]! > previous[id]!) id,
      ], hasLength(1));
    },
  );

  for (final edit in [true, false]) {
    test(
      'a ${edit ? "message edit" : "deletion"} after classification retires a pending write',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'buzz-mutation',
        );
        addTearDown(() => directory.delete(recursive: true));
        final container = _containerWithSavedPages(_GrantRelay(), directory);
        final store = container.read(savedMessageStoreProvider);
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        final windows = <String, SavedCatchUpWindow>{};
        for (final id in [_channelA, _channelB]) {
          await _savePage(container, id, [_othersPost(id, now - 60, 'saved')]);
          windows[id] = (
            coveredFrom: now - 60,
            events: [_othersPost(id, now, 'new')],
          );
        }
        final saved = await store.mergeCatchUp(
          _savedPageScope,
          windows,
          onPage: (id, result) {
            if (id == _channelA) {
              store.removeChannelEvents(_savedPageScope, _channelB, {
                windows[_channelB]!.events.single.id,
              }, edited: edit);
            }
          },
        );
        expect(saved, {_channelA});
        expect(await _pageIds(container, _channelB), hasLength(1));
      },
    );
  }
}
