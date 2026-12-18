import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channel_detail_page.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/read_state/read_state_provider.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/fake_relay.dart';

const _channelId = '11111111-2222-4333-8444-555555555555';

final _channel = Channel(
  id: _channelId,
  name: 'general',
  channelType: 'stream',
  visibility: 'open',
  description: 'General discussion',
  createdBy: 'abc123',
  createdAt: DateTime(2025),
  memberCount: 5,
  isMember: true,
);

void main() {
  for (final burst in [17, 120]) {
    testWidgets('Search fills once at the edge of a $burst-message second', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      tester.view.physicalSize = const Size(390, 570);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final relay = FakeRelay();
      const second = 1751500000;
      final author = nostr.Keys('1'.padLeft(64, '0'));
      NostrEvent message(String text, int time, [int? ms]) => relay.sign(
        author: author,
        kind: EventKind.streamMessage,
        content: text,
        createdAt: time,
        tags: [
          ['h', _channelId],
          if (ms != null) ['ms', '$ms'],
        ],
      );
      // The first page takes eight rows by ID. In the shorter burst that
      // puts row 13 on screen but leaves its neighbor 12 on page two.
      final hit = message('search hit', second + 1);
      relay.seed([
        for (var i = 0; i < burst; i++) message('row $i', second, i),
        hit,
        for (var i = 0; i < 41; i++) message('later $i', second + 2 + i),
      ]);
      int reads() => relay.queries
          .expand((q) => q)
          .where((f) => f['top_level'] == true)
          .length;
      var opens = 0;
      Future<void> open({
        String? id,
        bool search = false,
        bool settle = true,
      }) async {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              ...relay.overrides,
              savedPrefsProvider.overrideWithValue(prefs),
              appLifecycleProvider.overrideWith(_Resumed.new),
            ],
            child: MaterialApp(
              theme: AppTheme.light(),
              home: ChannelDetailPage(
                key: ValueKey(opens++),
                channel: _channel,
                initialMessageId: id,
                targetsAwaitWindow: search,
              ),
            ),
          ),
        );
        if (settle) await tester.pumpAndSettle();
      }

      await open();
      expect(reads(), 1);
      await open(id: relay.stored.last.id, search: true);
      expect(reads(), 1);
      await open(id: hit.id);
      if (burst == 120) {
        // A failed page leaves the target usable. Reopening can retry.
        relay.failQuery((filter) => filter.containsKey('before_id'));
        await open(id: hit.id, search: true);
        expect(find.text('search hit'), findsOneWidget);
        expect(reads(), 2);
        final held = relay.holdQuery();
        await open(id: hit.id, search: true, settle: false);
        for (var i = 0; i < 10 && reads() < 3; i++) {
          await tester.pump();
        }
        await tester.pump();
        expect(find.text('search hit'), findsOneWidget);
        expect(reads(), 3);
        await open(settle: false);
        held.complete();
        await tester.pumpAndSettle();
        expect(find.text('later 40'), findsOneWidget);
        await open(id: hit.id, search: true);
        expect(find.text('search hit'), findsOneWidget);
        expect(reads(), 3);
        return;
      }
      expect(find.text('row 13'), findsOneWidget);
      expect(find.text('row 12'), findsNothing);
      expect(reads(), 1);
      final y = tester.getTopLeft(find.text('search hit')).dy;
      await open(id: hit.id, search: true);
      expect(find.text('row 12'), findsOneWidget);
      expect(reads(), 2);
      expect(tester.getTopLeft(find.text('search hit')).dy, closeTo(y, 1));
      await open(id: hit.id, search: true);
      expect(reads(), 2);
    });
  }

  testWidgets('a Search open reads a hit by ID only when the newest window '
      'lacks it, once however often it is reopened', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final relay = FakeRelay();
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    NostrEvent message(String text, int createdAt) => relay.sign(
      kind: EventKind.streamMessage,
      content: text,
      createdAt: createdAt,
      tags: [
        ['h', _channelId],
      ],
    );
    // With 49 newer posts, the first window splits this second by ID.
    final pair = [message('one', now - 1000), message('two', now - 1000)]
      ..sort((a, b) => a.id.compareTo(b.id));
    // A tall pinned unread keeps the viewport from fitting the oldest row.
    final oldHit = message('old hit\n' * 24, now - 9000);
    final oldHit2 = message('second old hit', now - 8000);
    final recentHit = message('recent hit', now - 30);
    relay.seed([
      oldHit,
      oldHit2,
      for (var i = 0; i < 60; i++) message('filler $i', now - 7000 + i * 100),
      ...pair,
      for (var i = 0; i < 48; i++) message('new $i', now - 900 + i),
      recentHit,
    ]);
    int idReads() =>
        relay.reqs
            .where(
              (req) => req
                  .skip(2)
                  .cast<Map<String, dynamic>>()
                  .any((filter) => filter.containsKey('ids')),
            )
            .length +
        relay.queries
            .where((filters) => filters.any((f) => f.containsKey('ids')))
            .length;

    Future<void> show(Widget page) => tester.pumpWidget(
      ProviderScope(
        overrides: [
          ...relay.overrides,
          savedPrefsProvider.overrideWithValue(prefs),
          appLifecycleProvider.overrideWith(_Resumed.new),
        ],
        child: MaterialApp(theme: AppTheme.light(), home: page),
      ),
    );
    var opens = 0;
    Widget hit(NostrEvent event) => ChannelDetailPage(
      // A new key per open, as the pane gives a reopened result.
      key: ValueKey(opens++),
      channel: _channel,
      initialMessageId: event.id,
      targetsAwaitWindow: true,
    );

    // A cold open of a recent hit waits for the window, which holds it,
    // through a failed first load and its Retry.
    relay.failQuery(
      (filter) => filter['top_level'] == true,
      body: '{"error":"query timed out"}',
    );
    await show(hit(recentHit));
    await tester.pumpAndSettle();
    expect(find.text('Failed to load messages'), findsOneWidget);
    expect(idReads(), 0);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.text('recent hit'), findsOneWidget);
    expect(idReads(), 0);

    // Re-taps while the read for an older hit is unanswered share it.
    final admitted = relay.holdReq();
    for (var tap = 0; tap < 4; tap++) {
      await show(hit(oldHit));
      await tester.pump();
    }
    expect(idReads(), 1);
    admitted.complete();
    await tester.pumpAndSettle();
    expect(find.textContaining('old hit'), findsOneWidget);
    expect(idReads(), 1);

    // A detached hit cannot fetch nearby history. Keep it pinned as an
    // unread while opening the oldest hit in the window.
    int olderReads() => relay.queries
        .expand((q) => q)
        .where((f) => f.containsKey('before_id') && f['top_level'] == true)
        .length;
    expect(olderReads(), 0);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(ChannelDetailPage)),
      listen: false,
    );
    expect(
      container
          .read(readStateProvider.notifier)
          .markContextUnread('msg:${oldHit.id}', channelId: _channelId),
      isTrue,
    );
    await show(hit(pair.first));
    await tester.pumpAndSettle();
    expect(find.text(pair.first.content), findsOneWidget);
    expect(find.text(pair.last.content), findsOneWidget);
    expect(olderReads(), 1);

    // An open abandoned while offline sends nothing once back online.
    final authenticated = relay.holdAuth();
    relay.drop();
    await tester.pump(const Duration(seconds: 2));
    await show(hit(oldHit2));
    await tester.pump();
    await show(const SizedBox.shrink());
    authenticated.complete();
    await tester.pump(const Duration(seconds: 10));
    expect(idReads(), 1);

    // Opened again online, it reads the hit, once.
    await show(hit(oldHit2));
    await tester.pumpAndSettle();
    expect(find.text('second old hit'), findsOneWidget);
    expect(idReads(), 2);

    // A chat left long enough to stop following live catches up on reopen,
    // and that window holds a hit newer than its cached rows.
    await show(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 31));
    final newerHit = message('newer hit', now - 5);
    relay.seed([newerHit]);
    await show(hit(newerHit));
    await tester.pumpAndSettle();
    expect(find.text('newer hit'), findsOneWidget);
    expect(idReads(), 2);
  });

  testWidgets('other opens read a target at once, and a reopen that joined '
      'a read that timed out offline still lands on it', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final relay = FakeRelay();
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    NostrEvent message(String text, int createdAt) => relay.sign(
      kind: EventKind.streamMessage,
      content: text,
      createdAt: createdAt,
      tags: [
        ['h', _channelId],
      ],
    );
    final oldHit = message('old hit', now - 9000);
    final recentHit = message('recent hit', now - 30);
    relay.seed([
      oldHit,
      for (var i = 0; i < 60; i++) message('filler $i', now - 7000 + i * 100),
      recentHit,
    ]);
    int idReads() => relay.reqs
        .where(
          (req) => req
              .skip(2)
              .cast<Map<String, dynamic>>()
              .any((filter) => filter.containsKey('ids')),
        )
        .length;
    Future<void> show(Widget page) => tester.pumpWidget(
      ProviderScope(
        overrides: [
          ...relay.overrides,
          savedPrefsProvider.overrideWithValue(prefs),
          appLifecycleProvider.overrideWith(_Resumed.new),
        ],
        child: MaterialApp(theme: AppTheme.light(), home: page),
      ),
    );
    var opens = 0;
    // An Activity, push or link open: no wait for the window.
    Widget open(NostrEvent event) => ChannelDetailPage(
      key: ValueKey(opens++),
      channel: _channel,
      initialMessageId: event.id,
    );

    await show(open(recentHit));
    await tester.pumpAndSettle();
    expect(find.text('recent hit'), findsOneWidget);
    expect(idReads(), 1, reason: 'a cold open reads its target at once');

    // Offline: the first open's read is held, its page closes, and a
    // reopen 7 s later joins that read just before it times out.
    final authenticated = relay.holdAuth();
    relay.drop();
    await tester.pump(const Duration(seconds: 2));
    await show(open(oldHit));
    await tester.pump(const Duration(seconds: 1));
    await show(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 6));
    await show(open(oldHit));
    await tester.pump(const Duration(seconds: 3));
    authenticated.complete();
    await tester.pumpAndSettle();
    expect(find.text('old hit'), findsOneWidget);
    expect(idReads(), 2);
  });
}

class _Resumed extends AppLifecycleNotifier {
  @override
  AppLifecycleState build() => AppLifecycleState.resumed;
}
