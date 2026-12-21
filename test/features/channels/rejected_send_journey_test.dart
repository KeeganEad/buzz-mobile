import 'dart:async';
import 'dart:io';

import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channel_detail_page.dart';
import 'package:buzz/features/channels/channel_management_provider.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/features/channels/text_outbox_provider.dart';
import 'package:buzz/features/channels/text_outbox_rows.dart';
import 'package:buzz/shared/community/community.dart';
import 'package:buzz/shared/community/community_provider.dart';
import 'package:buzz/shared/drafts/compose_drafts_provider.dart';
import 'package:buzz/shared/me/me_assistants.dart';
import 'package:buzz/shared/mentions/agent_identity_provider.dart';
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
  _Chat(
    this.tester, {
    bool direct = false,
    bool solo = false,
    List<String>? others,
  }) : solo = solo {
    channel = ValueNotifier(
      solo
          ? Channel(
              id: '88888888-2222-4333-8444-555555555555',
              name: 'Solo',
              channelType: 'stream',
              visibility: 'private',
              labels: const ['buzz.solo'],
              description: '',
              createdBy: relay.pubkey,
              createdAt: DateTime(2025),
              memberCount: 2,
              isMember: true,
            )
          : direct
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
  final bool solo;
  final agent = nostr.Keys.generate().public;
  final relay = FakeRelay();
  final copied = <Object?>[];
  late final ValueNotifier<Channel> channel;

  /// The outbox membership the app holds. A test sets it to null and back to
  /// reload the community in place, or to another account to switch.
  /// The communities saved on this device: the one the app is signed in to,
  /// until a test removes it or changes its signer.
  late final communities = _HeldCommunities([
    saved(relay.keys.nsec, pubkey: relay.pubkey),
  ]);

  /// A saved community. Without a [pubkey], like a membership saved by an
  /// older build, only the session's own key has a cached pubkey.
  Community saved(
    String nsec, {
    String? id,
    String? relayUrl,
    String? pubkey,
  }) => Community(
    id: id ?? original.communityId,
    name: 'Example Org',
    relayUrl: relayUrl ?? 'https://relay.test',
    nsec: nsec,
    pubkey: pubkey,
    addedAt: DateTime(2025),
  );

  late final heldScope = NotifierProvider<_HeldScope, TextOutboxScope?>(
    () => _HeldScope(original),
  );
  late final TextOutboxScope original = (
    communityId: 'test-community',
    pubkey: relay.pubkey,
  );

  Future<void> Function()? beforeDiskAccess;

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
          if (solo) ...[
            // The owner's agent, a member of the Solo chat.
            meAssistantsProvider.overrideWith(
              (ref) async => [AgentDirectoryEntry(pubkey: agent)],
            ),
            meAssistantOwnershipProvider.overrideWith((ref, _) async => true),
            channelMembersProvider(channel.value.id).overrideWith(
              (ref) async => [
                ChannelMember(
                  pubkey: relay.pubkey,
                  role: 'owner',
                  joinedAt: DateTime(2025),
                ),
                ChannelMember(
                  pubkey: agent,
                  role: 'bot',
                  joinedAt: DateTime(2025),
                ),
              ],
            ),
          ],
          communityListProvider.overrideWith(() => communities),
          activeCommunityProvider.overrideWith((ref) async {
            final saved = await ref.watch(communityListProvider.future);
            return saved.firstOrNull;
          }),
          textOutboxScopeProvider.overrideWith((ref) => ref.watch(heldScope)),
          textOutboxStoreProvider.overrideWith((ref) {
            final store = TextOutboxStore(
              directory: () async {
                await beforeDiskAccess?.call();
                return directory;
              },
            );
            ref.onDispose(store.close);
            return store;
          }),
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
                          builder: (_, channel, _) => ChannelDetailPage(
                            channel: channel,
                            personalChat: solo,
                            initialAssistant: solo ? agent : null,
                          ),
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

  /// The last failure's snackbar covers the send button until it leaves.
  Future<void> clearToasts() async {
    ScaffoldMessenger.of(
      tester.element(find.byType(Scaffold).first),
    ).clearSnackBars();
    await tester.pumpAndSettle();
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
    for (var pass = 0; pass < 2; pass++) {
      await tester.pump();
      var done = false;
      unawaited(store.list(original).whenComplete(() => done = true));
      await waitFor(() => done, 'the outbox to catch up');
    }
    await tester.pumpAndSettle();
  }

  void setScope(TextOutboxScope? scope) => ProviderScope.containerOf(
    tester.element(find.byType(MaterialApp)),
  ).read(heldScope.notifier).set(scope);

  /// The text of every row saved for [account].
  Future<List<String>> savedTexts(TextOutboxScope account) async {
    final store = ProviderScope.containerOf(
      tester.element(find.byType(MaterialApp)),
    ).read(textOutboxStoreProvider);
    List<TextOutboxMessage>? rows;
    unawaited(store.list(account).then((list) => rows = list));
    await waitFor(() => rows != null, 'the saved rows');
    return [for (final row in rows!) row.draft.text];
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
    Future<void> Function()? duringWrite,
    Future<void> Function()? afterAnswer,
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
    final writing = Completer<void>();
    final release = Completer<void>();
    if (duringWrite != null) {
      beforeDiskAccess = () {
        beforeDiskAccess = null;
        writing.complete();
        return release.future;
      };
    }
    answer.complete();
    if (duringWrite != null) {
      await waitFor(() => writing.isCompleted, 'the refusal write');
      try {
        await duringWrite();
      } finally {
        release.complete();
      }
    }
    await afterAnswer?.call();
    // The composer reports the outcome once it has kept or saved the text.
    await waitFor(() => shown(find.byType(SnackBar)), 'the failure report');
    // Checked before [flush] moves the clock on, while the report is up.
    if (report != null) expect(report, findsOneWidget);
    await flush();
  }

  /// Sends [text] with nothing to bind it to: it stays in the composer, and
  /// nothing is sent.
  Future<void> sendBlocked(String text) async {
    await clearToasts();
    await type(text);
    await tester.tap(find.byIcon(BuzzIcons.arrowUp));
    await tester.pump();
    await waitFor(
      () => shown(find.text('Not sent. Try again in a moment.')),
      'the report',
    );
    expect(draft(), text);
    expect(published(), isNot(contains(text)));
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

    // The same community reloading in place, as a push lease update does,
    // leaves the outbox without a scope for a moment. The saved membership
    // still names the community and signer, so the refusal is saved at once,
    // once, for the same account, under the usual report, as the row shows
    // up once the scope is back.
    final ack = chat.relay.holdOk();
    final echo = chat.relay.holdEcho();
    await chat.sendRefused(
      'sixth',
      'restricted: not allowed here',
      meanwhile: () async {
        await chat.typeNext('newer');
        chat.setScope(null);
        await tester.pump();
      },
      duringWrite: () async {
        expect(find.byType(SnackBar), findsNothing);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(chat.published(), contains('newer'));
        await chat.typeNext('third draft');
      },
      afterAnswer: () async {
        await chat.waitFor(
          () => chat.shown(find.byType(SnackBar)),
          'the refusal save to finish',
        );
        // Completing the old save must not unlock the in-flight second send.
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(chat.published(), isNot(contains('third draft')));
        expect(chat.draft(), 'third draft');
        ack.complete();
        echo.complete();
      },
      report: find.text('Not sent: restricted: not allowed here'),
    );
    chat.setScope(chat.original);
    await tester.pump();
    // The list builds only the rows in view, so the store is the witness.
    expect(
      await chat.savedTexts(chat.original),
      unorderedEquals(['fourth', 'fifth', 'sixth']),
    );
    expect(chat.draft(), 'third draft');
    expect(chat.published().where((c) => c == 'sixth'), hasLength(1));

    // An older membership has no saved public key. Switch signers after
    // its refusal enters the store but before the write completes.
    final stranger = nostr.Keys.generate();
    final other = (communityId: 'other-community', pubkey: stranger.public);
    final original = chat.saved(chat.relay.keys.nsec);
    final next = chat.saved(stranger.nsec, id: other.communityId);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(MaterialApp)),
    );
    chat.communities.set([original, next]);
    await chat.sendRefused(
      'seventh',
      'restricted: not allowed here',
      meanwhile: () async {
        await chat.typeNext('newest');
      },
      duringWrite: () async {
        await chat.leave();
        chat.communities.set([next, original]);
        container
            .read(relayConfigProvider.notifier)
            .update(baseUrl: next.relayUrl, nsec: next.nsec);
        chat.setScope(other);
        await tester.pump();
        expect(container.read(myPubkeyProvider), other.pubkey);
      },
      report: find.text('Not sent. Saved to Not sent in Example Org.'),
    );
    expect(
      (await chat.savedTexts(chat.original)).where((t) => t == 'seventh'),
      hasLength(1),
    );
    expect(await chat.savedTexts(other), isEmpty);

    container
        .read(relayConfigProvider.notifier)
        .update(baseUrl: original.relayUrl, nsec: original.nsec);
    chat.communities.set([original]);
    chat.setScope(chat.original);
    await chat.open();

    // A different scope can also be showing before recovery starts.
    await chat.sendRefused(
      'already switched',
      'restricted: not allowed here',
      meanwhile: () async {
        await chat.typeNext('newest');
        chat.setScope(other);
        await tester.pump();
      },
      report: find.text('Not sent. Saved to Not sent in Example Org.'),
    );
    expect(await chat.savedTexts(chat.original), contains('already switched'));
    expect(await chat.savedTexts(other), isEmpty);
    expect(find.text('Not sent'), findsNothing);
    expect(find.text('already switched'), findsNothing);

    // Removing the community leaves nothing, so a message whose community is
    // gone when it is refused is dropped.
    chat.setScope(chat.original);
    await tester.pump();
    chat.communities.set(const []);
    await chat.sendRefused(
      'eighth',
      'restricted: not allowed here',
      meanwhile: () async {
        await chat.typeNext('newer');
        chat.setScope(null);
        await tester.pump();
      },
      report: find.textContaining('changed communities'),
    );

    // The same for a community kept under another signer.
    chat.setScope(chat.original);
    await tester.pump();
    chat.communities.set([original]);
    await chat.sendRefused(
      'ninth',
      'restricted: not allowed here',
      meanwhile: () async {
        await chat.typeNext('newest');
        // A stale public key must not hide a changed signing credential.
        chat.communities.set([
          chat.saved(stranger.nsec, pubkey: chat.relay.pubkey),
        ]);
        chat.setScope(other);
        await tester.pump();
      },
      report: find.textContaining('changed communities'),
    );

    // The same key is saved in another community, which must not stand in for
    // the one the message came from: with that one removed, it is dropped.
    chat.setScope(chat.original);
    await tester.pump();
    chat.communities.set([chat.saved(chat.relay.keys.nsec)]);
    await chat.sendRefused(
      'tenth',
      'restricted: not allowed here',
      meanwhile: () async {
        await chat.typeNext('newer');
        chat.setScope((
          communityId: 'twin-community',
          pubkey: chat.original.pubkey,
        ));
        chat.communities.set([
          chat.saved(chat.relay.keys.nsec, id: 'twin-community'),
        ]);
        await tester.pump();
      },
      report: find.textContaining('changed communities'),
    );

    // A community removed once the message is refused, while the shown one
    // is still the one it came from, leaves no row: the save checks again
    // after the write, and takes the row back out.
    chat.setScope(chat.original);
    chat.communities.set([chat.saved(chat.relay.keys.nsec)]);
    await tester.pump();
    await chat.sendRefused(
      'eleventh',
      'restricted: not allowed here',
      meanwhile: () => chat.typeNext('newest'),
      duringWrite: () async => chat.communities.set(const []),
      report: find.textContaining('changed communities'),
    );
    for (final account in [other, chat.original]) {
      final saved = await chat.savedTexts(account);
      for (final text in ['eighth', 'ninth', 'tenth', 'eleventh']) {
        expect(saved, isNot(contains(text)));
      }
    }

    // Sent while the scope is already null, as a reload in place leaves it:
    // the send is still made under the active community and its signer, so
    // the refusal saves one row there.
    chat.setScope(chat.original);
    chat.communities.set([chat.saved(chat.relay.keys.nsec)]);
    await tester.pump();
    chat.setScope(null);
    await tester.pump();
    await chat.sendRefused(
      'twelfth',
      'restricted: not allowed here',
      meanwhile: () => chat.typeNext('newer'),
      report: find.text('Not sent: restricted: not allowed here'),
    );
    expect(
      (await chat.savedTexts(chat.original)).where((t) => t == 'twelfth'),
      hasLength(1),
    );

    // With no scope and no saved community to bind it to, a refusal couldn't
    // keep the text, so nothing is sent and the draft stays where it is.
    chat.communities.set(const []);
    await chat.sendBlocked('thirteenth');

    // The same while the session is still on another relay than the active
    // community's: nothing is bound to a community it isn't sent to.
    chat.communities.set([
      chat.saved(
        chat.relay.keys.nsec,
        id: 'next-community',
        relayUrl: 'https://next.test',
      ),
    ]);
    await chat.sendBlocked('fourteenth');
    expect(
      await chat.savedTexts((
        communityId: 'next-community',
        pubkey: chat.original.pubkey,
      )),
      isEmpty,
    );
    // The other community's saved-chat preview read ends on a short timer.
    await tester.pump(const Duration(milliseconds: 300));
  });

  testWidgets('a refused Solo message sent while the scope was null is kept', (
    tester,
  ) async {
    final chat = _Chat(tester, solo: true);
    await chat.start(directory);
    chat.setScope(null);
    await tester.pump();
    await chat.sendRefused(
      'solo',
      'restricted: not allowed here',
      meanwhile: () => chat.typeNext('newer'),
    );
    expect(await chat.savedTexts(chat.original), ['solo']);
    expect(chat.draft(), 'newer');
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

class _HeldCommunities extends CommunityListNotifier {
  _HeldCommunities(this.initial);
  final List<Community> initial;

  @override
  Future<List<Community>> build() async => initial;

  void set(List<Community> communities) => state = AsyncData(communities);
}

class _HeldScope extends Notifier<TextOutboxScope?> {
  _HeldScope(this.initial);
  final TextOutboxScope initial;

  @override
  TextOutboxScope? build() => initial;

  void set(TextOutboxScope? scope) => state = scope;
}

class _Resumed extends AppLifecycleNotifier {
  @override
  AppLifecycleState build() => AppLifecycleState.resumed;
}
