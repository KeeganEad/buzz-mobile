import 'dart:async';
import 'dart:io';

import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channel_detail_page.dart';
import 'package:buzz/features/channels/channel_management_provider.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/features/channels/text_outbox_provider.dart';
import 'package:buzz/features/channels/text_outbox_rows.dart';
import 'package:buzz/shared/drafts/compose_drafts_provider.dart';
import 'package:buzz/shared/outbox/text_outbox_store.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/buzz_icons.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:hooks_riverpod/hooks_riverpod.dart';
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

final _otherChannel = Channel(
  id: '99999999-2222-4333-8444-555555555555',
  name: 'random',
  channelType: 'stream',
  visibility: 'open',
  description: 'Off topic',
  createdBy: 'abc123',
  createdAt: DateTime(2025),
  memberCount: 5,
  isMember: true,
);

/// The channel page behind a launcher, on the in-memory relay and an outbox
/// kept in [directory], with the outbox runner running as it does in the app.
class _Chat {
  _Chat(this.tester, {bool direct = false, List<String>? others}) {
    channel = ValueNotifier(
      direct
          ? Channel(
              id: '77777777-2222-4333-8444-555555555555',
              name: 'dm',
              channelType: 'dm',
              visibility: 'private',
              description: '',
              createdBy: relay.pubkey,
              createdAt: DateTime(2025),
              memberCount: 2,
              isMember: true,
              participantPubkeys: [
                relay.pubkey,
                ...(others ?? ['a' * 64]),
              ],
            )
          : _channel,
    );
  }

  final WidgetTester tester;
  final relay = FakeRelay();
  final copied = <Object?>[];
  late final ValueNotifier<Channel> channel;

  Future<void> start(Directory directory, {bool open = true}) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') copied.add(call.arguments);
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          ...relay.overrides,
          savedPrefsProvider.overrideWithValue(prefs),
          appLifecycleProvider.overrideWith(_Resumed.new),
          textOutboxSupportedProvider.overrideWithValue(true),
          textOutboxScopeProvider.overrideWithValue((
            communityId: 'test-community',
            pubkey: relay.pubkey,
          )),
          textOutboxDirectoryProvider.overrideWith((_) async => directory),
        ],
        child: Consumer(
          builder: (context, ref, _) {
            ref.watch(textOutboxRunnerProvider);
            return MaterialApp(
              theme: AppTheme.light(),
              home: Builder(
                builder: (context) => Scaffold(
                  body: TextButton(
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => ValueListenableBuilder(
                          valueListenable: channel,
                          builder: (_, channel, _) =>
                              ChannelDetailPage(channel: channel),
                        ),
                      ),
                    ),
                    child: const Text('Open chat'),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
    if (open) await this.open();
  }

  Future<void> open() async {
    await tester.tap(find.text('Open chat'));
    await tester.pumpAndSettle();
    await flush();
  }

  Future<void> leave() async {
    Navigator.of(tester.element(find.byType(ChannelDetailPage))).pop();
    await tester.pumpAndSettle();
  }

  /// Polls until [ready], giving the outbox's isolate, which runs in real
  /// time, as long as a slow machine needs before the test fails.
  Future<void> waitFor(bool Function() ready, String what) async {
    final stopwatch = Stopwatch()..start();
    while (!ready()) {
      if (stopwatch.elapsed >= const Duration(seconds: 30)) {
        fail('Timed out waiting for $what');
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      // A frame that doesn't move the clock: polling for the outbox's disk
      // work must not run the fake timers a test means to advance itself.
      await tester.pump();
    }
  }

  bool shown(Finder finder) => finder.evaluate().isNotEmpty;

  /// Waits for every outbox write so far, and the reload it triggers, to
  /// reach the screen. The store runs its work in order, so a read queued now
  /// finishes after them. The read runs in the test's own zone, which
  /// [waitFor] keeps pumping.
  Future<void> flush() async {
    final container = ProviderScope.containerOf(
      tester.element(find.byType(MaterialApp)),
    );
    final store = container.read(textOutboxStoreProvider);
    final scope = container.read(textOutboxScopeProvider)!;
    for (var pass = 0; pass < 2; pass++) {
      await tester.pump();
      var done = false;
      unawaited(store.list(scope).whenComplete(() => done = true));
      await waitFor(() => done, 'the outbox to catch up');
    }
    await tester.pumpAndSettle();
  }

  String draft() =>
      tester.widget<TextField>(find.byType(TextField)).controller!.text;

  Future<void> type(String text) async {
    if (find.byType(TextField).evaluate().isEmpty) {
      await tester.tap(find.byKey(const ValueKey('collapsed-composer-input')));
      await tester.pumpAndSettle();
    }
    await tester.enterText(find.byType(TextField), text);
    await tester.pumpAndSettle();
  }

  /// Sends [text] to a relay that answers [reason] only after [meanwhile]
  /// has run, as when the person moves on before the answer arrives.
  Future<void> sendRefused(
    String text,
    String reason, {
    Future<void> Function()? meanwhile,
    Finder? report,
  }) async {
    // The last failure's snackbar covers the send button until it leaves.
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
    final answer = Completer<void>();
    relay.rejectNext(
      reason,
      after: answer.future,
      match: (event) =>
          event.kind == EventKind.streamMessage && event.content == text,
    );
    await type(text);
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await tester.pump();
    expect(draft(), isEmpty, reason: 'the send cleared the composer');
    await meanwhile?.call();
    answer.complete();
    // The composer reports the outcome once it has kept or saved the text.
    await waitFor(() => shown(find.byType(SnackBar)), 'the failure report');
    // Checked before [flush] moves the clock on, while the report is up.
    if (report != null) expect(report, findsOneWidget);
    await flush();
  }

  /// Starts a newer draft while the send is in flight. The row for that send
  /// keeps animating, so the page never settles until the answer arrives.
  Future<void> typeNext(String text) async {
    await tester.enterText(find.byType(TextField), text);
    await tester.pump();
  }

  List<String> published() => [
    for (final event in relay.published)
      if (event.kind == EventKind.streamMessage) event.content,
  ];
}

void main() {
  late Directory directory;

  setUp(() => directory = Directory.systemTemp.createTempSync('rejected-send'));
  tearDown(() => directory.deleteSync(recursive: true));

  testWidgets('a send the relay refuses keeps its text, in the composer when '
      'it can and as a Not sent row when the composer has moved on', (
    tester,
  ) async {
    final chat = _Chat(tester);
    await chat.start(directory);

    // Nothing new was typed: the text goes back, and there is no second copy.
    await chat.sendRefused('first', 'invalid: not allowed');
    expect(chat.draft(), 'first');
    expect(find.text('Not sent'), findsNothing);

    // A passing refusal is the sender's to retry: behavior is unchanged.
    await tester.enterText(find.byType(TextField), '');
    await chat.sendRefused(
      'second',
      'rate-limited: slow down',
      meanwhile: () => chat.typeNext('newer'),
    );
    expect(chat.draft(), 'newer');
    expect(find.text('Not sent'), findsNothing);

    // A final refusal after a newer draft would lose the text; it waits as a
    // row instead, and the newer draft stays where it is.
    await tester.enterText(find.byType(TextField), '');
    await chat.sendRefused(
      'third',
      'restricted: not allowed here',
      meanwhile: () => chat.typeNext('newest'),
    );
    await chat.waitFor(
      () => chat.shown(find.text('Not sent')),
      'the saved row to load',
    );
    expect(chat.draft(), 'newest');
    expect(find.byType(TextOutboxRows), findsOneWidget);
    expect(find.text('Not sent'), findsOneWidget);
    expect(find.text('third'), findsOneWidget);
    expect(find.bySemanticsLabel('Retry: third'), findsOneWidget);
    // Saving it did not send it again.
    expect(chat.published().where((c) => c == 'third'), hasLength(1));

    await tester.tap(find.text('Copy text'));
    await tester.pump();
    expect(chat.copied, [
      {'text': 'third'},
    ]);

    await tester.tap(find.text('Discard'));
    await tester.pumpAndSettle();
    // The confirmation's own button is the second Discard on screen.
    await tester.tap(find.text('Discard').last);
    await chat.waitFor(
      () => !chat.shown(find.text('Not sent')),
      'the discarded row to go',
    );
    // The confirmation took focus, and the composer folded with its draft.
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('collapsed-composer-input')),
        matching: find.textContaining('newest'),
      ),
      findsOneWidget,
    );

    // Leaving before the answer arrives: there is no composer to give the
    // text back to, so the row is the only copy.
    await chat.sendRefused(
      'fourth',
      'restricted: not allowed here',
      meanwhile: chat.leave,
    );
    expect(find.byType(ChannelDetailPage), findsNothing);
    await chat.open();
    await chat.waitFor(
      () => chat.shown(find.text('Not sent')),
      'the saved row to load',
    );
    expect(find.text('Not sent'), findsOneWidget);
    expect(find.text('fourth'), findsOneWidget);

    // Moving to another conversation before the answer arrives: the row stays
    // in the one the message was written in.
    await chat.sendRefused(
      'fifth',
      'restricted: not allowed here',
      meanwhile: () async {
        chat.channel.value = _otherChannel;
        await tester.pump();
      },
    );
    expect(find.text('Not sent'), findsNothing);
    chat.channel.value = _channel;
    await chat.waitFor(
      () => find.text('Not sent').evaluate().length == 2,
      'both saved rows to load',
    );
    expect(find.text('Not sent'), findsNWidgets(2));
    expect(find.text('fifth'), findsOneWidget);
  });

  testWidgets('a draft replaced while the send was prepared does not erase it '
      'when the page is left before the refusal', (tester) async {
    final chat = _Chat(tester, direct: true);
    await chat.start(directory);

    // A direct message first looks up who is in it, which the relay holds.
    final lookup = chat.relay.holdReq();
    ProviderScope.containerOf(
      tester.element(find.byType(MaterialApp)),
    ).invalidate(channelMembersProvider(chat.channel.value.id));
    final answer = Completer<void>();
    chat.relay.rejectNext(
      'restricted: not allowed here',
      after: answer.future,
      match: (event) =>
          event.kind == EventKind.streamMessage && event.content == 'A',
    );
    await chat.type('A');
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await tester.pump();
    expect(chat.draft(), 'A', reason: 'nothing was shown, so nothing cleared');
    // B replaces the saved draft before A appears.
    await chat.typeNext('B');
    lookup.complete();
    await chat.waitFor(
      () => chat.published().contains('A'),
      'the message to be published',
    );
    await chat.leave();
    final requests = chat.relay.reqs.length;
    final lookups = chat.relay.queries.length;
    answer.complete();
    await chat.waitFor(
      () => chat.shown(find.byType(SnackBar)),
      'the failure report',
    );
    await chat.flush();
    // Saving the row needed no roster: it did not ask the relay for one.
    expect(chat.relay.reqs, hasLength(requests));
    expect(chat.relay.queries, hasLength(lookups));

    await chat.open();
    await chat.waitFor(
      () => chat.shown(find.text('Not sent')),
      'the saved row to load',
    );
    expect(
      find.descendant(
        of: find.byType(TextOutboxRows),
        matching: find.text('A'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('collapsed-composer-input')),
        matching: find.textContaining('B'),
      ),
      findsOneWidget,
    );
  });

  testWidgets('a refused direct message keeps everyone it was sent to, so Retry '
      'still addresses a member the list on the channel lacks', (tester) async {
    final others = [for (var i = 0; i < 3; i++) nostr.Keys.generate().public];
    final newcomer = others.last;
    // The channel list, read first, predates the newcomer. The relay's roster,
    // read when the page opens, includes them.
    final chat = _Chat(tester, direct: true, others: others.take(2).toList());
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    NostrEvent roster(List<String> members, int createdAt) => chat.relay.sign(
      kind: 39002,
      createdAt: createdAt,
      tags: [
        ['d', chat.channel.value.id],
        ['p', chat.relay.pubkey],
        for (final member in members) ['p', member],
      ],
    );
    chat.relay.seed([roster(others.take(2).toList(), now - 600)]);
    await chat.start(directory, open: false);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(MaterialApp)),
    );
    // The mention check finds the conversation in the channel list.
    container
        .read(channelsProvider.notifier)
        .rememberOpened(chat.channel.value);
    await container.read(channelsProvider.future);
    chat.relay.seed([roster(others, now)]);
    container
        .read(composeDraftsProvider.notifier)
        .save(
          key: composeDraftKey(chat.channel.value.id),
          channelId: chat.channel.value.id,
          text: 'hi @Cee',
          mentions: [ComposeDraftMention(start: 3, end: 7, pubkey: newcomer)],
        );
    await chat.open();

    final answer = Completer<void>();
    chat.relay.rejectNext(
      'auth-required: sign in first',
      after: answer.future,
      match: (event) =>
          event.kind == EventKind.streamMessage && event.content == 'hi @Cee',
    );
    await tester.tap(find.byKey(const ValueKey('collapsed-composer-input')));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await tester.pump();
    await chat.waitFor(
      () => chat.published().contains('hi @Cee'),
      'the message to be published',
    );
    bool addressed(NostrEvent event) =>
        event.tags.any((tag) => tag[0] == 'p' && tag[1] == newcomer);
    expect(chat.relay.published.last.content, 'hi @Cee');
    expect(addressed(chat.relay.published.last), isTrue);
    await chat.leave();
    answer.complete();
    await chat.waitFor(
      () => chat.shown(find.byType(SnackBar)),
      'the failure report',
    );
    await chat.flush();

    await chat.open();
    await chat.waitFor(
      () => chat.shown(find.text('Not sent')),
      'the saved row to load',
    );
    await tester.tap(find.text('Retry'));
    await chat.waitFor(
      () => chat.published().where((c) => c == 'hi @Cee').length == 2,
      'the retry to be published',
    );
    expect(addressed(chat.relay.published.last), isTrue);
    await chat.waitFor(
      () => !chat.shown(find.text('Not sent')),
      'the accepted row to go',
    );
    await chat.flush();
  });

  testWidgets('saving a refused message leaves another queued message in its '
      'backoff', (tester) async {
    final chat = _Chat(tester);
    await chat.start(directory);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(MaterialApp)),
    );
    final store = container.read(textOutboxStoreProvider);
    int attempts() => chat.published().where((c) => c == 'queued').length;

    // The relay answers a passing error three times, so the runner backs off
    // 2 s, 4 s and then 8 s before it tries again.
    for (var i = 0; i < 3; i++) {
      chat.relay.rejectNext(
        'error: try later',
        match: (event) =>
            event.kind == EventKind.streamMessage && event.content == 'queued',
      );
    }
    unawaited(
      store.enqueue(container.read(textOutboxScopeProvider)!, 'queued-id', (
        channelId: _channel.id,
        parentId: null,
        rootId: null,
        text: 'queued',
        content: 'queued',
        recipients: const [],
        tags: const [],
        implicitSoloAgent: null,
        personal: false,
        dmPartners: null,
        mentions: null,
      )),
    );
    await chat.waitFor(() => attempts() == 1, 'the first attempt');
    await tester.pump(const Duration(milliseconds: 2100));
    await chat.waitFor(() => attempts() == 2, 'the second attempt');
    await tester.pump(const Duration(milliseconds: 4100));
    await chat.waitFor(() => attempts() == 3, 'the third attempt');

    // Now it waits 8 s. Waiting for the disk below runs no fake time, so only
    // the explicit pump after it can end that wait. A refused message saved
    // as a row meanwhile is not a reason to try again early.
    final answer = Completer<void>();
    chat.relay.rejectNext(
      'restricted: not allowed here',
      after: answer.future,
      match: (event) =>
          event.kind == EventKind.streamMessage && event.content == 'refused',
    );
    await chat.type('refused');
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await tester.pump();
    await chat.typeNext('newer');
    answer.complete();
    await chat.waitFor(
      () => chat.shown(find.text('Not sent')),
      'the refused row to load',
    );
    await chat.flush();
    expect(attempts(), 3);

    // Discarding that row isn't either.
    await tester.tap(find.text('Discard'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Discard').last);
    await chat.waitFor(
      () => !chat.shown(find.text('Not sent')),
      'the discarded row to go',
    );
    await chat.flush();
    expect(attempts(), 3);

    // It still goes when its own wait is over, and the accepted row leaves
    // the outbox before the test ends.
    await tester.pump(const Duration(seconds: 8));
    await chat.waitFor(() => attempts() == 4, 'the fourth attempt');
    await chat.waitFor(
      () => !chat.shown(find.text('Pending')),
      'the accepted row to go',
    );
    await chat.flush();
  });

  testWidgets('a refused send that cannot be saved says so', (tester) async {
    // A file where the outbox's folder should be makes every write fail.
    final blocker = File('${directory.path}/blocker')..writeAsStringSync('x');
    final chat = _Chat(tester);
    await chat.start(Directory('${blocker.path}/outbox'));

    await chat.sendRefused(
      'lost',
      'restricted: not allowed here',
      meanwhile: () => chat.typeNext('newer'),
      report: find.textContaining('Couldn’t save this message on your device'),
    );
    expect(chat.draft(), 'newer');
    expect(find.text('Not sent'), findsNothing);
  });
}

class _Resumed extends AppLifecycleNotifier {
  @override
  AppLifecycleState build() => AppLifecycleState.resumed;
}
