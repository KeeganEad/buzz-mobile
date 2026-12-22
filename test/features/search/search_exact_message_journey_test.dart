import 'dart:async';

import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channel_detail_page.dart';
import 'package:buzz/features/channels/channel_messages_provider.dart';
import 'package:buzz/features/channels/thread_detail_page.dart';
import 'package:buzz/features/channels/timeline_message.dart';
import 'package:buzz/features/search/search_page.dart';
import 'package:buzz/shared/relay/channel_event_order.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/read_state/read_state_provider.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/widgets/adaptive_conversation_pane.dart';
import 'package:buzz/shared/widgets/bottom_up_page_route.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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
  for (final (burst, leave) in [
    (17, 'stay'),
    (17, 'back'),
    (17, 'immediate back'),
    (17, 'other timeline'),
    (17, 'wide close'),
    (17, 'wide immediate close'),
    (17, 'thread'),
    (17, 'wide dialog'),
    (120, 'stay'),
    (120, 'latest'),
    (120, 'second hit'),
    (120, 'Page Up'),
    (120, 'Page Down'),
    (320, 'oldest hidden Page Up'),
    (120, 'oldest hit'),
    (120, 'both oldest'),
    (120, 'unscrollable'),
    (120, 'newer'),
    (120, 'jump'),
    (120, 'touched jump'),
    (120, 'oldest retry'),
    (320, 'oldest hidden'),
    (320, 'oldest hidden held Latest'),
    (320, 'oldest hidden held Back'),
    (320, 'oldest hidden reverse drag'),
    (320, 'oldest hidden reverse tap'),
    (570, 'oldest hidden held thread'),
    (570, 'oldest hidden Latest during'),
    (320, 'oldest hidden Latest touched during'),
    (570, 'oldest hidden capped'),
    (570, 'oldest hidden reverse drag'),
    (570, 'oldest hidden reverse tap'),
    (320, 'oldest hidden live during'),
    (320, 'oldest hidden live after'),
    (120, 'join'),
    (120, 'failure'),
  ]) {
    testWidgets('Search fills once at $burst rows (leave=$leave)', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final wide = leave.startsWith('wide');
      tester.view.physicalSize = wide
          ? const Size(1024, 640)
          : Size(390, leave == 'unscrollable' ? 400 : 570);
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
      final latest = relay.stored.last;
      // A short jump keeps the list anchored away from index zero, so
      // following must actively bring a new post into view.
      final keyboardHit = relay.stored.firstWhere(
        (e) => e.content == (leave == 'Page Down' ? 'later 32' : 'later 4'),
      );
      final down = leave == 'Page Down';
      final replyRoot = down ? latest : keyboardHit;
      if (down || leave == 'Page Up') {
        relay.seed([
          relay.sign(
            kind: EventKind.channelThreadSummary,
            content:
                '{"reply_count":1,"descendant_count":1,'
                '"last_reply_at":${second + 60},"participants":["${author.public}"]}',
            createdAt: second + 60,
            tags: [
              ['h', _channelId],
              ['e', replyRoot.id],
            ],
          ),
        ]);
      }
      if (leave.startsWith('oldest hidden') || leave == 'unscrollable') {
        // Pages of job events advance the relay cursor without adding rows.
        final ordered =
            relay.stored.where((e) => e.createdAt == second).toList()
              ..sort((a, b) => a.id.compareTo(b.id));
        for (final event in [
          ...ordered.skip(8).take(burst - 20),
          if (leave == 'unscrollable')
            ...relay.stored.where(
              (e) => e.createdAt > hit.createdAt && e != latest,
            ),
        ]) {
          relay.stored[relay.stored.indexOf(event)] = NostrEvent.fromJson({
            ...event.toJson(),
            'kind': EventKind.jobProgress,
          });
        }
      }
      int reads() => relay.queries
          .expand((q) => q)
          .where((f) => f['top_level'] == true)
          .length;
      int noticeReads() => relay.queries
          .expand((q) => q)
          .where(
            (f) => switch (f['kinds']) {
              [EventKind.systemMessage] => true,
              _ => false,
            },
          )
          .length;
      var opens = 0;
      Future<void> open({
        String? id,
        bool search = false,
        bool settle = true,
        bool closed = false,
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
              home: closed
                  ? const SizedBox.shrink()
                  : ChannelDetailPage(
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

      Future<void> cover(NavigatorState navigator) async {
        final messages = formatTimeline([hit]);
        unawaited(
          navigator.push(
            MaterialPageRoute<void>(
              builder: (_) => ThreadDetailPage(
                threadHead: messages.single,
                allMessages: messages,
                channelId: _channelId,
                currentPubkey: null,
                isMember: true,
                isArchived: false,
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump();
        expect(find.byType(ChannelDetailPage), findsNothing);
        expect(find.byType(ThreadDetailPage), findsOneWidget);
      }

      await open();
      expect(reads(), 1);
      if (leave != 'unscrollable') await open(id: latest.id, search: true);
      expect(reads(), 1);
      if (down || leave == 'Page Up') {
        await open(id: keyboardHit.id, search: true);
        if (down) {
          await tester.tap(
            find.byKey(const ValueKey('channel-jump-to-latest')),
          );
          await tester.pumpAndSettle();
        }
        final link = find.byKey(ValueKey('thread-summary-${replyRoot.id}'));
        expect(link, findsOneWidget);
        final focus = Focus.of(
          tester.element(
            find.descendant(of: link, matching: find.byType(Text)).first,
          ),
        );
        focus.requestFocus();
        await tester.pumpAndSettle();
        expect(focus.hasPrimaryFocus, isTrue);
        expect(reads(), 1);
        if (down) {
          final position = Scrollable.of(tester.element(link)).position;
          expect(position.pixels, position.minScrollExtent);
          await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
          await tester.pumpAndSettle();
          final remote = message(
            'remote arrival',
            DateTime.now().millisecondsSinceEpoch ~/ 1000 + 60,
          );
          relay.deliver(remote);
          await tester.pump(const Duration(milliseconds: 20));
          await tester.pumpAndSettle();
          expect(find.text(remote.content).hitTestable(), findsOneWidget);
          expect(position.pixels, position.minScrollExtent);
          expect(reads(), 1);
          return;
        }
        for (var i = 0; i < 4 && reads() == 1; i++) {
          await tester.sendKeyEvent(LogicalKeyboardKey.pageUp);
          await tester.pumpAndSettle();
        }
        expect(reads(), 2);
        return;
      }
      await open(id: hit.id);
      expect(noticeReads(), 1);
      if (burst == 17 && leave != 'stay') {
        final covered = leave == 'thread';
        await open(closed: true);
        final navigator = tester.state<NavigatorState>(find.byType(Navigator));
        Widget detail(BuildContext context) => ChannelDetailPage(
          channel: _channel,
          initialMessageId: hit.id,
          targetsAwaitWindow: true,
        );
        Future<PageRoute<void>> openResult() async {
          final route = wide
              ? BottomUpPageRoute<void>(
                  reducedMotion: false,
                  builder: (_) => const AdaptiveConversationDestination(
                    listToolbarSlots: 1,
                    child: SearchPage(),
                  ),
                )
              : MaterialPageRoute<void>(builder: detail);
          unawaited(navigator.push(route));
          await tester.pump();
          await tester.pump(route.transitionDuration);
          if (wide) {
            final pane = ConversationPaneScope.maybeOf(
              tester.element(find.byType(SearchPage)),
            )!;
            pane.open(hit.id, detail);
          }
          return route;
        }

        if (leave == 'wide dialog') {
          await openResult();
          final dialog = DialogRoute<void>(
            context: navigator.context,
            builder: (_) => const Dialog(),
          );
          unawaited(navigator.push(dialog));
          await tester.pumpAndSettle();
          expect(find.text('search hit'), findsOneWidget);
          expect(reads(), 1);
          navigator.pop();
          await tester.pumpAndSettle();
          expect(find.text('row 12'), findsOneWidget);
          expect(reads(), 2);
          return;
        }
        final held = relay.holdQuery();
        final route = await openResult();
        for (var i = 0; i < 10 && reads() < 2; i++) {
          await tester.pump();
        }
        expect(reads(), 2);
        final otherVisible = leave == 'other timeline';
        if (otherVisible) {
          final container = ProviderScope.containerOf(
            navigator.context,
            listen: false,
          );
          final notifier = container.read(
            channelMessagesProvider(_channelId).notifier,
          );
          addTearDown(notifier.registerVisibleTimeline());
        }
        if (covered) {
          await cover(navigator);
        } else {
          if (wide) {
            await tester.tap(find.byTooltip('Close search'));
            expect(route.isCurrent, isFalse);
          } else {
            navigator.pop();
          }
          if (leave == 'back' || leave == 'wide close') {
            await tester.pump();
            await tester.pump(route.reverseTransitionDuration ~/ 2);
            expect(route.animation!.status, AnimationStatus.reverse);
          }
          expect(find.byType(ChannelDetailPage), findsOneWidget);
        }
        held.complete();
        await tester.idle();
        expect(noticeReads(), otherVisible ? 2 : 1);
        await tester.pumpAndSettle();
        expect(noticeReads(), otherVisible ? 2 : 1);
        if (covered) {
          navigator.pop();
        } else {
          await openResult();
        }
        await tester.pumpAndSettle();
        expect(find.text('row 12'), findsOneWidget);
        expect(reads(), 2);
        expect(noticeReads(), 2);
        return;
      }
      if (burst >= 120) {
        if (leave != 'stay') {
          final rows = relay.stored.where((e) => e.createdAt == second).toList()
            ..sort((a, b) => a.id.compareTo(b.id));
          // Pages arrive by ID, but equal-second messages display by ms.
          List<NostrEvent> displayed(int count) =>
              rows.take(count).toList()
                ..sort(compareChannelTimelineEventsChronologically);
          if (leave == 'oldest retry' || leave.startsWith('oldest hidden')) {
            final failure = leave == 'oldest retry';
            // Hidden pages leave the oldest row on screen, so ordinary fill
            // spends its five pages before offering the button.
            final filled = failure ? 2 : 6;
            void failPage() => relay.failQuery((f) => f['top_level'] == true);
            if (failure) failPage();
            final held = leave.endsWith('during') ? relay.holdQuery() : null;
            await open(
              id: displayed(8).first.id,
              search: true,
              settle: held == null,
            );
            for (var i = 0; i < 10 && reads() < 2; i++) {
              await tester.pump();
            }
            expect(reads(), held == null ? filled : 2);
            final button = find.text('Load earlier messages');
            final container = ProviderScope.containerOf(
              tester.element(find.byType(ChannelDetailPage)),
            );
            bool loaded(String id) => container
                .read(channelMessagesProvider(_channelId))
                .value!
                .any((e) => e.id == id);
            void expectVisibleHistory() {
              expect(loaded(rows.last.id), isTrue);
              expect(
                rows
                    .skip(burst - 12)
                    .any((e) => find.text(e.content).evaluate().isNotEmpty),
                isTrue,
              );
            }

            if (leave.contains('Latest') && held != null) {
              await tester.pump(const Duration(milliseconds: 16));
              // The departing rows still fit when the held page lands.
              await tester.tap(
                find.byKey(const ValueKey('channel-jump-to-latest')),
              );
              if (leave.contains('touched')) {
                // A touch can cancel the scroll before it reports its end.
                await tester.pump(const Duration(milliseconds: 16));
                await tester.tapAt(const Offset(190, 230));
                await tester.dragFrom(
                  const Offset(190, 230),
                  const Offset(0, 80),
                );
                held.complete();
                await tester.pumpAndSettle();
                // The drag still spends its own five pages.
                expect(reads(), 7);
                expect(find.text('Load earlier messages'), findsOneWidget);
                return;
              }
              held.complete();
              await tester.pumpAndSettle();
              expect(find.text('later 40').hitTestable(), findsOneWidget);
              expect(reads(), 2);
              return;
            }
            if (leave.endsWith('Page Up')) {
              final context = tester.element(button);
              final position = Scrollable.of(context).position;
              Focus.of(context).requestFocus();
              await tester.pumpAndSettle();
              position.jumpTo(position.maxScrollExtent);
              await tester.pumpAndSettle();
              expect(position.pixels, position.maxScrollExtent);
              expect(reads(), filled);
              await tester.sendKeyEvent(LogicalKeyboardKey.pageUp);
              await tester.pumpAndSettle();
              expect(reads(), filled + 2);
              expectVisibleHistory();
              return;
            }
            if (leave.contains('held')) {
              final page = relay.holdQuery();
              await tester.tap(button);
              await tester.pump();
              expect(reads(), filled + 1);
              if (leave.endsWith('Back')) {
                await open(closed: true);
                page.complete();
                await tester.pumpAndSettle();
                expect(tester.takeException(), isNull);
                expect(reads(), filled + 1);
                return;
              }
              if (leave.endsWith('thread')) {
                final navigator = tester.state<NavigatorState>(
                  find.byType(Navigator),
                );
                await cover(navigator);
                page.complete();
                await tester.pumpAndSettle();
                expect(reads(), filled + 1);
                expect(
                  find.byKey(
                    const ValueKey('buzz-loading-indicator-spinner'),
                    skipOffstage: false,
                  ),
                  findsNothing,
                );
                navigator.pop();
                await tester.pumpAndSettle();
                expect(reads(), filled + 6);
                await tester.tap(button);
                await tester.pumpAndSettle();
                expect(reads(), filled + 7);
                expectVisibleHistory();
                return;
              }
              // A long jump replaces the list that built the button.
              final newest = find.text('later 40');
              expect(newest, findsNothing);
              await tester.tap(
                find.byKey(const ValueKey('channel-jump-to-latest')),
              );
              await tester.pumpAndSettle();
              expect(newest, findsOneWidget);
              page.complete();
              await tester.pumpAndSettle();
              expect(reads(), filled + 1);
              for (var i = 0; i < 24 && reads() == filled + 1; i++) {
                await tester.dragFrom(
                  const Offset(190, 155),
                  const Offset(0, 300),
                );
                await tester.pump(const Duration(milliseconds: 350));
                await tester.pump();
              }
              expect(reads(), filled + 2);
              await tester.pumpAndSettle();
              expectVisibleHistory();
              return;
            }
            if (leave.contains('live')) {
              if (held == null) expect(button, findsOneWidget);
              final live = message(
                'newer live post',
                DateTime.now().millisecondsSinceEpoch ~/ 1000 + 60,
              );
              relay.deliver(live);
              await tester.pump(const Duration(milliseconds: 20));
              await tester.pump(const Duration(milliseconds: 20));
              expect(loaded(live.id), isTrue);
              held?.complete();
              await tester.pumpAndSettle();
              expect(reads(), filled);
              expect(button, findsOneWidget);
            }
            final capped = leave.endsWith('capped');
            if (capped) {
              // One tap and five automatic continuations, all hidden.
              await tester.tap(button);
              await tester.pumpAndSettle();
              expect(reads(), filled + 6);
            }
            final interrupted = leave.contains('reverse')
                ? relay.holdQuery()
                : null;
            if (interrupted != null) {
              if (leave.endsWith('tap')) {
                await tester.tap(button);
              } else {
                await tester.dragFrom(
                  const Offset(190, 230),
                  const Offset(0, 40),
                );
              }
              await tester.pump();
              expect(reads(), filled + 1);
            }
            if (!leave.contains('live')) {
              await tester.dragFrom(
                const Offset(190, 230),
                const Offset(0, -30),
              );
              if (interrupted != null) {
                await tester.pump();
                expect(reads(), filled + 1);
                interrupted.complete();
              }
              await tester.pumpAndSettle();
              if (interrupted == null) {
                expect(reads(), capped ? filled + 6 : filled);
                expect(button, findsOneWidget);
              }
            }
            if (failure) {
              failPage();
              await tester.tap(button);
              await tester.pumpAndSettle();
              expect(reads(), filled + 1);
            }
            if (interrupted != null && burst == 570) {
              // The drag spends one of five pages. The tap starts five more.
              expect(reads(), filled + (leave.endsWith('tap') ? 6 : 5));
              expect(button, findsOneWidget);
            }
            if (interrupted == null || burst == 570) {
              await tester.tap(button);
              await tester.pumpAndSettle();
            }
            expect(reads(), filled + (burst == 570 ? 7 : 2));
            if (!failure) expectVisibleHistory();
            expect(button, findsNothing);
            return;
          }
          final initial = leave == 'both oldest' ? displayed(8).first : hit;
          final pending = leave == 'join' ? relay.holdQuery() : null;
          await open(id: initial.id, search: true, settle: pending == null);
          for (var i = 0; i < 10 && reads() < 2; i++) {
            await tester.pump();
          }
          await tester.pump();
          expect(find.text(initial.content), findsOneWidget);
          expect(find.text('Load earlier messages'), findsNothing);
          expect(reads(), leave == 'both oldest' ? 4 : 2);
          if (leave == 'touched jump') {
            await tester.tap(
              find.byKey(const ValueKey('channel-jump-to-latest')),
            );
            await tester.pump(const Duration(milliseconds: 16));
            final touch = await tester.startGesture(const Offset(190, 230));
            for (var i = 0; i < 3; i++) {
              await tester.pump(const Duration(milliseconds: 16));
            }
            await touch.up();
            await tester.pumpAndSettle();
            for (var i = 0; i < 12 && reads() == 2; i++) {
              await tester.dragFrom(
                const Offset(190, 155),
                const Offset(0, 300),
              );
              await tester.pumpAndSettle();
            }
            expect(reads(), 3);
            expect(noticeReads(), 3);
            return;
          }
          final boundary = rows[7].id;
          if (pending == null) await open(closed: true);
          if (leave == 'unscrollable') {
            // On a taller screen every loaded row fits, so no drag can ask
            // for more. Ordinary fill runs until the list reaches the start.
            tester.view.physicalSize = const Size(390, 1366);
            await open(id: displayed(8)[4].id, search: true);
            expect(find.text(latest.content), findsOneWidget);
            expect(find.text(rows.last.content), findsOneWidget);
            expect(reads(), 4);
            expect(noticeReads(), 3);
            return;
          }
          if (leave == 'latest') {
            await open();
            await tester.dragFrom(const Offset(190, 230), const Offset(0, 70));
            await tester.pumpAndSettle();
            expect(noticeReads(), 1);
            expect(reads(), 2);
          } else if (pending == null) {
            final cached = displayed(58);
            final secondHit = leave.contains('oldest')
                ? cached.first
                : cached[8];
            await open(id: secondHit.id, search: true);
            expect(find.text(secondHit.content), findsOneWidget);
            expect(find.text('Load earlier messages'), findsNothing);
            if (leave.contains('oldest')) {
              if (leave == 'both oldest') {
                // Neither open used the extra Search page, so ordinary fill ran.
                expect(reads(), 4);
                expect(noticeReads(), 4);
                return;
              }
              // The first hit already read ahead. Wait for an older gesture.
              expect(reads(), 2);
              expect(noticeReads(), 1);
              await tester.dragFrom(
                const Offset(190, 230),
                const Offset(0, 80),
              );
              await tester.pumpAndSettle();
              expect(reads(), 3);
              expect(noticeReads(), 2);
              return;
            }
            expect(reads(), 2);
            expect(noticeReads(), 1);
          }
          if (leave == 'jump' || leave == 'newer') {
            if (leave == 'jump') {
              await tester.tap(
                find.byKey(const ValueKey('channel-jump-to-latest')),
              );
              await tester.pump();
              await tester.pump(const Duration(milliseconds: 16));
            } else {
              await tester.dragFrom(
                const Offset(190, 230),
                const Offset(0, -50),
              );
            }
            await tester.pumpAndSettle();
            expect(reads(), 2);
            expect(noticeReads(), 1);
            expect(find.text('Load earlier messages'), findsNothing);
            if (leave == 'jump') return;
          }
          final removal = relay.sign(
            kind: EventKind.systemMessage,
            content: '{"type":"member_removed","actor":"alice","target":"bob"}',
            createdAt: second,
            tags: [
              ['h', _channelId],
              ['ms', '999'],
            ],
          );
          relay.seed([
            NostrEvent.fromJson({
              ...removal.toJson(),
              'id': (BigInt.parse(boundary, radix: 16) + BigInt.one)
                  .toRadixString(16)
                  .padLeft(64, '0'),
            }),
          ]);
          if (leave == 'latest') {
            for (var i = 0; i < 20 && noticeReads() == 1; i++) {
              await tester.dragFrom(
                const Offset(190, 160),
                const Offset(0, 250),
              );
              await tester.pumpAndSettle();
            }
            expect(reads(), 2);
            expect(
              find.byKey(const ValueKey('system-message-author-bob')),
              findsOneWidget,
            );
          } else {
            if (leave == 'failure') {
              relay.failQuery((f) => f['top_level'] == true);
            }
            final retry = pending ?? relay.holdQuery();
            await tester.dragFrom(const Offset(190, 200), const Offset(0, 80));
            await tester.pump();
            expect(reads(), pending == null ? 3 : 2);
            expect(noticeReads(), 1);
            retry.complete();
            await tester.pumpAndSettle();
            expect(reads(), pending == null ? 3 : 2);
          }
          expect(noticeReads(), 2);
          expect(
            relay.queries
                .expand((q) => q)
                .lastWhere(
                  (f) =>
                      (f['kinds'] as List).singleOrNull ==
                      EventKind.systemMessage,
                )['before_id'],
            boundary,
          );
          return;
        }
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
        expect(noticeReads(), 1);
        await tester.drag(find.text('search hit'), const Offset(0, 80));
        await tester.pumpAndSettle();
        expect(noticeReads(), 2);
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

  for (final (height, burst, newer, oldest, pages) in [
    (844.0, 75, 41, true, 3),
    (844.0, 40, 32, false, 2),
    (570.0, 40, 32, false, 2),
  ]) {
    testWidgets('Search shows consecutive rows at $height high '
        '(burst=$burst, oldest=$oldest)', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      tester.view.physicalSize = Size(390, height);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final relay = FakeRelay();
      final author = nostr.Keys('1'.padLeft(64, '0'));
      const second = 1751500000;
      NostrEvent message(String text, int time, [int ms = 0]) => relay.sign(
        author: author,
        kind: EventKind.streamMessage,
        content: text,
        createdAt: time,
        tags: [
          ['h', _channelId],
          ['ms', '$ms'],
        ],
      );
      final rows = [
        for (var i = 0; i < burst; i++) message('row $i', second, i),
      ];
      final after = message('search hit', second + 1);
      relay.seed([
        ...rows,
        after,
        for (var i = 0; i < newer; i++) message('later $i', second + 2 + i),
      ]);
      // The relay splits the burst by ID, but the list orders it by ms.
      final loaded =
          (rows.toList()..sort((a, b) => a.id.compareTo(b.id)))
              .take(49 - newer)
              .toList()
            ..sort(compareChannelTimelineEventsChronologically);
      final target = oldest ? loaded.first : after;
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
              channel: _channel,
              initialMessageId: target.id,
              targetsAwaitWindow: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(target.content).hitTestable(), findsOneWidget);
      final shown = [
        for (var i = 0; i < burst; i++)
          if (find.text('row $i').hitTestable().evaluate().isNotEmpty) i,
      ];
      expect(shown.length, greaterThan(3));
      final last = oldest ? shown.last : burst - 1;
      expect(shown, [for (var i = shown.first; i <= last; i++) i]);
      expect(
        relay.queries.expand((q) => q).where((f) => f['top_level'] == true),
        hasLength(pages),
      );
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

  testWidgets('status bar owns a retry through three older pages', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final relay = FakeRelay();
    final author = nostr.Keys('1'.padLeft(64, '0'));
    // Keep one visible row and enough hidden pages to exceed the gesture limit.
    relay.seed([
      for (var i = 0; i < 225; i++)
        relay.sign(
          author: author,
          kind: i == 224 ? EventKind.streamMessage : EventKind.jobProgress,
          content: 'row $i',
          createdAt: 1751500000 + i,
          tags: [
            ['h', _channelId],
          ],
        ),
    ]);
    int reads() => relay.queries
        .expand((q) => q)
        .where((f) => f['top_level'] == true)
        .length;
    relay.failQuery(
      (f) => f['top_level'] == true && f.containsKey('before_id'),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          ...relay.overrides,
          savedPrefsProvider.overrideWithValue(prefs),
          appLifecycleProvider.overrideWith(_Resumed.new),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: ChannelDetailPage(channel: _channel),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final retry = find.text('Load earlier messages');
    final point = tester.getCenter(retry);
    final pendingTap = tester
        .widget<TextButton>(
          find.ancestor(of: retry, matching: find.byType(TextButton)),
        )
        .onPressed!;
    final spinner = find.byKey(
      const ValueKey('buzz-loading-indicator-spinner'),
    );
    expect(reads(), 2);
    final first = relay.holdQuery();
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'flutter/status_bar',
      const JSONMethodCodec().encodeMethodCall(
        const MethodCall('handleScrollToTop'),
      ),
      (_) {},
    );
    await tester.pump();
    expect(spinner, findsOneWidget);
    expect(retry, findsNothing);
    await tester.tapAt(point);
    // A callback captured before the rebuild must not join the same read.
    pendingTap();
    expect(reads(), 3);
    final second = relay.holdQuery();
    first.complete();
    await tester.pump();
    await tester.pump();
    expect(reads(), 4);
    expect(spinner, findsOneWidget);
    second.complete();
    await tester.pumpAndSettle();
    expect(reads(), 5);
    expect(retry.hitTestable(), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
}

class _Resumed extends AppLifecycleNotifier {
  @override
  AppLifecycleState build() => AppLifecycleState.resumed;
}
