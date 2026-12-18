import 'dart:typed_data';
import 'package:buzz/shared/me/me_assistants.dart';
import 'package:buzz/shared/auth/auth_provider.dart';
import 'package:buzz/shared/drafts/compose_drafts_provider.dart';
import 'package:buzz/features/channels/channel_typing_provider.dart';
import 'package:buzz/features/channels/agent_activity/observer_subscription.dart';
import 'package:buzz/features/channels/compose_bar.dart';
import 'package:buzz/features/channels/mentions/mention_ranking.dart';
import 'package:buzz/features/channels/text_outbox_rows.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:buzz/features/channels/solo_queue_store.dart';
import 'package:buzz/features/channels/solo_follow_ups.dart';
import 'dart:async';
import 'dart:io';

import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channel_management_provider.dart';
import 'package:buzz/features/channels/channel_messages_provider.dart';
import 'package:buzz/features/channels/local_message_send_animation_provider.dart';
import 'package:buzz/features/channels/send_message_provider.dart';
import 'package:buzz/features/channels/text_outbox_delivery.dart';
import 'package:buzz/features/channels/text_outbox_provider.dart';
import 'package:buzz/shared/crypto/event_signing.dart';
import 'package:buzz/shared/mentions/agent_identity_provider.dart';
import 'package:buzz/shared/outbox/text_outbox_store.dart';
import 'package:buzz/shared/profile/user_cache_provider.dart';
import 'package:buzz/shared/profile/user_profile.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'main_build/main_text_outbox_delivery.dart';

final _keys = nostr.Keys.generate();
final _scope = (communityId: 'first-community', pubkey: _keys.public);
final _otherCommunity = (communityId: 'other-community', pubkey: _keys.public);
final _otherSigner = (communityId: 'first-community', pubkey: 'f' * 64);
final _reference = 'b' * 64;
const _expired = 'invalid: event timestamp too far from server time';

TextOutboxDraft _draft(
  String text, {
  String channelId = 'channel',
  bool personal = false,
  List<String> implicit = const [],
  List<String> recipients = const [],
  List<String>? dmPartners,
  List<String>? mentions,
}) => (
  channelId: channelId,
  parentId: 'parent',
  rootId: 'root',
  text: text,
  content: text,
  recipients: recipients,
  tags: [
    ['mention', _reference],
  ],
  personal: personal,
  implicitSoloAgents: implicit,
  dmPartners: dmPartners,
  mentions: mentions,
);

/// Signs [draft] as delivery would have, [age] ago.
NostrEvent _sign(
  TextOutboxDraft draft, {
  String? content,
  Duration age = Duration.zero,
  List<List<String>> identity = const [],
}) => NostrEvent.fromJson(
  signNostrEvent(
    kind: EventKind.streamMessage,
    content: content ?? draft.content,
    tags: [
      ['h', draft.channelId],
      ['e', draft.rootId!, '', 'root'],
      ['e', draft.parentId!, '', 'reply'],
      for (final recipient in draft.recipients) ['p', recipient],
      ['mention', _reference],
      ...identity,
    ],
    secretKey: _keys.secret,
    createdAt: DateTime.now().subtract(age).millisecondsSinceEpoch ~/ 1000,
  ).toMap(),
);

/// The relay boundary. Each publish takes the next scripted outcome: null
/// stores and accepts the event, anything else is thrown.
class _Relay extends RelaySessionNotifier {
  _Relay([List<Object?> outcomes = const []]) : outcomes = [...outcomes];

  final List<Object?> outcomes;
  final published = <NostrEvent>[];
  final queries = <List<NostrFilter>>[];
  final stored = <NostrEvent>[];

  /// Holds each publish where the session waits on the relay's rate limit.
  bool cancelAtSocket = false;
  bool failLookup = false;
  Future<void>? lookup;
  Future<void>? gate;

  /// Completes when a publish reaches the rate limit.
  final atGate = Completer<void>();
  final checked = Completer<void>();

  /// Runs once the event is on the wire, before the outcome.
  FutureOr<void> Function(NostrEvent)? onPublish;

  @override
  SessionState build() => const SessionState(status: SessionStatus.connected);

  @override
  Future<NostrEvent> publish(
    NostrEvent event, {
    Duration timeout = const Duration(seconds: 8),
    Future<bool> Function()? mayPublish,
  }) async {
    if (!atGate.isCompleted) atGate.complete();
    await gate;
    try {
      if (mayPublish != null && !await mayPublish()) {
        throw StateError('Event no longer wanted');
      }
    } finally {
      if (!checked.isCompleted) checked.complete();
    }
    if (cancelAtSocket) throw RelayPublishCancelled();
    published.add(event);
    await onPublish?.call(event);
    final outcome = outcomes.isEmpty ? null : outcomes.removeAt(0);
    if (outcome != null) throw outcome;
    // Like the relay, a republished event is a duplicate of the stored one.
    if (!stored.any((copy) => copy.id == event.id)) stored.add(event);
    return event;
  }

  @override
  Future<List<NostrEvent>> queryRelay(
    List<NostrFilter> filters, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    queries.add(filters);
    if (failLookup) throw TimeoutException('lookup');
    await lookup;
    // Like the relay, a deleted event no longer reads.
    return [
      for (final filter in filters)
        ...stored.where((event) => filter.ids!.contains(event.id)),
    ];
  }
}

class _Auth extends AuthNotifier {
  @override
  Future<AuthState> build() async =>
      const AuthState(status: AuthStatus.authenticated);
}

class _Drafts extends ComposeDraftsNotifier {
  void Function(String)? releasing;
  @override
  List<ComposeDraft> build() => [];
  @override
  Future<bool> releaseOutboxDraft(String key, String id) async {
    releasing?.call(id);
    return true;
  }
}

class _Idle extends ChannelTypingNotifier {
  _Idle() : super('channel');
  @override
  List<TypingEntry> build() => [];
}

class _Observer extends ObserverRelayNotifier {
  @override
  ObserverRelayState build() => const ObserverRelayState.initial();
}

class _WaitingView implements SoloQueueView {
  bool failed = true;
  @override
  void retryNames() => failed = false;
  @override
  bool holds(Set<String> keys) => failed || !rosterReady;
  bool rosterReady = false;
  @override
  void restored() {}
}

void main() {
  late Directory directory;
  late TextOutboxStore store;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('text-outbox-test');
    store = TextOutboxStore(directory: () async => directory);
  });

  tearDown(() async {
    // The runner can start a final SQLite read after the removal event.
    // The change stream closes only after all scheduled disk work settles.
    final closed = store.changes.drain<void>();
    store.close();
    await closed;
    await directory.delete(recursive: true);
  });

  void reopen() {
    store.close();
    store = TextOutboxStore(directory: () async => directory);
  }

  TextOutboxDelivery delivery(
    _Relay relay, {
    OutboxReceipts? receipts,
    VoidCallback? wake,
    List<NostrEvent>? accepted,
    Future<bool> Function(TextOutboxMessage)? soloReady,
    bool Function(TextOutboxMessage)? idle,
    List<ChannelMember> members = const [],
    Future<void> Function(TextOutboxMessage)? prepare,
    Future<List<ChannelMember>> Function(String)? fetchMembers,
    Map<String, UserProfile> profiles = const {},
  }) => TextOutboxDelivery(
    store: store,
    receipts: receipts,
    wake: wake,
    releaseDraft: (_) async => true,
    soloReady: soloReady,
    idle: idle,
    sender: SendMessage(
      signedEventRelay: SignedEventRelay(session: relay, nsec: _keys.nsec),
      fetchMembers: fetchMembers ?? (_) async => members,
      readUserCache: () => profiles,
      addLocalMessage: (_, _) {},
      completeLocalMessage: (_, _) {},
      removeLocalMessage: (_, _) {},
    ),
    prepare: prepare,
    showAccepted: (_, event) => accepted?.add(event!),
  );

  testWidgets('Retry reaches the selected Solo queue during another publish', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final key = 'https://relay.example/${_scope.pubkey}/channel';
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final queue = SoloQueueStore(
      key,
      await SharedPreferences.getInstance(),
      () => Uint8List(32),
      container.read(queueDatabase),
    );
    addTearDown(queue.dispose);
    final view = _WaitingView();
    queue.views.add(view);
    var rosterReads = 0;
    final roster = channelMembersProvider('channel');
    late _Relay relay;
    late Completer<void> gate;
    late Future<bool> drain;
    late List<TextOutboxMessage> messages;
    await tester.runAsync(() async {
      relay = _Relay();
      gate = Completer<void>();
      relay.gate = gate.future;
      await store.enqueue(_scope, 'first', _draft('other', channelId: 'other'));
      await store.enqueue(
        _scope,
        'ordered-later',
        _draft('pending', recipients: [_reference]),
      );
      messages = await store.list(_scope);
      drain = delivery(
        relay,
        soloReady: (m) => queue.readyForOrderedOutbox({_reference}),
        members: [
          ChannelMember(
            pubkey: _reference,
            role: 'bot',
            joinedAt: DateTime(2026),
          ),
        ],
      ).drain(_scope, () => true);
      await relay.atGate.future.timeout(const Duration(seconds: 5));
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          relayConfigProvider.overrideWith(_Config.new),
          textOutboxScopeProvider.overrideWithValue(_scope),
          soloQueueStore(key).overrideWithValue(queue),
          roster.overrideWith((_) async {
            if (++rosterReads == 1) throw StateError('deadline');
            return [
              ChannelMember(
                pubkey: _reference,
                role: 'bot',
                joinedAt: DateTime(2026),
              ),
            ];
          }),
          textOutboxMessagesProvider(
            _scope,
          ).overrideWith((ref) async => messages),
        ],
        retry: (_, _) => null,
        child: Consumer(
          builder: (context, ref, _) {
            final members = ref.watch(roster);
            view.rosterReady = members.asData?.value.isNotEmpty == true;
            return MaterialApp(
              theme: AppTheme.light(),
              home: Scaffold(
                body: TextOutboxRows(
                  scope: _scope,
                  channelId: 'channel',
                  parentId: 'parent',
                  visibleEventIds: const [],
                ),
              ),
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(rosterReads, 1);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(rosterReads, 2);
    await tester.runAsync(() async {
      gate.complete();
      await drain;
    });
    expect(relay.published.map((e) => e.content), ['other', 'pending']);
  });

  testWidgets('Retry after another failed restore resumes the same Solo', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final key = 'https://relay.example/${_scope.pubkey}/channel';
    final path = p.join(directory.path, 'blocked');
    final relay = _Relay();
    late SoloQueueStore queue;
    late ProviderContainer container;
    late WidgetRef widget;
    late Completer<void> sent;
    relay.onPublish = (_) => sent.complete();
    Future<void> restoredAttempt() async {
      final done = Completer<void>();
      void observe() {
        if (!queue.loading && !done.isCompleted) done.complete();
      }

      queue.releaseListeners.add(observe);
      try {
        await done.future.timeout(const Duration(seconds: 5));
      } finally {
        queue.releaseListeners.remove(observe);
      }
    }

    await tester.runAsync(() async {
      sent = Completer<void>();
      await Directory(path).create();
      queue = SoloQueueStore(key, prefs, () => Uint8List(32), null, path: path);
      await expectLater(queue.ready, throwsA(anything));
      await store.enqueue(_scope, 'ordered-retry', _draft('recover'));
      container = ProviderContainer(
        overrides: [
          authProvider.overrideWith(_Auth.new),
          relaySessionProvider.overrideWith(() => relay),
          relayConfigProvider.overrideWith(_Config.new),
          textOutboxScopeProvider.overrideWithValue(_scope),
          textOutboxStoreProvider.overrideWithValue(store),
          soloQueueStore(key).overrideWithValue(queue),
          channelTypingProvider('channel').overrideWith(_Idle.new),
          observerRelayProvider.overrideWith(_Observer.new),
          composeDraftsProvider.overrideWith(_Drafts.new),
          outboxSendMessageProvider.overrideWithValue(delivery(relay).sender),
        ],
      );
      await container.read(authProvider.future);
      container.read(textOutboxRunnerProvider);
      await restoredAttempt();
    });
    addTearDown(queue.dispose);
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: Consumer(
          builder: (_, ref, _) {
            widget = ref;
            return const SizedBox();
          },
        ),
      ),
    );
    await tester.runAsync(() async {
      retryOrderedText(widget, _scope, 'channel', 'ordered-retry');
      await restoredAttempt();
      expect(queue.restoreFailed, isTrue);
      await Directory(path).delete();
      retryOrderedText(widget, _scope, 'channel', 'ordered-retry');
      await restoredAttempt();
      expect(queue.restoreFailed, isFalse);
      await sent.future.timeout(const Duration(seconds: 5));
      await store.changes.first.timeout(const Duration(seconds: 5));
      expect(relay.published.single.content, 'recover');
    });
  });

  test(
    'Solo opened during the publish wait rechecks a renamed recipient',
    () async {
      SharedPreferences.setMockInitialValues({});
      final key = 'https://relay.example/${_scope.pubkey}/channel';
      final storage = ProviderContainer();
      addTearDown(storage.dispose);
      final queue = SoloQueueStore(
        key,
        await SharedPreferences.getInstance(),
        () => Uint8List(32),
        storage.read(queueDatabase),
      );
      addTearDown(queue.dispose);
      for (var index = 0; index < 20; index++) {
        queue.rows.add({
          'held': true,
          'text': 'ask @Bo Smith',
          'implicit': ['scout'],
          'mentions': ['scout'],
          'media': [],
        });
      }
      queue.rows.add({
        'held': true,
        'text': '@Bo ask @Sam',
        'bindings': [
          {'start': 0, 'end': 3, 'pubkey': 'a' * 64},
        ],
        'implicit': <String>[],
        'mentions': ['a' * 64],
        'media': [],
      });
      await queue.save();
      final relay = _Relay();
      final gate = Completer<void>();
      relay.gate = gate.future;
      final bo = 'a' * 64;
      Future<List<ChannelMember>>? pendingRoster;
      final cache = _Cache({
        _reference: UserProfile(pubkey: _reference, displayName: 'Carol'),
      });
      final members = [
        ChannelMember(
          pubkey: 'c' * 64,
          displayName: '',
          role: 'bot',
          joinedAt: DateTime(2026),
        ),
        ChannelMember(
          pubkey: bo,
          displayName: 'Bo',
          role: 'bot',
          joinedAt: DateTime(2026),
        ),
        ChannelMember(
          pubkey: _reference,
          displayName: 'Carol',
          role: 'bot',
          joinedAt: DateTime(2026),
        ),
      ];
      await store.enqueue(
        _scope,
        'ordered-carol',
        _draft('later', recipients: [_reference]),
      );
      final container = ProviderContainer(
        overrides: [
          authProvider.overrideWith(_Auth.new),
          relaySessionProvider.overrideWith(() => relay),
          relayConfigProvider.overrideWith(_Config.new),
          textOutboxScopeProvider.overrideWithValue(_scope),
          textOutboxStoreProvider.overrideWithValue(store),
          soloQueueStore(key).overrideWithValue(queue),
          userCacheProvider.overrideWith(() => cache),
          recoveryMembersProvider(
            'channel',
          ).overrideWith((_) async => pendingRoster ?? Future.value(members)),
          channelTypingProvider('channel').overrideWith(_Idle.new),
          observerRelayProvider.overrideWith(_Observer.new),
          composeDraftsProvider.overrideWith(_Drafts.new),
        ],
      );
      addTearDown(container.dispose);
      await container.read(authProvider.future);
      container.read(textOutboxRunnerProvider);
      await relay.atGate.future.timeout(const Duration(seconds: 8));
      queue.views.add(
        _WaitingView()
          ..failed = false
          ..rosterReady = true,
      );
      cache.put(UserProfile(pubkey: _reference, displayName: 'Bo Smith'));
      final nextWrite = relay.checked.future;
      gate.complete();
      await nextWrite.timeout(const Duration(seconds: 8));
      expect(relay.published, isEmpty);
      expect((await store.list(_scope)).single.signedEvent, isNull);
      final sent = Completer<void>();
      relay.onPublish = (_) => sent.complete();
      cache.put(UserProfile(pubkey: _reference, displayName: 'Carol'));
      await sent.future.timeout(const Duration(seconds: 8));
      expect(relay.published.single.content, 'later');
      await store.changes.first.timeout(const Duration(seconds: 8));

      // A picked recipient is known even if a refresh never answers.
      queue.views.clear();
      queue.rows
        ..clear()
        ..add({
          'held': true,
          'text': '@Bo ping',
          'bindings': [
            {'start': 0, 'end': 3, 'pubkey': bo},
          ],
          'implicit': <String>[],
          'mentions': [bo],
          'media': [],
        });
      await queue.save();
      final stalled = Completer<List<ChannelMember>>();
      pendingRoster = stalled.future;
      container.invalidate(recoveryMembersProvider('channel'));
      final independent = Completer<void>();
      final other = Completer<void>();
      relay.onPublish = (event) =>
          event.content == 'other' ? other.complete() : independent.complete();
      await store.enqueue(
        _scope,
        'ordered-independent',
        _draft('independent', recipients: [_reference]),
      );
      await store.enqueue(_scope, 'other', _draft('other', channelId: 'other'));
      await other.future.timeout(const Duration(seconds: 8));
      expect(independent.isCompleted, isFalse);
      stalled.complete(members);
      await independent.future.timeout(const Duration(seconds: 8));
      expect(relay.published.last.content, 'independent');
      await store.changes.first.timeout(const Duration(seconds: 8));
    },
  );

  test(
    'ordinary mentions stay ordered and outages pause after two failures',
    () async {
      final checks = OutboxReceipts();
      addTearDown(checks.dispose);
      final relay = _Relay(
        List.generate(
          5,
          (_) => RelayEventRejectedException('error: unavailable'),
        ),
      );
      final runner = delivery(
        relay,
        receipts: checks,
        wake: () {},
        members: [
          for (final key in [_reference, 'f' * 64])
            ChannelMember(
              pubkey: key,
              displayName: key[0],
              role: 'member',
              joinedAt: DateTime(2026),
            ),
        ],
      );
      await store.enqueue(
        _scope,
        'a',
        _draft('first', recipients: [_reference]),
      );
      await store.enqueue(
        _scope,
        'b',
        _draft('second', recipients: ['f' * 64]),
      );
      for (final chat in ['x', 'y', 'z', 'w']) {
        await store.enqueue(_scope, chat, _draft(chat, channelId: chat));
      }
      for (var i = 0; i < 2; i++) {
        await runner.drain(_scope, () => true, retryDeferred: false);
        expect(relay.published.map((e) => e.content), ['first', 'x']);
      }
    },
  );

  testWidgets('Retry button releases the local delay before its timer fires', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final key = 'https://relay.example/${_scope.pubkey}/channel';
    final relay = _Relay([
      RelayEventRejectedException('error: temporarily unavailable'),
    ]);
    late ProviderContainer container;
    late Completer<void> delayed;
    late Future<int> removed;
    late Timer delay;
    await tester.runAsync(() async {
      delayed = Completer<void>();
      final prefs = await SharedPreferences.getInstance();
      final queue = SoloQueueStore(
        key,
        prefs,
        () => Uint8List(32),
        null,
        path: p.join(directory.path, 'tap.sqlite'),
      );
      addTearDown(queue.dispose);
      await queue.ready;
      await store.enqueue(_scope, 'ordered-tap', _draft('retry me'));
      final messages = await store.list(_scope);
      await runZoned(
        () async {
          container = ProviderContainer(
            overrides: [
              authProvider.overrideWith(_Auth.new),
              relaySessionProvider.overrideWith(() => relay),
              relayConfigProvider.overrideWith(_Config.new),
              textOutboxScopeProvider.overrideWithValue(_scope),
              textOutboxStoreProvider.overrideWithValue(store),
              textOutboxMessagesProvider(
                _scope,
              ).overrideWith((_) async => messages),
              soloQueueStore(key).overrideWithValue(queue),
              channelTypingProvider('channel').overrideWith(_Idle.new),
              observerRelayProvider.overrideWith(_Observer.new),
              composeDraftsProvider.overrideWith(_Drafts.new),
              outboxSendMessageProvider.overrideWithValue(
                delivery(relay).sender,
              ),
            ],
          );
          await container.read(authProvider.future);
          container.read(textOutboxRunnerProvider);
          await delayed.future.timeout(const Duration(seconds: 5));
          removed = store.changes.first;
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            if (duration == const Duration(seconds: 2) &&
                relay.published.length == 1 &&
                !delayed.isCompleted) {
              delay = parent.createTimer(
                zone,
                const Duration(minutes: 1),
                callback,
              );
              delayed.complete();
              return delay;
            }
            return parent.createTimer(zone, duration, callback);
          },
        ),
      );
    });
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(),
          home: Scaffold(
            body: TextOutboxRows(
              scope: _scope,
              channelId: 'channel',
              parentId: 'parent',
              visibleEventIds: [],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(delay.isActive, isTrue);
    await tester.tap(find.text('Retry'));
    await tester.runAsync(() async {
      await removed.timeout(const Duration(seconds: 5));
      expect(await store.list(_scope), isEmpty);
    });
    expect(delay.isActive, isFalse);
    expect(relay.published, hasLength(2));
    expect(relay.published.last.id, relay.published.first.id);
  });

  test('manual retry wakes only the tapped row during a delay', () async {
    final checks = OutboxReceipts();
    addTearDown(checks.dispose);
    final relay = _Relay([RelayEventRejectedException('error: unavailable')]);
    final runner = delivery(
      relay,
      receipts: checks,
      wake: () {},
      soloReady: (_) async => true,
    );
    await store.enqueue(_scope, 'ordered-a', _draft('a'));
    await store.enqueue(_scope, 'ordered-b', _draft('b', channelId: 'b'));
    checks.defer('ordered-b', () {});
    await runner.drain(_scope, () => true, retryDeferred: false);
    expect(checks.waiting('ordered-a'), isTrue);
    checks.retry('ordered-a');
    await runner.drain(_scope, () => true, retryDeferred: false);
    await runner.drain(_scope, () => true, retryDeferred: false);
    expect(relay.published.map((e) => e.content), ['a', 'a']);
    expect(relay.published.first.id, relay.published.last.id);
    expect(checks.waiting('ordered-b'), isTrue);
  });

  testWidgets(
    'shared outage delay grows across chats and Retry targets one row',
    (tester) async {
      final checks = OutboxReceipts(schedule: Zone.current.createTimer);
      addTearDown(checks.dispose);
      final relay = _Relay(
        List.generate(
          8,
          (_) => RelayEventRejectedException('error: unavailable'),
        ),
      );
      final runner = delivery(relay, receipts: checks, wake: () {});
      Future<void> pass() async {
        await tester.runAsync(() async {
          await runner.drain(_scope, () => true, retryDeferred: false);
        });
      }

      await tester.runAsync(() async {
        await store.enqueue(_scope, 'x', _draft('x', channelId: 'x'));
        await store.setStatus(_scope, 'x', TextOutboxStatus.failed);
        await store.enqueue(_scope, 'y', _draft('y', channelId: 'y'));
        await store.setStatus(_scope, 'y', TextOutboxStatus.unconfirmed);
        for (final chat in ['a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i', 'j']) {
          await store.enqueue(_scope, chat, _draft(chat, channelId: chat));
        }
      });
      await pass();
      await tester.pump(const Duration(seconds: 2));
      await pass();
      await tester.pump(const Duration(seconds: 2));
      await pass();
      expect(relay.published.map((e) => e.content), ['a', 'b', 'c']);
      await tester.pump(const Duration(seconds: 2));
      await pass();
      expect(relay.published.map((e) => e.content), ['a', 'b', 'c', 'a']);
      await tester.runAsync(() => store.retry(_scope, 'x'));
      await pass();
      expect(relay.published.last.content, 'x');
      await tester.runAsync(() => store.retry(_scope, 'y'));
      await pass();
      expect(relay.published.last.content, 'y');
      checks.retry('e');
      await pass();
      expect(relay.published.map((e) => e.content), [
        'a',
        'b',
        'c',
        'a',
        'x',
        'y',
        'e',
      ]);
      checks.dispose();
    },
  );

  test(
    'closed Solo bounds rosters and recovers capacity without pausing peers',
    () async {
      final relay = _Relay();
      final gate = Completer<void>();
      final started = Completer<void>();
      final sent = Completer<void>();
      final reads = <String, int>{};
      final chats = ['a', 'b', 'c', 'd', 'e'];
      for (final id in chats) {
        await store.enqueue(
          _scope,
          id,
          _draft(id, channelId: id, personal: true, recipients: [_reference]),
        );
      }
      await store.enqueue(_scope, 'other', _draft('other', channelId: 'other'));
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          authProvider.overrideWith(_Auth.new),
          relaySessionProvider.overrideWith(() => relay),
          relayConfigProvider.overrideWith(_Config.new),
          textOutboxScopeProvider.overrideWithValue(_scope),
          textOutboxStoreProvider.overrideWithValue(store),
          composeDraftsProvider.overrideWith(_Drafts.new),
          userCacheProvider.overrideWith(() => _Cache({})),
          for (final id in chats)
            channelMembersProvider(id).overrideWith((ref) async {
              final n = reads.update(id, (v) => v + 1, ifAbsent: () => 1);
              await gate.future;
              if (id == 'a' && n == 1) {
                throw RelayClosedException(
                  RelayCall.history,
                  'error: too many subscriptions',
                );
              }
              return [
                ChannelMember(
                  pubkey: _reference,
                  displayName: 'Agent',
                  role: 'bot',
                  joinedAt: DateTime(2026),
                ),
              ];
            }),
        ],
      );
      addTearDown(container.dispose);
      relay.onPublish = (event) {
        if (event.content == 'other') started.complete();
        if (relay.published.length == 6) sent.complete();
      };
      await container.read(authProvider.future);
      container.read(textOutboxRunnerProvider);
      await started.future.timeout(const Duration(seconds: 5));
      expect(reads.length, 3);
      gate.complete();
      await sent.future.timeout(const Duration(seconds: 10));
      expect(reads['a'], 2);
      expect(
        relay.published.map((e) => e.content),
        unorderedEquals([...chats, 'other']),
      );
      await store.changes.first;
    },
  );

  test(
    'a new roster during draft release and pending ownership let a DM retry',
    () async {
      final relay = _Relay([RelayEventRejectedException('error: unavailable')]);
      final ownership = Completer<bool>();
      final refresh = Completer<List<ChannelMember>>();
      final retried = Completer<void>();
      final all = Completer<void>();
      final drafts = _Drafts();
      final members = [
        ChannelMember(
          pubkey: _reference,
          displayName: 'Agent',
          role: 'bot',
          joinedAt: DateTime(2026),
        ),
      ];
      await store.enqueue(_scope, 'dm', _draft('dm', channelId: 'dm'));
      for (final id in ['release', 'owns']) {
        await store.enqueue(
          _scope,
          id,
          _draft(
            id,
            channelId: id,
            personal: true,
            recipients: [_reference],
            implicit: id == 'owns' ? [_reference] : [],
          ),
        );
      }
      var reads = 0;
      final roster = channelMembersProvider('release');
      final container = ProviderContainer(
        overrides: [
          authProvider.overrideWith(_Auth.new),
          relaySessionProvider.overrideWith(() => relay),
          relayConfigProvider.overrideWith(_Config.new),
          textOutboxScopeProvider.overrideWithValue(_scope),
          textOutboxStoreProvider.overrideWithValue(store),
          composeDraftsProvider.overrideWith(() => drafts),
          userCacheProvider.overrideWith(() => _Cache({})),
          roster.overrideWith(
            (_) => ++reads == 1 ? Future.value(members) : refresh.future,
          ),
          channelMembersProvider('owns').overrideWith((_) async => members),
          meAssistantOwnershipProvider(
            _reference,
          ).overrideWith((_) => ownership.future),
        ],
      );
      addTearDown(container.dispose);
      drafts.releasing = (id) {
        if (id == 'release' && reads == 1) container.invalidate(roster);
      };
      relay.onPublish = (event) {
        if (relay.published.length == 2) retried.complete();
        if (relay.published.length == 4) all.complete();
      };
      await container.read(authProvider.future);
      container.read(textOutboxRunnerProvider);
      await retried.future.timeout(const Duration(seconds: 6));
      expect(relay.published.map((e) => e.content), ['dm', 'dm']);
      expect(reads, 2);
      refresh.complete(members);
      ownership.complete(true);
      await all.future.timeout(const Duration(seconds: 5));
      await store.changes.first;
    },
  );

  testWidgets('a single delayed retry skips the empty cooldown wake', (
    tester,
  ) async {
    final checks = OutboxReceipts(schedule: Zone.current.createTimer);
    addTearDown(checks.dispose);
    final relay = _Relay(
      List.generate(
        2,
        (_) => RelayEventRejectedException('error: unavailable'),
      ),
    );
    var wakes = 0;
    final runner = delivery(relay, receipts: checks, wake: () => wakes++);
    Future<void> pass() async {
      await tester.runAsync(() async {
        await runner.drain(_scope, () => true, retryDeferred: false);
      });
    }

    await tester.runAsync(() => store.enqueue(_scope, 'one', _draft('one')));
    await pass();
    await tester.pump(const Duration(seconds: 2));
    expect(wakes, 1);
    await pass();
    await tester.pump(const Duration(seconds: 2));
    expect(wakes, 1);
    await tester.pump(const Duration(seconds: 2));
    expect(wakes, 2);
    await pass();
    expect(relay.stored.single.content, 'one');
    checks.dispose();
  });

  test('closed Solo retains one roster across two pauses', () async {
    final relay = _Relay(
      List.generate(
        3,
        (_) => RelayEventRejectedException('error: unavailable'),
      ),
    );
    final roster = Completer<List<ChannelMember>>();
    final sent = Completer<void>();
    var reads = 0;
    for (final id in ['a', 'b']) {
      await store.enqueue(_scope, id, _draft(id, channelId: id));
    }
    await store.enqueue(
      _scope,
      'c',
      _draft('c', personal: true, recipients: [_reference]),
    );
    final container = ProviderContainer(
      overrides: [
        authProvider.overrideWith(_Auth.new),
        relaySessionProvider.overrideWith(() => relay),
        relayConfigProvider.overrideWith(_Config.new),
        textOutboxScopeProvider.overrideWithValue(_scope),
        textOutboxStoreProvider.overrideWithValue(store),
        composeDraftsProvider.overrideWith(_Drafts.new),
        userCacheProvider.overrideWith(() => _Cache({})),
        channelMembersProvider('channel').overrideWith((ref) {
          reads++;
          return roster.future;
        }),
      ],
    );
    addTearDown(container.dispose);
    relay.onPublish = (event) {
      if (relay.published.length == 3) {
        roster.complete([
          ChannelMember(
            pubkey: _reference,
            displayName: 'C',
            role: 'bot',
            joinedAt: DateTime(2026),
          ),
        ]);
      }
      if (event.content == 'c') sent.complete();
    };
    await container.read(authProvider.future);
    container.read(textOutboxRunnerProvider);
    await sent.future.timeout(const Duration(seconds: 12));
    expect(relay.published.take(4).map((e) => e.content), ['a', 'b', 'a', 'c']);
    expect(reads, 1);
    await store.changes.first.timeout(const Duration(seconds: 5));
  });

  testWidgets('a failed row cannot starve recovering chats', (tester) async {
    final checks = OutboxReceipts(schedule: Zone.current.createTimer);
    addTearDown(checks.dispose);
    final relay = _Relay(
      List.generate(
        10,
        (i) => i == 6 || i == 8
            ? null
            : RelayEventRejectedException('error: unavailable'),
      ),
    );
    final runner = delivery(relay, receipts: checks, wake: () {});
    await tester.runAsync(() async {
      for (final chat in ['x', 'a', 'b', 'c', 'd']) {
        await store.enqueue(_scope, chat, _draft(chat, channelId: chat));
      }
      await store.setStatus(_scope, 'x', TextOutboxStatus.failed);
    });
    for (final seconds in [0, 2, 4, 8, 16, 32]) {
      await tester.pump(Duration(seconds: seconds));
      await tester.runAsync(() async {
        await runner.drain(_scope, () => true, retryDeferred: false);
      });
    }
    expect(relay.published.map((e) => e.content), [
      'a',
      'b',
      'c',
      'a',
      'd',
      'b',
      'c',
      'a',
      'd',
      'b',
    ]);
    expect(relay.stored.map((e) => e.content), ['c', 'd']);
    checks.dispose();
  });

  testWidgets('independent agents rotate while overlapping sends stay behind', (
    tester,
  ) async {
    final checks = OutboxReceipts(schedule: Zone.current.createTimer);
    addTearDown(checks.dispose);
    final relay = _Relay(
      List.generate(
        6,
        (_) => RelayEventRejectedException('error: unavailable'),
      ),
    );
    final keys = ['a' * 64, 'b' * 64, 'c' * 64];
    var busy = true;
    final runner = delivery(
      relay,
      receipts: checks,
      wake: () {},
      soloReady: (_) async => true,
      idle: (row) => row.id != 'ordered-manual' || !busy,
      members: [
        for (final key in keys)
          ChannelMember(
            pubkey: key,
            displayName: key[0],
            role: 'bot',
            joinedAt: DateTime(2026),
          ),
      ],
    );
    Future<void> pass() async {
      await tester.runAsync(() async {
        await runner.drain(_scope, () => true, retryDeferred: false);
      });
    }

    await tester.runAsync(() async {
      for (final name in ['a', 'b', 'again', 'c']) {
        await store.enqueue(
          _scope,
          name,
          _draft(name, personal: true, recipients: [name[0] * 64]),
        );
      }
      await store.enqueue(
        _scope,
        'ordered-manual',
        _draft('manual', channelId: 'elsewhere'),
      );
    });
    await pass();
    expect(relay.published.map((e) => e.content), ['a', 'b']);
    checks.retry('ordered-manual');
    await pass();
    busy = false;
    await pass();
    expect(relay.published.last.content, 'manual');
    await tester.pump(const Duration(seconds: 2));
    await pass();
    expect(relay.published.map((e) => e.content), ['a', 'b', 'manual', 'c']);
    checks.dispose();
  });

  testWidgets('independent retry timers preserve 2, 4, 8 seconds', (
    tester,
  ) async {
    final clock = Zone.current;
    final checks = OutboxReceipts(schedule: clock.createTimer);
    addTearDown(checks.dispose);
    final relay = _Relay(
      List.generate(
        8,
        (_) => RelayEventRejectedException('error: temporarily unavailable'),
      ),
    );
    final runner = delivery(
      relay,
      receipts: checks,
      wake: () {},
      soloReady: (_) async => true,
    );
    Future<void> pass() async {
      await tester.runAsync(() async {
        await runner.drain(_scope, () => true, retryDeferred: false);
      });
    }

    await tester.runAsync(() async {
      for (final chat in ['a', 'b']) {
        await store.enqueue(
          _scope,
          'ordered-$chat',
          _draft(chat, channelId: chat),
        );
      }
    });
    await pass();
    var attempts = 2;
    for (final delay in [2, 4, 8]) {
      expect(relay.published, hasLength(attempts));
      await tester.pump(Duration(seconds: delay - 1));
      await pass();
      expect(relay.queries.length, lessThanOrEqualTo(attempts));
      expect(relay.published, hasLength(attempts));
      await tester.pump(const Duration(seconds: 1));
      await pass();
      await pass();
      expect(relay.published, hasLength(++attempts));
    }
    expect(relay.published.map((e) => e.content), ['a', 'b', 'a', 'b', 'a']);
    checks.dispose();
  });

  test('subscription capacity retries are bounded', () {
    final error = RelayClosedException(
      RelayCall.history,
      'error: too many subscriptions',
    );
    expect(recoveryRosterRetry(0, error), isNotNull);
    expect(recoveryRosterRetry(20, error), isNull);
  });

  test('marker-only reservation leaves pending orders in place', () async {
    await store.enqueue(
      _scope,
      'ordered-existing',
      _draft('existing', recipients: [_reference]),
    );
    await store.reserveOrder(_scope, () async {
      expect(await store.hasOrderedSend(_scope, 'channel'), isTrue);
    });
    expect((await store.list(_scope)).single.id, 'ordered-existing');
  });

  test('a rollback can reuse a draft ID after an unrelated write', () async {
    await store.enqueue(_scope, 'plain-before', _draft('before'));
    await store.reserveOrder(_scope, () async {
      await store.remove(_scope, 'plain-before');
    });
    store.close();
    store = TextOutboxStore(
      directory: () async => directory,
      keepClaim: (_) => true,
    );
    expect(await store.hasOrderedSend(_scope, 'channel'), isFalse);
    final file = File(p.join(directory.path, 'outbox.sqlite'));
    await file.writeAsString('damaged');
    reopen();
    await expectLater(
      store.hasOrderedSend(_scope, 'channel'),
      throwsA(isA<SqliteException>()),
    );
  });

  test('a background roster stops on a terminal refusal', () {
    expect(
      recoveryMembersProvider('channel'),
      channelMembersProvider('channel'),
    );
    expect(
      recoveryRosterRetry(
        0,
        RelayClosedException(
          RelayCall.history,
          'restricted: membership required',
        ),
      ),
      isNull,
    );
    expect(recoveryRosterRetry(0, TimeoutException('socket')), isNotNull);
  });

  test('unreadable legacy outbox cannot have ordered predecessors', () async {
    // A database from main has neither positive nor empty sidecars.
    expect(directory.listSync(), isEmpty);
    await File(
      p.join(directory.path, 'outbox.sqlite'),
    ).writeAsString('damaged');
    expect(await store.hasOrderedSend(_scope, 'channel'), isFalse);
  });

  test('Retry reconciles a failed receipt while still busy', () async {
    final relay = _Relay([TimeoutException('ack')]);
    relay.onPublish = relay.stored.add;
    await store.enqueue(_scope, 'ordered-ack', _draft('ack'));
    await delivery(
      relay,
      soloReady: (_) async => true,
    ).drain(_scope, () => true);
    final checks = OutboxReceipts();
    final runner = delivery(
      relay,
      receipts: checks,
      soloReady: (_) async => false,
    );
    relay.failLookup = true;
    await runner.drain(_scope, () => true);
    relay.failLookup = false;
    checks.retry('ordered-ack');
    await runner.drain(_scope, () => true);
    expect(await store.list(_scope), isEmpty);
    expect(relay.published, hasLength(1));
    expect(relay.queries, hasLength(2));
  });

  test(
    'a socket cancellation after authorization still requires a fresh check',
    () async {
      final relay = _Relay()..cancelAtSocket = true;
      var count = 0;
      await store.enqueue(_scope, 'ordered-cancel', _draft('cancel'));
      final runner = delivery(
        relay,
        soloReady: (_) async => true,
        prepare: (_) async {
          count++;
        },
      );
      await runner.drain(_scope, () => true);
      relay.cancelAtSocket = false;
      await runner.drain(_scope, () => true);
      await runner.drain(_scope, () => true);
      expect(count, 2);
      expect(relay.queries, isEmpty);
      expect(relay.published, hasLength(1));
    },
  );

  test(
    'disconnect during first signature forces ownership preparation again',
    () async {
      store.close();
      var saving = false;
      var connected = true;
      store = TextOutboxStore(
        directory: () async {
          if (saving) {
            connected = false;
            saving = false;
          }
          return directory;
        },
      );
      await store.enqueue(_scope, 'ordered-cut', _draft('cut'));
      final relay = _Relay();
      var prepared = 0;
      final runner = delivery(
        relay,
        soloReady: (_) async => true,
        prepare: (_) async {
          if (++prepared == 1) {
            saving = true;
          } else {
            throw StateError('ownership revoked');
          }
        },
      );
      await runner.drain(_scope, () => connected);
      connected = true;
      await runner.drain(_scope, () => connected);
      await runner.drain(_scope, () => connected);
      expect(prepared, 2);
      expect(relay.published, isEmpty);
      expect(relay.queries, isEmpty);
    },
  );

  test(
    'ordered lost acknowledgement reconciles before waiting on the agent',
    () async {
      final relay = _Relay([TimeoutException('ack')]);
      await store.enqueue(_scope, 'ordered-ack', _draft('ack'));
      relay.onPublish = relay.stored.add;
      await delivery(
        relay,
        soloReady: (_) async => true,
      ).drain(_scope, () => true);
      expect(relay.published, hasLength(1));
      await store.enqueue(
        _scope,
        'independent',
        _draft('other', channelId: 'other'),
      );
      final lookup = Completer<void>();
      relay.lookup = lookup.future;
      relay.onPublish = (_) => lookup.complete();
      await delivery(
        relay,
        soloReady: (_) async => false,
      ).drain(_scope, () => true).timeout(const Duration(seconds: 5));
      expect(relay.published.removeLast().content, 'other');
      expect(await store.list(_scope), isEmpty);
      expect(relay.published, hasLength(1));
    },
  );

  test(
    'failed stop preserves recipient order and lets another DM through',
    () async {
      store.close();
      var fail = false;
      store = TextOutboxStore(
        directory: () async {
          if (fail) {
            fail = false;
            throw FileSystemException('delete failed');
          }
          return directory;
        },
      );
      final relay = _Relay();
      final gate = Completer<void>();
      relay.gate = gate.future;
      for (final id in ['first', 'second']) {
        await store.enqueue(
          _scope,
          'ordered-$id',
          _draft(id, recipients: [_reference]),
        );
      }
      await store.enqueue(
        _scope,
        'independent',
        _draft('other', channelId: 'other'),
      );
      final runner = delivery(
        relay,
        soloReady: (_) async => true,
        members: [
          ChannelMember(
            pubkey: _reference,
            role: 'bot',
            joinedAt: DateTime(2026),
          ),
        ],
      );
      final sending = runner.drain(_scope, () => true);
      await relay.atGate.future;
      final wake = store.changes.first;
      fail = true;
      await expectLater(
        store.stopRetrying(_scope, 'ordered-first'),
        throwsA(isA<FileSystemException>()),
      );
      await wake.timeout(const Duration(seconds: 5));
      gate.complete();
      await sending;
      expect(relay.published.map((event) => event.content), ['other']);
      await runner.drain(_scope, () => true);
      expect(relay.published.map((event) => event.content), [
        'other',
        'first',
        'second',
      ]);
    },
  );

  test('stopping a pending ordered send fences a delayed publish', () async {
    final relay = _Relay();
    final gate = Completer<void>();
    relay.gate = gate.future;
    await store.enqueue(_scope, 'ordered-stop', _draft('stop'));
    final sending = delivery(
      relay,
      soloReady: (_) async => true,
    ).drain(_scope, () => true);
    await relay.atGate.future;
    await store.stopRetrying(_scope, 'ordered-stop');
    gate.complete();
    await sending;
    expect(relay.published, isEmpty);
    expect(await store.list(_scope), isEmpty);
  });

  test(
    'upgrade establishes scoped evidence only after a readable check',
    () async {
      const other = (communityId: 'second', pubkey: 'other');
      await store.enqueue(other, 'ordered-other', _draft('other'));
      reopen();
      final file = File(p.join(directory.path, 'outbox.sqlite'));
      final bytes = await file.readAsBytes();
      await file.writeAsString('damaged');
      expect(await store.hasOrderedSend(_scope, 'channel'), isFalse);
      await file.writeAsBytes(bytes);
      reopen();
      expect(await store.hasOrderedSend(_scope, 'channel'), isFalse);
      await file.writeAsString('damaged');
      await expectLater(
        store.retry(_scope, 'failed-dm'),
        throwsA(isA<SqliteException>()),
      );
      reopen();
      expect(await store.hasOrderedSend(_scope, 'channel'), isFalse);
      await expectLater(
        store.hasOrderedSend(other, 'channel'),
        throwsA(isA<SqliteException>()),
      );
    },
  );

  test(
    'a failed order can be requeued on rollback but an ordinary retry cannot create one',
    () async {
      const other = (communityId: 'second', pubkey: 'other');
      await store.enqueue(_scope, 'ordered-a', _draft('a'));
      await store.setStatus(_scope, 'ordered-a', TextOutboxStatus.failed);
      await store.enqueue(other, 'dm', _draft('dm'));
      await store.setStatus(other, 'dm', TextOutboxStatus.failed);
      await store.retry(other, 'dm');
      reopen();
      await File(
        p.join(directory.path, 'outbox.sqlite'),
      ).writeAsString('damaged');
      await expectLater(
        store.hasOrderedSend(_scope, 'channel'),
        throwsA(isA<SqliteException>()),
      );
      expect(await store.hasOrderedSend(other, 'channel'), isFalse);
      expect(
        await store.hasOrderedSend((
          communityId: 'third',
          pubkey: 'other',
        ), 'channel'),
        isFalse,
      );
    },
  );

  test('Solo ordering checks reuse the committed recipient index', () async {
    var reads = 0;
    final local = TextOutboxStore(
      directory: () async {
        reads++;
        return directory;
      },
    );
    addTearDown(local.close);
    await local.enqueue(
      _scope,
      'solo-X',
      _draft('X', recipients: [_reference]),
      ordered: true,
    );
    final afterWrite = reads;
    expect(await local.hasOrderedSend(_scope, 'channel', [_reference]), isTrue);
    expect(await local.hasOrderedSend(_scope, 'other'), isFalse);
    expect(await local.hasOrderedSend(_scope, 'channel', ['other']), isFalse);
    expect(reads, afterWrite);
    await local.remove(_scope, 'solo-X');
    expect(await local.hasOrderedSend(_scope, 'channel'), isFalse);
    expect(reads, afterWrite + 1);
    final file = File(p.join(directory.path, 'outbox.sqlite'));
    final clean = await file.readAsBytes();
    await file.writeAsString('damaged database');
    reopen();
    await expectLater(
      store.removeOrphans({_scope}),
      throwsA(isA<SqliteException>()),
    );
    expect(await store.hasOrderedSend(_scope, 'channel'), isFalse);
    await file.writeAsBytes(clean);
    await store.enqueue(_scope, 'ordered-new', _draft('later'));
    await file.writeAsString('damaged database');
    reopen();
    await expectLater(
      store.hasOrderedSend(_scope, 'channel'),
      throwsA(isA<SqliteException>()),
    );
  });

  test(
    'Solo recovery gates only the affected conversation after reopen',
    () async {
      SharedPreferences.setMockInitialValues({});
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final queue = SoloQueueStore(
        'chat',
        await SharedPreferences.getInstance(),
        () => Uint8List(32),
        container.read(queueDatabase),
      );
      addTearDown(queue.dispose);
      queue.rows.add({
        'held': true,
        'text': 'Consult @Bo Smith tomorrow',
        'mentions': ['old'],
        'reserved': ['bo'],
        'reservedRanges': [
          [8, 11, 'bo'],
        ],
        'possibleNames': [_reference],
        'media': [],
      });
      await queue.save();
      final restored = SoloQueueStore(
        'chat',
        await SharedPreferences.getInstance(),
        () => Uint8List(32),
        container.read(queueDatabase),
      );
      expect(await restored.readyForOrderedOutbox({_reference}), isFalse);
      expect(await restored.readyForOrderedOutbox({'old'}), isTrue);
      expect(
        await restored.readyForOrderedOutbox({
          _reference,
        }, (row, possible) async => true),
        isTrue,
      );
      restored.dispose();
      queue.editing = {
        'text': 'ask @Bo Smith today',
        'resolving': true,
        'position': 0,
        'implicit': ['scout'],
        'reserved': ['stale'],
        'mentions': ['stale'],
        'media': [],
        'reservedRanges': [],
      };
      await queue.save();
      final interrupted = SoloQueueStore(
        'chat',
        await SharedPreferences.getInstance(),
        () => Uint8List(32),
        container.read(queueDatabase),
      );
      final roster = QueueNames([
        ('stale', 'Carol'),
        ('smith', 'Bo Smith'),
      ], loading: false);
      addTearDown(roster.dispose);
      Future<bool> unrelated(QueueRow row, Set<String> keys) async =>
          !roster.forRow(row)!.any(keys.contains);
      expect(
        await interrupted.readyForOrderedOutbox({'stale'}, unrelated),
        isTrue,
      );
      expect(
        await interrupted.readyForOrderedOutbox({'smith'}, unrelated),
        isFalse,
      );
      expect(
        await interrupted.readyForOrderedOutbox({'scout'}, unrelated),
        isFalse,
      );
      interrupted.editing!.addAll({
        'text': 'plain prose',
        'possibleNames': ['carol'],
      });
      interrupted.rows.clear();
      await interrupted.save();
      final plain = SoloQueueStore(
        'chat',
        await SharedPreferences.getInstance(),
        () => Uint8List(32),
        container.read(queueDatabase),
      );
      expect(
        await plain.readyForOrderedOutbox(
          {'carol'},
          null,
          (_) => fail('plain text should not need a roster'),
        ),
        isTrue,
      );
      expect(
        await plain.readyForOrderedOutbox(
          {'scout'},
          null,
          (_) => fail('plain text should not need a roster'),
        ),
        isFalse,
      );
      plain.editing!['text'] = 'send to name@example.org';
      expect(
        await plain.readyForOrderedOutbox(
          {'carol'},
          null,
          (_) => fail('email should not need a roster'),
        ),
        isTrue,
      );
      plain.dispose();
      interrupted.editing!.addAll({
        'text': '@Bo Smith today',
        'bindings': [
          {'pubkey': 'smith', 'start': 0, 'end': 9},
        ],
      });
      expect(
        await interrupted.readyForOrderedOutbox({'scout'}, unrelated),
        isTrue,
      );
      expect(
        await interrupted.readyForOrderedOutbox({'smith'}, unrelated),
        isFalse,
      );
      final paused = Completer<bool>();
      final check = interrupted.readyForOrderedOutbox({
        'stale',
      }, (_, _) => paused.future);
      interrupted.editing!['implicit'] = ['stale'];
      interrupted.editing!['bindings'] = [];
      await interrupted.save();
      paused.complete(true);
      expect(await check, isFalse);
      interrupted.dispose();
      queue.editing = null;
      final gate = Completer<void>();
      queue.pending = gate.future;
      final saving = queue.save();
      final released = Completer<void>();
      queue.releaseListeners.add(released.complete);
      expect(await queue.readyForOrderedOutbox({_reference}), isFalse);
      expect(released.isCompleted, isFalse);
      gate.complete();
      await saving;
      await released.future;
      queue.releaseListeners.clear();
      await store.enqueue(
        _scope,
        'ordered-B',
        _draft('B', recipients: [_reference]),
      );
      reopen();
      expect(await store.hasOrderedSend(_scope, 'channel'), isTrue);
      expect(await store.hasOrderedSend(_scope, 'other'), isFalse);
      await store.enqueue(
        _scope,
        'solo-C',
        _draft('C', recipients: [_reference]),
        ordered: true,
      );
      await store.setStatus(_scope, 'solo-C', TextOutboxStatus.failed);
      await store.retry(_scope, 'solo-C');
      final carol = 'c' * 64;
      expect(await store.hasOrderedSend(_scope, 'channel', [carol]), isFalse);
      await store.enqueue(
        _scope,
        'carol',
        _draft('independent', recipients: [carol], personal: true),
      );
      await store.enqueue(_scope, 'third', _draft('third', channelId: 'other'));
      reopen();
      final relay = _Relay([]);
      var typing = false;
      final runner = delivery(
        relay,
        prepare: (message) async {
          if (message.id == 'ordered-B') typing = true;
        },
        idle: (message) => message.id != 'ordered-B' || !typing,
        soloReady: (row) =>
            queue.readyForOrderedOutbox(row.draft.recipients.toSet()),
        members: [
          ChannelMember(pubkey: carol, role: 'bot', joinedAt: DateTime(2026)),
          ChannelMember(
            pubkey: _reference,
            role: 'bot',
            joinedAt: DateTime(2026),
          ),
        ],
      );
      expect(await runner.drain(_scope, () => true), isTrue);
      expect(relay.published.map((m) => m.content), ['independent', 'third']);
      final remaining = await store.list(_scope);
      expect(remaining.last.id, 'solo-C');
      expect(remaining.last.ordered, isTrue);
      queue.rows.clear();
      await queue.save();
      expect(await runner.drain(_scope, () => true), isTrue);
      expect(relay.published.map((m) => m.content), ['independent', 'third']);
      expect(
        await delivery(
          relay,
          soloReady: (_) async => true,
          members: [
            ChannelMember(
              pubkey: _reference,
              role: 'bot',
              joinedAt: DateTime(2026),
            ),
          ],
        ).drain(_scope, () => true),
        isFalse,
      );
      expect(await store.hasOrderedSend(_scope, 'channel'), isFalse);
      expect(relay.published.map((m) => m.content), [
        'independent',
        'third',
        'B',
        'C',
      ]);
    },
  );

  test('a DM queued before the app knew its partner keeps the partner '
      'through a restart, and tags it when signed', () async {
    // Queued offline, before the agent directory or the conversation list
    // loaded: the row keeps the DM's partners.
    final agent = 'a' * 64;
    await store.enqueue(
      _scope,
      'send',
      _draft('hi agent', dmPartners: [_keys.public, agent]),
    );
    reopen();
    expect((await store.list(_scope)).single.draft.dmPartners, [
      _keys.public,
      agent,
    ]);

    // Nothing about the partner is cached yet, and a member read would never
    // finish: delivery reads neither, and tags the unknown partner.
    final relay = _Relay([RelayAckLostError()]);
    expect(
      await delivery(
        relay,
        fetchMembers: (_) => Completer<List<ChannelMember>>().future,
      ).drain(_scope, () => true),
      isTrue,
    );
    expect(
      relay.published.single.tags.where((tag) => tag.first == 'p').toList(),
      [
        ['p', agent],
      ],
    );

    // The retry republishes the saved bytes without deciding tags again,
    // checking them against the members as any saved send does.
    expect(
      await delivery(
        relay,
        members: [
          for (final pubkey in [_keys.public, agent])
            ChannelMember(
              pubkey: pubkey,
              role: 'member',
              joinedAt: DateTime(2026),
            ),
        ],
      ).drain(_scope, () => true),
      isFalse,
    );
    expect(relay.published, hasLength(2));
    expect(relay.published.last.toJson(), relay.published.first.toJson());
    expect(relay.stored.map((event) => event.id), [relay.published.first.id]);
    expect(await store.list(_scope), isEmpty);
  });

  test('queueing a DM saves partners from the latest cached roster while a '
      'member read is still loading, over older metadata', () async {
    final agent = 'a' * 64;
    final human = 'b' * 64;
    // The conversation metadata predates the agent replacing the person.
    final dm = Channel(
      id: 'channel',
      name: '',
      channelType: 'dm',
      visibility: 'private',
      description: '',
      createdBy: _keys.public,
      createdAt: DateTime(2026),
      memberCount: 2,
      participantPubkeys: [_keys.public, human],
      isMember: true,
    );
    ChannelMember member(String pubkey) =>
        ChannelMember(pubkey: pubkey, role: 'member', joinedAt: DateTime(2026));
    final container = ProviderContainer(
      overrides: [
        textOutboxScopeProvider.overrideWithValue(_scope),
        textOutboxStoreProvider.overrideWithValue(store),
        // A refresh is in flight, and the last roster read named the agent.
        channelMembersProvider(
          dm.id,
        ).overrideWith((ref) => Completer<List<ChannelMember>>().future),
        latestChannelMembersProvider(
          dm.id,
        ).overrideWithValue([member(_keys.public), member(agent)]),
      ],
    );
    addTearDown(container.dispose);
    await container.read(queueConversationTextProvider)(
      scope: _scope,
      id: 'send',
      channelId: dm.id,
      channel: dm,
      text: 'hello',
      content: 'hello',
      recipients: const [],
      tags: const [],
    );
    reopen();
    expect((await store.list(_scope)).single.draft.dmPartners, [agent]);

    // After a restart, the agent is tagged when the row signs.
    final relay = _Relay();
    expect(
      await delivery(
        relay,
        profiles: {
          human: UserProfile(pubkey: human),
          agent: UserProfile(pubkey: agent, ownerPubkey: human),
        },
      ).drain(_scope, () => true),
      isFalse,
    );
    expect(
      relay.published.single.tags.where((tag) => tag.first == 'p').toList(),
      [
        ['p', agent],
      ],
    );
  });

  test(
    'queueing a mention of a member who joined a DM in place, after the '
    'roster read failed, saves partners from the metadata and sends',
    () async {
      final human = 'b' * 64;
      final joined = 'c' * 64;
      // The metadata names the member who joined; the roster cached before
      // the failed read does not.
      final dm = Channel(
        id: 'channel',
        name: '',
        channelType: 'dm',
        visibility: 'private',
        description: '',
        createdBy: _keys.public,
        createdAt: DateTime(2026),
        memberCount: 3,
        participantPubkeys: [_keys.public, human, joined],
        isMember: true,
      );
      ChannelMember member(String pubkey) => ChannelMember(
        pubkey: pubkey,
        role: 'member',
        joinedAt: DateTime(2026),
      );
      final container = ProviderContainer(
        overrides: [
          textOutboxScopeProvider.overrideWithValue(_scope),
          textOutboxStoreProvider.overrideWithValue(store),
          channelMembersProvider(dm.id).overrideWith(
            (ref) async => throw StateError('membership unavailable'),
          ),
          latestChannelMembersProvider(
            dm.id,
          ).overrideWithValue([member(_keys.public), member(human)]),
        ],
      );
      addTearDown(container.dispose);
      await expectLater(
        container.read(channelMembersProvider(dm.id).future),
        throwsStateError,
      );
      await container.read(queueConversationTextProvider)(
        scope: _scope,
        id: 'send',
        channelId: dm.id,
        channel: dm,
        text: 'welcome',
        content: 'welcome',
        recipients: [joined],
        tags: const [],
      );
      expect((await store.list(_scope)).single.draft.dmPartners, [
        human,
        joined,
      ]);

      final relay = _Relay();
      expect(
        await delivery(
          relay,
          profiles: {
            human: UserProfile(pubkey: human),
            joined: UserProfile(pubkey: joined),
          },
        ).drain(_scope, () => true),
        isFalse,
      );
      expect(
        relay.published.single.tags.where((tag) => tag.first == 'p').toList(),
        [
          ['p', joined],
        ],
      );
      expect(await store.list(_scope), isEmpty);
    },
  );

  /// Main's own delivery, as a build from main runs it after a rollback.
  MainBuildTextOutboxDelivery mainDelivery(_Relay relay) =>
      MainBuildTextOutboxDelivery(
        store: store,
        releaseDraft: (_) async => true,
        sender: SendMessage(
          signedEventRelay: SignedEventRelay(session: relay, nsec: _keys.nsec),
          // Mentions are checked against the DM's members.
          fetchMembers: (_) async => [
            for (final pubkey in [_keys.public, 'a' * 64])
              ChannelMember(
                pubkey: pubkey,
                role: 'member',
                joinedAt: DateTime(2026),
              ),
          ],
          readUserCache: () => const {},
          addLocalMessage: (_, _) {},
          completeLocalMessage: (_, _) {},
          removeLocalMessage: (_, _) {},
        ),
        showAccepted: (_, _) {},
      );

  /// Queues a 1:1 DM with an agent through the composer's path. With
  /// [resolvedByDm], the cached profile is plain and only the DM page's own
  /// identity lookup knows the partner is an agent.
  ///
  /// With [unknown], nothing about the partner is cached yet, so the queue
  /// tags it only as the missing-profile fallback.
  Future<String> queueAgentDm({
    bool resolvedByDm = false,
    bool unknown = false,
  }) async {
    final agent = 'a' * 64;
    final dm = Channel(
      id: 'channel',
      name: '',
      channelType: 'dm',
      visibility: 'private',
      description: '',
      createdBy: _keys.public,
      createdAt: DateTime(2026),
      memberCount: 2,
      participantPubkeys: [_keys.public, agent],
      isMember: true,
    );
    final container = ProviderContainer(
      overrides: [
        textOutboxScopeProvider.overrideWithValue(_scope),
        textOutboxStoreProvider.overrideWithValue(store),
        latestChannelMembersProvider(dm.id).overrideWithValue(null),
        userCacheProvider.overrideWith(
          () => _Cache({
            if (!unknown)
              agent: resolvedByDm
                  ? UserProfile(pubkey: agent, declaresAgent: false)
                  : UserProfile(pubkey: agent, ownerPubkey: _reference),
          }),
        ),
      ],
    );
    addTearDown(container.dispose);
    if (resolvedByDm) {
      container.read(resolvedAgentPubkeysProvider.notifier).add(agent);
    }
    await container.read(queueConversationTextProvider)(
      scope: _scope,
      id: 'send',
      channelId: dm.id,
      channel: dm,
      text: 'hello agent',
      content: 'hello agent',
      recipients: const [],
      tags: const [],
    );
    return agent;
  }

  test('a 1:1 agent DM queued on this build and drained by a build from main '
      'still wakes the agent', () async {
    final agent = await queueAgentDm();
    reopen();

    final relay = _Relay();
    expect(await mainDelivery(relay).drain(_scope, () => true), isFalse);
    expect(
      relay.published.single.tags.where((tag) => tag.first == 'p').toList(),
      [
        ['p', agent],
      ],
    );
    expect(await store.list(_scope), isEmpty);
  });

  test('a 1:1 agent DM signed on this build, interrupted before the relay '
      'stored it, is republished unchanged by a build from main', () async {
    final agent = await queueAgentDm();
    final relay = _Relay([RelayAckLostError()]);
    expect(await delivery(relay).drain(_scope, () => true), isTrue);
    final signed = relay.published.single;
    expect(signed.tags.where((tag) => tag.first == 'p').toList(), [
      ['p', agent],
    ]);
    expect(relay.stored, isEmpty);
    reopen();

    expect(await mainDelivery(relay).drain(_scope, () => true), isFalse);
    expect(relay.published.last.toJson(), signed.toJson());
    expect(relay.stored.single.id, signed.id);
    expect(await store.list(_scope), isEmpty);
  });

  test('a 1:1 agent known when queued keeps its tag when signed after a '
      'restart, before the directory loads, from a plain profile', () async {
    final agent = await queueAgentDm();
    reopen();

    // Restored without its owner or declaration, and no directory held.
    final relay = _Relay();
    expect(
      await delivery(
        relay,
        profiles: {agent: UserProfile(pubkey: agent, declaresAgent: false)},
      ).drain(_scope, () => true),
      isFalse,
    );
    expect(
      relay.published.single.tags.where((tag) => tag.first == 'p').toList(),
      [
        ['p', agent],
      ],
    );
  });

  test(
    'a 1:1 agent only the DM lookup resolved is tagged when the composer '
    'queues it, through a restart, from a plain profile with no directory',
    () async {
      final agent = await queueAgentDm(resolvedByDm: true);
      reopen();

      final relay = _Relay();
      expect(
        await delivery(
          relay,
          profiles: {agent: UserProfile(pubkey: agent, declaresAgent: false)},
        ).drain(_scope, () => true),
        isFalse,
      );
      expect(
        relay.published.single.tags.where((tag) => tag.first == 'p').toList(),
        [
          ['p', agent],
        ],
      );
    },
  );

  test(
    'a 1:1 partner tagged only because its profile was missing when '
    'queued is not tagged once it resolves as a person, after a restart',
    () async {
      final partner = await queueAgentDm(unknown: true);
      // A build from main still sends the fallback tag after a rollback.
      expect((await store.list(_scope)).single.draft.recipients, [partner]);
      reopen();

      final relay = _Relay();
      expect(
        await delivery(
          relay,
          profiles: {
            partner: UserProfile(pubkey: partner, declaresAgent: false),
          },
        ).drain(_scope, () => true),
        isFalse,
      );
      expect(
        relay.published.single.tags.where((tag) => tag.first == 'p'),
        isEmpty,
      );
    },
  );

  test('a queued DM with a known person, as in a muted DM, signs without '
      'tagging them', () async {
    final human = 'b' * 64;
    await store.enqueue(_scope, 'send', _draft('hi', dmPartners: [human]));
    final relay = _Relay();
    expect(
      await delivery(
        relay,
        profiles: {human: UserProfile(pubkey: human)},
      ).drain(_scope, () => true),
      isFalse,
    );
    expect(
      relay.published.single.tags.where((tag) => tag.first == 'p'),
      isEmpty,
    );
  });

  test('offline text survives restart, waits for the orphan sweep, and signs '
      'in compose order', () async {
    await store.enqueue(_scope, 'one', _draft('first'));
    await store.enqueue(_scope, 'one', _draft('duplicate tap'));
    await store.enqueue(_scope, 'two', _draft('second'));
    await store.enqueue(_otherSigner, 'orphan', _draft('removed signer'));
    await store.enqueue(_scope, 'three', _draft('third'));
    await store.enqueue(_scope, 'again', _draft('third'));
    reopen();
    final beforeConnect = await store.list(_scope);
    expect(beforeConnect.map((row) => row.id), [
      'one',
      'two',
      'three',
      'again',
    ]);
    expect(beforeConnect.every((row) => row.signedEvent == null), isTrue);
    expect(beforeConnect.first.draft.text, 'first');

    // Startup's sweep is still running when the relay connects.
    final sweep = Completer<void>();
    store.reconciled = sweep.future.then((_) => store.removeOrphans({_scope}));
    final relay = _Relay();
    relay.onPublish = (event) async {
      // The exact bytes are saved before they reach the wire.
      final saved = (await store.list(_scope)).first.signedEvent;
      expect(saved?.toJson(), event.toJson());
    };
    final accepted = <NostrEvent>[];
    final drained = delivery(
      relay,
      accepted: accepted,
    ).drain(_scope, () => true);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(relay.published, isEmpty);
    sweep.complete();

    expect(await drained, isFalse);
    expect(relay.published.map((event) => event.content), [
      'first',
      'second',
      'third',
      'third',
    ]);
    expect(relay.published.first.tags, [
      ['h', 'channel'],
      ['e', 'root', '', 'root'],
      ['e', 'parent', '', 'reply'],
      ['mention', _reference],
      ['client-id', 'one'],
      ['ms', matches(RegExp(r'^\d{1,3}$'))],
    ]);
    // The same text sent twice stays two messages, even signed in one second.
    expect(relay.published.last.tags.where((tag) => tag.first == 'client-id'), [
      ['client-id', 'again'],
    ]);
    expect(relay.stored.map((event) => event.id).toSet(), hasLength(4));
    expect(accepted.map((event) => event.id), [
      for (final event in relay.published) event.id,
    ]);
    expect(relay.queries, isEmpty);
    expect(await store.list(_scope), isEmpty);
    expect(await store.list(_otherSigner), isEmpty);
  });

  test('an unanswered send republishes its saved event without a lookup '
      'across restarts', () async {
    await store.enqueue(_scope, 'send', _draft('recoverable message'));
    final relay = _Relay([
      RelayAckLostError(),
      RelayAckTimeoutError('no answer'),
      RelayNotConnectedError(),
    ]);
    final accepted = <NostrEvent>[];

    for (var attempt = 0; attempt < 3; attempt++) {
      expect(await delivery(relay).drain(_scope, () => true), isTrue);
      final row = (await store.list(_scope)).single;
      expect(row.status, TextOutboxStatus.pending);
      expect(row.signedEvent?.toJson(), relay.published.first.toJson());
      reopen();
    }
    expect(
      await delivery(relay, accepted: accepted).drain(_scope, () => true),
      isFalse,
    );

    final first = relay.published.first.toJson();
    expect(relay.published.map((event) => event.toJson()), [
      first,
      first,
      first,
      first,
    ]);
    expect(relay.queries, isEmpty);
    expect(accepted.single.toJson(), first);
    expect(await store.list(_scope), isEmpty);
  });

  for (final relayHas in ['exact', 'forged copy', 'nothing']) {
    test('an expiry refusal asks a strong read: relay has $relayHas', () async {
      // Signed before a long outage.
      final draft = _draft('keep my message');
      await store.enqueue(
        _scope,
        'send',
        draft,
        possiblySent: _sign(draft, age: const Duration(hours: 1)),
      );
      final relay = _Relay([
        RelayAckLostError(),
        RelayEventRejectedException(_expired),
      ]);
      final accepted = <NostrEvent>[];

      expect(await delivery(relay).drain(_scope, () => true), isTrue);
      final first = relay.published.single;
      if (relayHas == 'exact') relay.stored.add(first);
      if (relayHas == 'forged copy') {
        relay.stored.add(
          NostrEvent(
            id: first.id,
            pubkey: first.pubkey,
            createdAt: first.createdAt,
            kind: first.kind,
            tags: first.tags,
            content: first.content,
            sig: '0' * 128,
          ),
        );
      }
      reopen();
      expect(
        await delivery(relay, accepted: accepted).drain(_scope, () => true),
        isFalse,
      );

      // Only the writer's copy decides: a replica may not have caught up.
      expect(relay.queries.single.map((filter) => filter.toJson()), [
        {
          'kinds': [EventKind.streamMessage],
          'limit': 1,
          'ids': [first.id],
          '#h': ['channel'],
          'since': first.createdAt,
          'until': first.createdAt,
          'consistency': 'strong',
        },
      ]);
      expect(relay.published.map((event) => event.id), [first.id, first.id]);
      if (relayHas == 'exact') {
        expect(accepted.single.id, first.id);
        expect(await store.list(_scope), isEmpty);
        return;
      }
      // A miss can't tell an undelivered send from a deleted one, so the
      // text waits for the user rather than being signed again.
      final unconfirmed = (await store.list(_scope)).single;
      expect(unconfirmed.status, TextOutboxStatus.unconfirmed);
      expect(unconfirmed.signedEvent, isNull);
      expect(unconfirmed.draft.text, 'keep my message');
      expect(
        await delivery(relay, accepted: accepted).drain(_scope, () => true),
        isFalse,
      );
      expect(relay.published, hasLength(2));

      // One Send again signs and delivers it.
      await store.retry(_scope, unconfirmed.id);
      expect(
        await delivery(relay, accepted: accepted).drain(_scope, () => true),
        isFalse,
      );
      expect(relay.published, hasLength(3));
      expect(relay.published.last.id, isNot(first.id));
      expect(accepted.single.id, relay.published.last.id);
      expect(await store.list(_scope), isEmpty);
    });
  }

  for (final (refusal, transient) in [
    ('blocked: archived', false),
    ('rate-limited: slow down', true),
  ]) {
    test('a refusal keeps the saved event: $refusal', () async {
      await store.enqueue(_scope, 'send', _draft('refused once'));
      final relay = _Relay([RelayEventRejectedException(refusal)]);
      final accepted = <NostrEvent>[];

      expect(await delivery(relay).drain(_scope, () => true), transient);
      final row = (await store.list(_scope)).single;
      expect(
        row.status,
        transient ? TextOutboxStatus.pending : TextOutboxStatus.failed,
      );
      expect(row.signedEvent?.toJson(), relay.published.single.toJson());
      if (!transient) await store.retry(_scope, row.id);

      expect(
        await delivery(relay, accepted: accepted).drain(_scope, () => true),
        isFalse,
      );
      expect(relay.published.map((event) => event.id).toSet(), {
        accepted.single.id,
      });
      expect(relay.queries, isEmpty);
      expect(await store.list(_scope), isEmpty);
    });
  }

  for (final cause in ['content changed', 'recipient left']) {
    for (final relayHas in ['stored', 'nothing']) {
      test('a saved send that no longer validates is looked up first: '
          '$cause, relay has $relayHas', () async {
        final draft = _draft(
          'hello',
          recipients: [if (cause == 'recipient left') 'c' * 64],
        );
        final saved = _sign(
          draft,
          content: cause == 'content changed' ? 'what was signed' : null,
        );
        await store.enqueue(_scope, 'saved', draft, possiblySent: saved);
        await store.enqueue(_scope, 'next', _draft('next in line'));
        final relay = _Relay();
        if (relayHas == 'stored') relay.stored.add(saved);
        final accepted = <NostrEvent>[];

        expect(
          await delivery(relay, accepted: accepted).drain(_scope, () => true),
          isFalse,
        );

        expect(relay.queries.single.single.ids, [saved.id]);
        // The saved event is never published again in its changed form, and
        // it never blocks the rows behind it.
        expect(relay.published.map((event) => event.content), ['next in line']);
        expect(accepted.map((event) => event.id), [
          if (relayHas == 'stored') saved.id,
          relay.published.single.id,
        ]);
        final remaining = await store.list(_scope);
        if (relayHas == 'stored') {
          expect(remaining, isEmpty);
        } else {
          // It may have been delivered and then deleted.
          expect(remaining.single.id, 'saved');
          expect(remaining.single.status, TextOutboxStatus.unconfirmed);
          expect(remaining.single.signedEvent, isNull);
        }
      });
    }
  }

  test(
    'the first socket fence can defer an ordered signature without losing the draft',
    () async {
      store.close();
      var failNext = false;
      var failures = 0;
      var duringCommit = false;
      var busy = false;
      store = TextOutboxStore(
        directory: () async {
          if (duringCommit) {
            busy = true;
            duringCommit = false;
            failNext = true;
          } else if (failNext) {
            failNext = false;
            failures++;
            throw FileSystemException('transient write');
          }
          return directory;
        },
      );
      await store.enqueue(_scope, 'ordered-socket', _draft('held at the gate'));
      final relay = _Relay();
      final gate = Completer<void>();
      relay.gate = gate.future;
      var available = true;
      var preparations = 0;
      final runner = delivery(
        relay,
        soloReady: (_) async => available,
        prepare: (_) async {
          preparations++;
        },
        idle: (_) => !busy,
      );
      final drained = runner.drain(_scope, () => true);
      await relay.atGate.future;
      available = false;
      expect((await store.list(_scope)).single.signedEvent, isNull);
      gate.complete();
      expect(await drained, isTrue);

      expect(relay.published, isEmpty);
      expect((await store.list(_scope)).single.signedEvent, isNull);
      available = true;
      relay.gate = null;
      final delayed = delivery(
        relay,
        soloReady: (_) async => available,
        prepare: (_) async {
          duringCommit = true;
        },
        idle: (_) => !busy,
      );
      expect(await delayed.drain(_scope, () => true), isTrue);
      expect(failures, 1);
      expect(relay.published, isEmpty);
      busy = false;
      expect(await runner.drain(_scope, () => true), isTrue);
      expect((await store.list(_scope)).single.signedEvent, isNull);
      expect(preparations, 1);
      expect(await runner.drain(_scope, () => true), isFalse);
      expect(preparations, 2);
      expect(relay.published.single.content, 'held at the gate');
    },
  );

  test(
    'closed Solo recovery applies Send precedence to the complete roster',
    () {
      final bo = 'a' * 64;
      final smith = 'b' * 64;
      final members = [
        MentionCandidate(pubkey: '1' * 64, displayName: 'Sam', isMember: true),
        MentionCandidate(pubkey: '2' * 64, displayName: 'Sam', isMember: true),
        MentionCandidate(
          pubkey: '3' * 64,
          displayName: 'Carol',
          isMember: true,
        ),
        MentionCandidate(pubkey: bo, displayName: 'Bo', isMember: true),
        MentionCandidate(
          pubkey: smith,
          displayName: 'Bo Smith',
          isMember: true,
        ),
      ];
      Set<String> resolve(String text, [List bindings = const []]) =>
          recoveredSoloRecipients((text, bindings, ['scout'], members));
      final picked = [
        {'start': 0, 'end': 3, 'pubkey': bo},
      ];
      expect(
        recoveredSoloRecipients((
          '@Bo ping',
          picked,
          ['scout'],
          members,
        ), bindingsOnly: true),
        {bo},
      );
      expect(
        () => recoveredSoloRecipients((
          '@Bo @Sam',
          picked,
          ['scout'],
          members,
        ), bindingsOnly: true),
        throwsFormatException,
      );
      expect(resolve('ask @Sam and @Bo'), {'scout', '1' * 64, '2' * 64, bo});
      expect(resolve('@Sam ping'), {'1' * 64, '2' * 64});
      expect(resolve('ask @Bo Smith [link](https://example.org)'), {
        'scout',
        smith,
      });
      expect(
        resolve('[ping @Bo Smith]\n\n[ping @Bo smith]: https://example.org'),
        contains(smith),
      );
      expect(
        resolve('@Bo ping', [
          {'start': 0, 'end': 3, 'pubkey': bo},
        ]),
        {bo},
      );
      expect(
        resolve('`@Bo` ping', [
          {'start': 1, 'end': 4, 'pubkey': bo},
        ]),
        {'scout'},
      );
    },
  );

  test('sign-out confirmed while a send waits on the rate limit stops it at '
      'the socket', () async {
    await store.enqueue(_scope, 'send', _draft('held at the gate'));
    final relay = _Relay();
    final gate = Completer<void>();
    relay.gate = gate.future;

    final drained = delivery(relay).drain(_scope, () => true);
    await relay.atGate.future;
    store.beginRemoval(_scope.communityId);
    gate.complete();

    expect(await drained, isTrue);
    expect(relay.published, isEmpty);
    expect((await store.list(_scope)).single.signedEvent, isNotNull);
    store.endRemoval(_scope.communityId);
  });

  test('a failed check before signing keeps unsigned text pending', () async {
    await store.enqueue(_scope, 'one', _draft('ownership was settled'));
    var available = false;
    final relay = _Relay();
    Future<void> prepare(TextOutboxMessage _) async {
      if (!available) throw RelayNotConnectedError();
    }

    expect(
      await delivery(relay, prepare: prepare).drain(_scope, () => true),
      isTrue,
    );
    final row = (await store.list(_scope)).single;
    expect(row.status, TextOutboxStatus.pending);
    expect(row.signedEvent, isNull);
    expect(relay.published, isEmpty);
    available = true;
    expect(
      await delivery(relay, prepare: prepare).drain(_scope, () => true),
      isFalse,
    );
    expect(await store.list(_scope), isEmpty);
  });

  test('delivery leaves timelines alone until the relay accepts', () async {
    await store.enqueue(_scope, 'open', _draft('to the open conversation'));
    await store.enqueue(
      _scope,
      'left',
      _draft('to a conversation the user left', channelId: 'left'),
    );
    await store.enqueue(
      _scope,
      'closed',
      _draft('to a closed conversation', channelId: 'closed'),
    );
    final relay = _Relay([RelayAckLostError(), RelayAckLostError()]);
    final open = _RecordingMessages('channel');
    final left = _RecordingMessages('left');
    final container = ProviderContainer(
      overrides: [
        relaySessionProvider.overrideWith(() => relay),
        relayConfigProvider.overrideWith(_Config.new),
        channelMessagesProvider('channel').overrideWith(() => open),
        channelMessagesProvider('left').overrideWith(() => left),
      ],
    );
    addTearDown(container.dispose);
    container.listen(channelMessagesProvider('channel'), (_, _) {});
    container
        .read(relaySessionProvider.notifier)
        .registerVisibleChannel('channel');
    // Opened earlier this session: still cached, nobody shows it.
    container.read(channelMessagesProvider('left'));
    expect(container.exists(channelMessagesProvider('left')), isTrue);
    final runner = TextOutboxDelivery(
      store: store,
      releaseDraft: (_) async => true,
      sender: container.read(outboxSendMessageProvider),
      showAccepted: (message, event) =>
          container.read(showOutboxAcceptedProvider)(
            channelId: message.draft.channelId,
            personal: message.draft.personal,
            event: event!,
          ),
    );

    // Each backoff retry leaves the Pending row as the only trace.
    expect(await runner.drain(_scope, () => true), isTrue);
    expect(await runner.drain(_scope, () => true), isTrue);
    expect(open.calls, isEmpty);
    expect(await runner.drain(_scope, () => true), isFalse);

    final delivered = relay.published.first.id;
    expect(open.calls, ['add $delivered', 'complete $delivered']);
    // Reading a cached chat would rebuild it and subscribe again; its live
    // subscription shows the send once the chat is open.
    expect(left.calls, isEmpty);
    expect(container.exists(channelMessagesProvider('closed')), isFalse);
    for (final channel in ['channel', 'left', 'closed']) {
      expect(
        container.exists(localMessageSendAnimationProvider(channel)),
        isFalse,
      );
    }
    expect(relay.published, hasLength(5));
    expect(await store.list(_scope), isEmpty);
  });

  test(
    'removal fences writes and startup drops orphaned signing scopes',
    () async {
      await store.enqueue(_scope, 'first', _draft('will be removed'));
      await store.enqueue(_otherSigner, 'wrong-signer', _draft('orphan'));
      await store.enqueue(_otherCommunity, 'other', _draft('keep'));
      await store.removeOrphans({_scope, _otherCommunity});
      expect(await store.list(_otherSigner), isEmpty);

      expect(await store.hasMessages(communityId: _scope.communityId), isTrue);
      store.beginRemoval(_scope.communityId);
      store.beginRemoval(_scope.communityId);
      store.endRemoval(_scope.communityId);
      expect(store.isRetiring(_scope.communityId), isTrue);
      await expectLater(
        store.enqueue(_scope, 'late', _draft('late')),
        throwsStateError,
      );
      await store.removeCommunity(_scope.communityId);
      store.endRemoval(_scope.communityId);
      expect(await store.list(_scope), isEmpty);
      expect((await store.list(_otherCommunity)).single.draft.text, 'keep');
    },
  );

  test('version 3 rows without DM partners read as before, and the format '
      'stays at version 3 so builds without the column still send', () async {
    await store.enqueue(_scope, 'one', _draft('saved before upgrading'));
    final path = p.join(directory.path, 'outbox.sqlite');
    final database = sqlite3.open(path);
    database
      ..execute('ALTER TABLE outbox DROP COLUMN dm_partners')
      ..execute('ALTER TABLE outbox DROP COLUMN mentions');
    database.userVersion = 3;
    database.close();

    final upgraded = (await store.list(_scope)).single;
    expect(upgraded.draft.text, 'saved before upgrading');
    expect(upgraded.draft.dmPartners, isNull);
    final reopened = sqlite3.open(path);
    expect(reopened.userVersion, 3);
    expect(
      reopened
          .select('PRAGMA table_info(outbox)')
          .map((column) => column['name']),
      containsAll(['dm_partners', 'mentions']),
    );
    reopened.close();
  });

  test('a version 4 database from an unreleased build of this branch opens, '
      'gains the typed-mentions column and returns to version 3', () async {
    await store.enqueue(
      _scope,
      'pending',
      _draft('queued on that build', dmPartners: ['b' * 64]),
    );
    final path = p.join(directory.path, 'outbox.sqlite');
    final database = sqlite3.open(path);
    database
      ..execute('ALTER TABLE outbox DROP COLUMN mentions')
      // A send that build had marked unconfirmed is left as it was.
      ..execute("UPDATE outbox SET status = 'unconfirmed'");
    database.userVersion = 4;
    database.close();

    final upgraded = (await store.list(_scope)).single;
    expect(upgraded.draft.text, 'queued on that build');
    expect(upgraded.draft.dmPartners, ['b' * 64]);
    final reopened = sqlite3.open(path);
    expect(reopened.userVersion, 3);
    expect(
      reopened
          .select('PRAGMA table_info(outbox)')
          .map((column) => column['name']),
      containsAll(['dm_partners', 'mentions']),
    );
    expect(
      reopened.select('SELECT status FROM outbox').single['status'],
      'unconfirmed',
    );
    reopened.close();
  });

  test('a database this build opened stays at version 3, so a build from '
      'main still queues and reads text in it', () async {
    await store.enqueue(
      _scope,
      'mine',
      _draft('queued by this build', dmPartners: ['b' * 64]),
    );
    final path = p.join(directory.path, 'outbox.sqlite');
    final database = sqlite3.open(path);
    // Main opens only version 3, and inserts and reads named columns.
    expect(database.userVersion, 3);
    database.execute(
      '''
      INSERT INTO outbox (
        id, community_id, pubkey, channel_id, parent_id, root_id, text,
        content, recipients, tags, solo_agent, personal, signed_event
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ''',
      [
        'main',
        _scope.communityId,
        _scope.pubkey,
        'channel',
        null,
        null,
        'queued by main',
        'queued by main',
        '[]',
        '[]',
        0,
        0,
        null,
      ],
    );
    expect(
      database
          .select('SELECT text FROM outbox ORDER BY rowid')
          .map((row) => row['text']),
      ['queued by this build', 'queued by main'],
    );
    database.close();

    final rows = await store.list(_scope);
    expect(rows.map((row) => row.draft.text), [
      'queued by this build',
      'queued by main',
    ]);
    expect(rows.last.draft.dmPartners, isNull);
  });

  for (final version in [1, 2]) {
    test('version $version rows keep their saved bytes as pending and '
        'republish them unchanged', () async {
      await store.enqueue(_scope, 'one', _draft('saved before upgrading'));
      // Earlier builds signed the row id and milliseconds after the tags.
      final original = _sign(
        _draft('saved before upgrading'),
        identity: [
          ['client-id', 'one'],
          ['ms', '417'],
        ],
      );
      await store.saveSignature(_scope, 'one', original);
      final path = p.join(directory.path, 'outbox.sqlite');
      final database = sqlite3.open(path);
      database
        ..execute('ALTER TABLE outbox DROP COLUMN dm_partners')
        ..execute('ALTER TABLE outbox DROP COLUMN mentions');
      database.execute(
        'ALTER TABLE outbox ADD COLUMN may_have_sent INTEGER NOT NULL '
        'DEFAULT 0',
      );
      database.execute(
        "UPDATE outbox SET status = 'unconfirmed', may_have_sent = 2",
      );
      database.userVersion = version;
      final signedBytes = database
          .select('SELECT signed_event FROM outbox')
          .single['signed_event'];
      database.close();

      final upgraded = (await store.list(_scope)).single;
      expect(upgraded.status, TextOutboxStatus.pending);
      expect(upgraded.signedEvent?.toJson(), original.toJson());
      final reopened = sqlite3.open(path);
      expect(reopened.userVersion, 3);
      expect(
        reopened
            .select('SELECT signed_event FROM outbox')
            .single['signed_event'],
        signedBytes,
      );
      reopened.close();

      final relay = _Relay();
      final accepted = <NostrEvent>[];
      expect(
        await delivery(relay, accepted: accepted).drain(_scope, () => true),
        isFalse,
      );
      expect(relay.published.single.toJson(), original.toJson());
      expect(relay.queries, isEmpty);
      expect(accepted.single.id, original.id);
      expect(await store.list(_scope), isEmpty);
    });
  }

  test('Solo agents the viewer did not type survive a restart, and a row '
      'saved with one agent still reads', () async {
    final draft = _draft('to the stack');
    await store.enqueue(_scope, 'stack', (
      channelId: draft.channelId,
      parentId: draft.parentId,
      rootId: draft.rootId,
      text: draft.text,
      content: draft.content,
      recipients: const ['a', 'b'],
      tags: draft.tags,
      personal: true,
      implicitSoloAgents: const ['a', 'b'],
      dmPartners: null,
      mentions: null,
    ));
    await store.enqueue(_scope, 'typed', _draft('typed only'));
    reopen();
    final byId = {
      for (final message in await store.list(_scope)) message.id: message,
    };
    expect(byId['stack']!.draft.implicitSoloAgents, ['a', 'b']);
    expect(byId['typed']!.draft.implicitSoloAgents, isEmpty);

    // Earlier releases stored the single header agent in the same column.
    final database = sqlite3.open(p.join(directory.path, 'outbox.sqlite'));
    database.execute("UPDATE outbox SET solo_agent = 'legacy' WHERE id = ?", [
      'stack',
    ]);
    database.close();
    reopen();
    final legacy = (await store.list(
      _scope,
    )).firstWhere((message) => message.id == 'stack');
    expect(legacy.draft.implicitSoloAgents, ['legacy']);
  });

  test('a newer schema retains the database and its original text', () async {
    await store.enqueue(_scope, 'first', _draft('keep this'));
    final database = sqlite3.open(p.join(directory.path, 'outbox.sqlite'));
    database.userVersion = 5;
    database.close();
    await expectLater(store.list(_scope), throwsStateError);

    final reopened = sqlite3.open(p.join(directory.path, 'outbox.sqlite'));
    expect(reopened.userVersion, 5);
    expect(
      reopened.select('SELECT text FROM outbox').single['text'],
      'keep this',
    );
    reopened.close();
  });
}

class _Config extends RelayConfigNotifier {
  @override
  RelayConfig build() =>
      RelayConfig(baseUrl: 'https://relay.example', nsec: _keys.nsec);
}

/// An open conversation's timeline, recording what delivery shows in it.
class _RecordingMessages extends ChannelMessagesNotifier {
  _RecordingMessages(super.channelId);

  final calls = <String>[];

  @override
  AsyncValue<List<NostrEvent>> build() => const AsyncData([]);

  @override
  void addLocalMessage(NostrEvent event) => calls.add('add ${event.id}');

  @override
  void completeLocalMessage(String eventId) => calls.add('complete $eventId');

  @override
  void removeLocalMessage(String eventId) => calls.add('remove $eventId');
}

class _Cache extends UserCacheNotifier {
  _Cache(this._profiles);

  @override
  Future<Set<String>> unverifiedQueueNames(List<String> keys) async =>
      keys.toSet();

  final Map<String, UserProfile> _profiles;

  @override
  Map<String, UserProfile> build() => _profiles;
}
