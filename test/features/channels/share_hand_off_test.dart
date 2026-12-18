import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channel_link_navigation.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/features/channels/deep_link_dispatcher.dart';
import 'package:buzz/shared/channels/open_channel_routes.dart';
import 'package:buzz/shared/auth/auth.dart';
import 'package:buzz/shared/deeplink/deep_link.dart';
import 'package:buzz/shared/deeplink/pending_deep_link_provider.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/share/pending_share.dart';
import 'package:buzz/shared/widgets/app_route_observer.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/community/community_storage_test.dart';

const _shareId = '0F8B5C2E-1D4A-4B7E-9C3F-2A6D8E1B4C70';

void main() {
  late Directory shares;

  setUp(() {
    shares = Directory.systemTemp.createTempSync('pending-shares-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('buzz/app_group'), (
          call,
        ) async {
          // Not `expect`: a share can be deleted during a pump.
          if (call.method != 'pendingSharesDirectory') {
            throw StateError('unexpected ${call.method}');
          }
          return shares.path;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('buzz/app_group'), null);
    shares.deleteSync(recursive: true);
  });

  void writeShare(
    Map<String, Object?> manifest, {
    List<String> files = const [],
  }) {
    final directory = Directory('${shares.path}/$_shareId')..createSync();
    for (final name in files) {
      File('${directory.path}/$name').writeAsBytesSync([1, 2, 3]);
    }
    File(
      '${directory.path}/share.json',
    ).writeAsStringSync(jsonEncodeManifest(manifest));
  }

  Future<ProviderContainer> pumpDispatcher(
    WidgetTester tester, {
    void Function(NavigatorState navigator)? openPages,
    ChannelsNotifier Function()? channels,
    bool Function(ProviderContainer container)? until,
    bool signedIn = false,
    bool observeNavigation = false,
    BuzzDeepLink? link = const ShareDeepLink(_shareId),
    ValueNotifier<bool>? dispatch,
  }) async {
    final storage = CommunityStorage(secure: FakeSecureStorage());
    await tester.runAsync(() async {
      await storage.save(_community);
      await storage.saveActiveId(_community.id);
    });
    final container = ProviderContainer(
      overrides: [
        communityStorageProvider.overrideWithValue(storage),
        communitySnapshotWriterProvider.overrideWithValue((_) async {}),
        pendingDeepLinkProvider.overrideWith(
          () => _FakePendingDeepLinkNotifier(link),
        ),
        channelsProvider.overrideWith(
          channels ?? () => _FakeChannelsNotifier(Future.value([_channel])),
        ),
        relaySessionProvider.overrideWith(_ConnectedSession.new),
        if (signedIn)
          myPubkeyProvider.overrideWith((ref) => ref.watch(_signedIn)),
      ],
    );
    addTearDown(container.dispose);
    final navigatorKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          navigatorKey: navigatorKey,
          navigatorObservers: [if (observeNavigation) appRouteObserver],
          home: ValueListenableBuilder<bool>(
            valueListenable: dispatch ?? ValueNotifier(true),
            builder: (_, on, _) => DeepLinkDispatcher(
              dispatchMessageLinks: on,
              destinationBuilder: (channel, link) =>
                  Text('opened ${channel.id}'),
              child: const Scaffold(body: SizedBox()),
            ),
          ),
        ),
      ),
    );
    if (openPages != null) {
      openPages(navigatorKey.currentState!);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    }
    // The dispatcher reads the manifest with real file IO, so let it run
    // outside fake time until it has consumed the link.
    for (var i = 0; i < 100; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pumpAndSettle();
      if (until?.call(container) ??
          container.read(pendingDeepLinkProvider) == null) {
        break;
      }
    }
    return container;
  }

  testWidgets('a share to a suggested channel opens it with the items', (
    tester,
  ) async {
    writeShare(
      {
        'version': 1,
        'target': shareConversationIdentifier(
          communityId: _community.id,
          channelId: _channel.id,
        ),
        'text': ['https://example.org/a', 'Look'],
        'files': ['shot.png'],
      },
      files: ['shot.png'],
    );

    final container = await pumpDispatcher(tester);

    expect(find.text('opened channel-1'), findsOneWidget);
    expect(container.read(pendingDeepLinkProvider), isNull);
    final share = container
        .read(composerShareInboxProvider)['channel-1']!
        .single;
    expect(share.composerText, 'https://example.org/a\nLook');
    expect(share.files, ['${shares.path}/$_shareId/shot.png']);
  });

  testWidgets('a share to a conversation already open stays with its page', (
    tester,
  ) async {
    writeShare({
      'version': 1,
      'target': shareConversationIdentifier(
        communityId: _community.id,
        channelId: _channel.id,
      ),
      'text': ['Look'],
      'files': <String>[],
    });

    final container = await pumpDispatcher(
      tester,
      openPages: (navigator) => navigator
        ..push(MaterialPageRoute<void>(builder: (_) => const _OpenChannel()))
        ..push(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('another page')),
          ),
        ),
    );

    // One composer keeps owning the draft: nothing covering it is closed and
    // no second page for the channel opens.
    expect(find.text('another page'), findsOneWidget);
    expect(find.text('opened channel-1'), findsNothing);
    expect(
      find.text('Go back to that conversation to finish sharing'),
      findsOneWidget,
    );
    expect(
      container
          .read(composerShareInboxProvider)['channel-1']!
          .single
          .composerText,
      'Look',
    );
  });

  for (final (name, manifest) in [
    (
      'a conversation in a community this device no longer has',
      {
        'version': 1,
        'target': shareConversationIdentifier(
          communityId: 'signed-out-community',
          channelId: 'channel-1',
        ),
        'text': ['hello'],
        'files': <String>[],
      },
    ),
    (
      'a channel the community no longer lists',
      {
        'version': 1,
        'target': shareConversationIdentifier(
          communityId: 'community-1',
          channelId: 'deleted-channel',
        ),
        'text': ['hello'],
        'files': <String>[],
      },
    ),
    (
      'a manifest with a malformed missed count',
      {
        'version': 1,
        'text': ['hello'],
        'files': <String>[],
        'missed': 'one',
      },
    ),
    ('a manifest from an unknown version', {'version': 2}),
    ('a missing manifest', null),
  ]) {
    testWidgets('a share to $name is reported and dropped', (tester) async {
      if (manifest != null) writeShare(manifest);

      final container = await pumpDispatcher(tester);

      expect(find.text('That conversation isn’t available'), findsOneWidget);
      expect(container.read(pendingDeepLinkProvider), isNull);
      expect(container.read(composerShareInboxProvider), isEmpty);
      final directory = Directory('${shares.path}/$_shareId');
      for (var i = 0; i < 100 && directory.existsSync(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      expect(directory.existsSync(), isFalse);
    });
  }

  group('a share to a channel whose membership check failed', () {
    late _UncheckedChannelsNotifier channels;
    Directory staged() => Directory('${shares.path}/$_shareId');

    Future<ProviderContainer> pumpParked(
      WidgetTester tester, {
      List<Channel> rows = const [],
      void Function(NavigatorState navigator)? openPages,
      ValueNotifier<bool>? dispatch,
    }) async {
      writeShare({
        'version': 1,
        'target': shareConversationIdentifier(
          communityId: _community.id,
          channelId: _private.id,
        ),
        'text': ['hello'],
        'files': <String>[],
      });
      final container = await pumpDispatcher(
        tester,
        channels: () => channels = _UncheckedChannelsNotifier(
          {_private.id},
          rows: [_channel, ...rows],
        ),
        until: (_) => find.text('Opening conversation…').evaluate().isNotEmpty,
        signedIn: true,
        observeNavigation: true,
        openPages: openPages,
        dispatch: dispatch,
      );
      expect(find.text('Opening conversation…'), findsOneWidget);
      expect(container.read(pendingDeepLinkProvider), isNotNull);
      expect(container.read(composerShareInboxProvider), isEmpty);
      expect(find.text('Conversation not found here'), findsNothing);
      expect(staged().existsSync(), isTrue);
      return container;
    }

    Future<void> settleFiles(WidgetTester tester, bool Function() done) async {
      for (var i = 0; i < 100 && !done(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pumpAndSettle();
      }
    }

    testWidgets('waits under a notice, then reaches the composer once the '
        'list settles it joined', (tester) async {
      final container = await pumpParked(tester);

      channels.answer([_channel, _private], Membership.joined);
      await tester.pumpAndSettle();

      expect(find.text('opened ${_private.id}'), findsOneWidget);
      expect(container.read(pendingDeepLinkProvider), isNull);
      expect(
        container
            .read(composerShareInboxProvider)[_private.id]!
            .single
            .composerText,
        'hello',
      );
      expect(find.text('Opening conversation…'), findsNothing);
    });

    testWidgets('reports a removed membership, and keeps the items until the '
        'report is dismissed', (tester) async {
      final container = await pumpParked(tester);

      channels.answer([_channel], Membership.removed);
      await tester.pumpAndSettle();

      expect(find.text('Conversation not found here'), findsOneWidget);
      expect(find.text('Opening conversation…'), findsNothing);
      expect(container.read(pendingDeepLinkProvider), isNull);
      await settleFiles(tester, () => false);
      expect(staged().existsSync(), isTrue, reason: 'kept until dismissed');

      await tester.tap(find.text('Dismiss'));
      await settleFiles(tester, () => !staged().existsSync());
      expect(staged().existsSync(), isFalse);
    });

    testWidgets('waits even when a directory row lists the channel, and a '
        'removed answer is reported rather than opening that row', (
      tester,
    ) async {
      final directoryRow = Channel(
        id: _private.id,
        name: 'open',
        channelType: 'stream',
        visibility: 'open',
        description: '',
        createdBy: 'creator',
        createdAt: DateTime(2026),
        memberCount: 2,
        isMember: false,
      );
      final container = await pumpParked(tester, rows: [directoryRow]);
      expect(find.textContaining('opened'), findsNothing);

      channels.answer([_channel, directoryRow], Membership.removed);
      await tester.pumpAndSettle();

      expect(find.textContaining('opened'), findsNothing);
      expect(find.text('Conversation not found here'), findsOneWidget);
      expect(container.read(composerShareInboxProvider), isEmpty);
    });

    testWidgets('no list naming the user takes the ordinary path', (
      tester,
    ) async {
      final container = await pumpParked(tester);

      channels.answer([_channel], null);
      await settleFiles(tester, () => !staged().existsSync());

      expect(find.text('Opening conversation…'), findsNothing);
      expect(find.text('Conversation not found here'), findsNothing);
      expect(find.text('That conversation isn’t available'), findsOneWidget);
      expect(container.read(pendingDeepLinkProvider), isNull);
      expect(staged().existsSync(), isFalse);
    });

    Future<void> expectNotSentThenGone(
      WidgetTester tester,
      ProviderContainer container,
    ) async {
      await tester.pumpAndSettle();
      expect(
        container.read(pendingDeepLinkProvider),
        isNot(isA<ShareDeepLink>()),
      );
      expect(find.text('Opening conversation…'), findsNothing);
      expect(find.text('Share not sent'), findsOneWidget);
      await settleFiles(tester, () => false);
      expect(staged().existsSync(), isTrue, reason: 'kept until dismissed');
      await tester.tap(find.text('Dismiss'));
      await settleFiles(tester, () => !staged().existsSync());
      expect(staged().existsSync(), isFalse);
    }

    testWidgets('a community switch stops the wait; the items go once "Share '
        'not sent" is dismissed', (tester) async {
      final container = await pumpParked(tester);

      container
          .read(relayConfigProvider.notifier)
          .update(baseUrl: 'https://second.example');

      await expectNotSentThenGone(tester, container);
    });

    testWidgets('leaving a conversation that was already open stops the wait '
        'at once', (tester) async {
      final container = await pumpParked(
        tester,
        openPages: (navigator) => navigator.push(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('a chat')),
          ),
        ),
      );

      tester.state<NavigatorState>(find.byType(Navigator)).pop();
      await tester.pump();
      expect(container.read(pendingDeepLinkProvider), isNull);

      await expectNotSentThenGone(tester, container);
    });

    for (final change in ['replace', 'remove']) {
      testWidgets('a page $change on a nested navigator stops the wait', (
        tester,
      ) async {
        final nestedKey = GlobalKey<NavigatorState>();
        final nestedObserver = appRouteObserver.createNestedObserver();
        final container = await pumpParked(
          tester,
          openPages: (navigator) => navigator.push(
            MaterialPageRoute<void>(
              builder: (_) => Scaffold(
                body: Navigator(
                  key: nestedKey,
                  observers: [nestedObserver],
                  onGenerateRoute: (_) => MaterialPageRoute<void>(
                    builder: (_) => const Text('pane root'),
                  ),
                ),
              ),
            ),
          ),
        );
        final nested = nestedKey.currentState!;
        final first = MaterialPageRoute<void>(
          builder: (_) => const Text('pane page'),
        );
        unawaited(nested.push(first));
        await tester.pumpAndSettle();
        // Pushing that page already stopped the wait; park again to test the
        // change itself.
        if (container.read(pendingDeepLinkProvider) == null) {
          await expectNotSentThenGone(tester, container);
          writeShare({
            'version': 1,
            'target': shareConversationIdentifier(
              communityId: _community.id,
              channelId: _private.id,
            ),
            'text': ['hello'],
            'files': <String>[],
          });
          container
              .read(pendingDeepLinkProvider.notifier)
              .open(Uri.parse('buzz://share?id=$_shareId'));
          await settleFiles(
            tester,
            () => find.text('Opening conversation…').evaluate().isNotEmpty,
          );
          expect(find.text('Opening conversation…'), findsOneWidget);
        }

        if (change == 'replace') {
          nested.replace(
            oldRoute: first,
            newRoute: MaterialPageRoute<void>(
              builder: (_) => const Text('another pane page'),
            ),
          );
        } else {
          nested.removeRoute(first);
        }
        await tester.pump();

        expect(container.read(pendingDeepLinkProvider), isNull);
      });
    }

    testWidgets('a later link stops the wait', (tester) async {
      final container = await pumpParked(tester);

      container
          .read(pendingDeepLinkProvider.notifier)
          .open(
            Uri.parse('buzz://channel/11111111-1111-4111-8111-111111111111'),
          );

      await expectNotSentThenGone(tester, container);
    });

    testWidgets('a Home tab change stops the wait', (tester) async {
      final container = await pumpParked(tester);

      appRouteObserver.notifyNavigation();

      await expectNotSentThenGone(tester, container);
    });

    testWidgets('a dialog or bottom sheet keeps the wait', (tester) async {
      final container = await pumpParked(tester);
      final context = tester.element(find.byType(Scaffold).first);

      unawaited(
        showDialog<void>(
          context: context,
          builder: (_) => const AlertDialog(content: Text('a dialog')),
        ),
      );
      await tester.pumpAndSettle();
      Navigator.of(tester.element(find.text('a dialog'))).pop();
      await tester.pumpAndSettle();
      unawaited(
        showModalBottomSheet<void>(
          context: context,
          builder: (_) => const Text('a sheet'),
        ),
      );
      await tester.pumpAndSettle();
      Navigator.of(tester.element(find.text('a sheet'))).pop();
      await tester.pumpAndSettle();

      expect(container.read(pendingDeepLinkProvider), isA<ShareDeepLink>());
      expect(find.text('Opening conversation…'), findsOneWidget);
    });

    testWidgets('an answer while dispatch is off waits for it to resume', (
      tester,
    ) async {
      final dispatch = ValueNotifier(true);
      final container = await pumpParked(tester, dispatch: dispatch);

      dispatch.value = false;
      await tester.pumpAndSettle();
      channels.answer([_channel, _private], Membership.joined);
      await tester.pumpAndSettle();

      expect(find.textContaining('opened'), findsNothing);
      expect(container.read(pendingDeepLinkProvider), isA<ShareDeepLink>());

      dispatch.value = true;
      await tester.pumpAndSettle();

      expect(find.text('opened ${_private.id}'), findsOneWidget);
      expect(container.read(pendingDeepLinkProvider), isNull);
    });

    testWidgets('dispatch resuming acts on the list as it is then, not an '
        'answer that came while it was off', (tester) async {
      final dispatch = ValueNotifier(true);
      final container = await pumpParked(tester, dispatch: dispatch);

      dispatch.value = false;
      await tester.pumpAndSettle();
      channels.answer([_channel], Membership.removed);
      await tester.pumpAndSettle();
      channels.answer([_channel, _private], Membership.joined);
      await tester.pumpAndSettle();
      expect(find.textContaining('opened'), findsNothing);

      dispatch.value = true;
      await tester.pumpAndSettle();

      expect(find.text('opened ${_private.id}'), findsOneWidget);
      expect(find.text('Conversation not found here'), findsNothing);
      expect(container.read(pendingDeepLinkProvider), isNull);
      await settleFiles(tester, () => false);
      expect(staged().existsSync(), isTrue);
    });

    testWidgets('removed across hosted setup is reported on resume, even over '
        'a directory row', (tester) async {
      final directoryRow = Channel(
        id: _private.id,
        name: 'open',
        channelType: 'stream',
        visibility: 'open',
        description: '',
        createdBy: 'creator',
        createdAt: DateTime(2026),
        memberCount: 2,
        isMember: false,
      );
      final dispatch = ValueNotifier(true);
      final container = await pumpParked(
        tester,
        rows: [directoryRow],
        dispatch: dispatch,
      );

      dispatch.value = false;
      await tester.pumpAndSettle();
      channels.answer([_channel, directoryRow], Membership.removed);
      await tester.pumpAndSettle();
      channels.answer([_channel, directoryRow], Membership.removed);
      await tester.pumpAndSettle();
      expect(find.text('Opening conversation…'), findsOneWidget);

      dispatch.value = true;
      await tester.pumpAndSettle();

      expect(find.textContaining('opened'), findsNothing);
      expect(find.text('Conversation not found here'), findsOneWidget);
      expect(container.read(pendingDeepLinkProvider), isNull);
      await settleFiles(tester, () => false);
      expect(staged().existsSync(), isTrue, reason: 'kept until dismissed');
      await tester.tap(find.text('Dismiss'));
      await settleFiles(tester, () => !staged().existsSync());
      expect(staged().existsSync(), isFalse);
    });

    testWidgets('Cancel after an answer during hosted setup drops it, and '
        'nothing opens on resume', (tester) async {
      final dispatch = ValueNotifier(true);
      final container = await pumpParked(tester, dispatch: dispatch);

      dispatch.value = false;
      await tester.pumpAndSettle();
      channels.answer([_channel, _private], Membership.joined);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await settleFiles(tester, () => !staged().existsSync());

      expect(find.text('Opening conversation…'), findsNothing);
      expect(container.read(pendingDeepLinkProvider), isNull);
      expect(staged().existsSync(), isFalse);

      dispatch.value = true;
      await tester.pumpAndSettle();
      expect(find.textContaining('opened'), findsNothing);
    });

    testWidgets('joined with no readable row ends in a retryable failure that '
        'keeps the items until dismissed', (tester) async {
      final container = await pumpParked(tester);

      channels.answer([_channel], Membership.joined);
      await tester.pumpAndSettle();

      expect(find.text('Could not open the conversation'), findsOneWidget);
      expect(find.text('Conversation not found here'), findsNothing);
      expect(container.read(pendingDeepLinkProvider), isNull);
      await settleFiles(tester, () => false);
      expect(staged().existsSync(), isTrue, reason: 'kept until dismissed');
      await tester.tap(find.text('Dismiss'));
      await settleFiles(tester, () => !staged().existsSync());
      expect(staged().existsSync(), isFalse);
    });

    testWidgets('a message link into an open directory preview of an '
        'unsettled channel waits instead of reusing it', (tester) async {
      final link = MessageDeepLink(
        channelId: _private.id,
        messageId: 'm' * 64,
        threadRootId: null,
      );
      final container = await pumpDispatcher(
        tester,
        link: null,
        channels: () => channels = _UncheckedChannelsNotifier(
          {_private.id},
          rows: [
            _channel,
            Channel(
              id: _private.id,
              name: 'open',
              channelType: 'stream',
              visibility: 'open',
              description: '',
              createdBy: 'creator',
              createdAt: DateTime(2026),
              memberCount: 2,
              isMember: false,
            ),
          ],
        ),
        openPages: (navigator) => navigator.push(
          MaterialPageRoute<void>(
            builder: (_) => Scaffold(body: _OpenChannel(_private.id)),
          ),
        ),
      );
      // The community and its relay have settled; the notification arrives.
      (container.read(pendingDeepLinkProvider.notifier)
              as _FakePendingDeepLinkNotifier)
          .arrive(link);
      await tester.pumpAndSettle();

      expect(find.text('Opening conversation…'), findsOneWidget);
      expect(container.read(pendingDeepLinkProvider), same(link));
    });

    testWidgets('an in-app tap on an unsettled channel with a directory row '
        'offers a retry and opens nothing', (tester) async {
      final container = await pumpDispatcher(
        tester,
        link: null,
        channels: () => channels = _UncheckedChannelsNotifier(
          {_private.id},
          rows: [
            _channel,
            Channel(
              id: _private.id,
              name: 'open',
              channelType: 'stream',
              visibility: 'open',
              description: '',
              createdBy: 'creator',
              createdAt: DateTime(2026),
              memberCount: 2,
              isMember: false,
            ),
          ],
        ),
      );
      await container.read(channelsProvider.future);
      final opened = <Channel?>[];
      final context = tester.element(find.byType(Scaffold).first);
      final ref = tester
          .state<ConsumerState>(find.byType(DeepLinkDispatcher))
          .ref;
      await tester.runAsync(() async {
        opened.add(await resolveChannelToOpen(context, ref, _private.id));
      });
      await tester.pumpAndSettle();

      expect(opened, [null]);
      expect(find.text('Could not open the conversation'), findsOneWidget);
      expect(container.read(pendingDeepLinkProvider), isNull);
    });

    testWidgets('sign-out drops it, its notice and its items', (tester) async {
      final container = await pumpParked(tester);

      container.read(_signedIn.notifier).signOut();
      await settleFiles(tester, () => !staged().existsSync());

      expect(container.read(pendingDeepLinkProvider), isNull);
      expect(find.text('Opening conversation…'), findsNothing);
      expect(staged().existsSync(), isFalse);
    });
  });

  test('share links accept only the extension’s share ids', () {
    for (final (uri, expected) in [
      ('com.example.buzz://share?id=$_shareId', const ShareDeepLink(_shareId)),
      ('buzz://share?id=$_shareId', const ShareDeepLink(_shareId)),
      ('com.example.buzz://share?id=../$_shareId', null),
      ('com.example.buzz://share?id=${_shareId.toLowerCase()}', null),
      ('com.example.buzz://share', null),
      ('com.example.buzz://share/extra?id=$_shareId', null),
      ('https://example.org/share?id=$_shareId', null),
    ]) {
      expect(parseBuzzDeepLink(Uri.parse(uri)), expected, reason: uri);
    }
  });
}

String jsonEncodeManifest(Map<String, Object?> manifest) =>
    const JsonEncoder().convert(manifest);

class _OpenChannel extends HookConsumerWidget {
  const _OpenChannel([this.channelId = 'channel-1']);

  final String channelId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    useOpenChannelRoute(ref, channelId);
    return Text('$channelId already open');
  }
}

class _FakePendingDeepLinkNotifier extends PendingDeepLinkNotifier {
  _FakePendingDeepLinkNotifier(this.link);

  final BuzzDeepLink? link;

  @override
  BuzzDeepLink? build() => link;

  /// A link arriving once the app has settled.
  void arrive(BuzzDeepLink link) => state = link;
}

class _ConnectedSession extends RelaySessionNotifier {
  @override
  SessionState build() => const SessionState(status: SessionStatus.connected);
}

class _FakeChannelsNotifier extends ChannelsNotifier {
  _FakeChannelsNotifier(this.channels);

  final Future<List<Channel>> channels;

  @override
  Future<List<Channel>> build() => channels;

  @override
  Future<Channel?> fetchOpenChannel(
    String channelId, {
    bool strong = false,
  }) async => null;
}

final _channel = Channel(
  id: 'channel-1',
  name: 'general',
  channelType: 'stream',
  visibility: 'open',
  description: 'General discussion',
  createdBy: 'creator',
  createdAt: DateTime(2026),
  memberCount: 2,
  isMember: true,
);

final _community = Community(
  id: 'community-1',
  name: 'First',
  relayUrl: 'wss://first.example',
  addedAt: DateTime(2026),
);

final _private = Channel(
  id: 'channel-2',
  name: 'secret',
  channelType: 'stream',
  visibility: 'private',
  description: '',
  createdBy: 'creator',
  createdAt: DateTime(2026),
  memberCount: 2,
  isMember: true,
);

/// A channel list whose published read left some memberships unchecked, until
/// [answer] publishes the retried read.
class _UncheckedChannelsNotifier extends ChannelsNotifier {
  _UncheckedChannelsNotifier(Set<String> unchecked, {this.rows = const []})
    : outcomes = {for (final id in unchecked) id: Membership.unconfirmed};

  final List<Channel> rows;

  Map<String, Membership> outcomes;

  @override
  Future<List<Channel>> build() async => rows.isEmpty ? [_channel] : rows;

  @override
  Membership? membershipOf(String channelId) => outcomes[channelId];

  @override
  Future<List<Channel>> fetchFresh({
    bool fetchDirectory = false,
    bool fetchLastMessage = true,
  }) async => state.value!;

  @override
  Future<Channel?> fetchOpenChannel(
    String channelId, {
    bool strong = false,
  }) async => null;

  final _waits = <Completer<Membership?>>[];

  @override
  MembershipWait settledMembership(String channelId) {
    final membership = outcomes[channelId];
    if (membership != Membership.unconfirmed) {
      return MembershipWait(Future.value(membership), () {});
    }
    final wait = Completer<Membership?>();
    _waits.add(wait);
    return MembershipWait(wait.future, () => _waits.remove(wait));
  }

  /// Publishes a read that settled the private channel as [membership].
  void answer(List<Channel> channels, Membership? membership) {
    outcomes = {_private.id: ?membership};
    state = AsyncData(channels);
    for (final wait in _waits) {
      wait.complete(membership);
    }
    _waits.clear();
  }
}

final _signedIn = NotifierProvider<_SignedIn, String?>(_SignedIn.new);

class _SignedIn extends Notifier<String?> {
  @override
  String? build() => 'a' * 64;

  void signOut() => state = null;
}
