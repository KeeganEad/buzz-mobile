import 'dart:async';

import 'package:fake_async/fake_async.dart';

import 'package:buzz/shared/relay/relay.dart' show myPubkeyProvider;
import 'package:buzz/shared/theme/theme_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:buzz/shared/relay/buzz_v1/activity_api.dart';
import 'package:buzz/features/activity/activity_provider.dart';
import 'package:buzz/features/activity/inbox_item.dart';
import 'package:buzz/features/activity/inbox_local_state_provider.dart';
import 'package:buzz/shared/activity/feed_item.dart';
import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channel_mutes/channel_mutes_provider.dart';
import 'package:buzz/features/channels/channel_mutes/channel_mutes_storage.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/shared/read_state/observed_unread_event.dart';
import 'package:buzz/shared/read_state/read_state_provider.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_carryover.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_thread_carry.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_provider.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

Channel _channel(
  String id, {
  String type = 'stream',
  bool member = true,
  bool archived = false,
}) => Channel(
  id: id,
  name: id,
  channelType: type,
  visibility: 'open',
  description: '',
  createdBy: 'owner',
  createdAt: DateTime(2026),
  memberCount: 2,
  isMember: member,
  archivedAt: archived ? DateTime(2026) : null,
);

ObservedUnreadEvent _event(
  String id,
  int at, {
  String type = 'stream',
  String? root,
  bool mention = false,
}) => makeObservedUnreadEvent(
  id: id,
  createdAt: at,
  rootId: root,
  highPriority: mention,
  channelType: type,
  isThreadedReply: root != null,
);

class _Channels extends ChannelsNotifier {
  _Channels(this.channels, this.events, this.hiddenDmIds);
  @override
  final Set<String> hiddenDmIds;
  final List<Channel> channels;
  final Map<String, List<ObservedUnreadEvent>> events;

  @override
  List<Channel> build() => channels;

  @override
  Map<String, int> get latestObservedByChannel => {
    for (final MapEntry(:key, :value) in events.entries)
      key: value
          .map((event) => event.createdAt)
          .reduce((a, b) => a > b ? a : b),
  };

  /// How often the unread events were walked.
  int walks = 0;

  @override
  Map<String, Map<String, ObservedUnreadEvent>>
  get observedUnreadEventsByChannel {
    walks++;
    return {
      for (final MapEntry(:key, :value) in events.entries)
        key: {for (final event in value) event.id: event},
    };
  }
}

class _Reads extends ReadStateNotifier {
  _Reads(this.contexts, this.overrides);
  final Map<String, int> contexts;
  final Set<String> overrides;

  @override
  Set<String> get activeChannelOverrides => overrides;

  @override
  ReadStateState build() => ReadStateState(
    isReady: true,
    pubkey: 'reader',
    contexts: contexts,
    version: 1,
  );
}

class _Mutes extends ChannelMutesNotifier {
  _Mutes(this.ready, this.muted, this.loaded);
  final bool loaded;
  final bool ready;
  final Set<String> muted;

  @override
  ChannelMutesState build() => ChannelMutesState(
    isReady: ready,
    relayLoaded: loaded,
    store: ChannelMuteStore(
      channels: {
        for (final id in muted) id: ChannelMuteEntry(muted: true, updatedAt: 1),
      },
    ),
  );
}

class _Local extends InboxLocalStateNotifier {
  @override
  InboxLocalState build() => const InboxLocalState.empty();
}

class _PartialFeed extends ActivityNotifier {
  @override
  Future<HomeFeedResponse> build() async => HomeFeedResponse(
    mentions: const [],
    needsAction: const [],
    activity: const [],
    agentActivity: const [],
    complete: false,
  );
}

ProviderContainer _container({
  required List<Channel> channels,
  List<FeedItem> feed = const [],
  Set<String> hidden = const {},
  Map<String, List<ObservedUnreadEvent>> events = const {},
  Map<String, int> contexts = const {},
  Set<String> overrides = const {},
  SharedPreferences? prefs,
  bool mutesReady = true,
  bool loaded = true,
  Set<String> muted = const {},
}) {
  final container = ProviderContainer(
    overrides: [
      activityProvider.overrideWith(_PartialFeed.new),
      if (prefs == null) inboxLocalStateProvider.overrideWith(_Local.new),
      if (prefs != null) ...[
        savedPrefsProvider.overrideWithValue(prefs),
        myPubkeyProvider.overrideWithValue('reader'),
      ],
      inboxItemsProvider.overrideWithValue(
        buildInboxItems(feed, isDmChannel: hidden.contains),
      ),
      channelsProvider.overrideWith(() => _Channels(channels, events, hidden)),
      readStateProvider.overrideWith(() => _Reads(contexts, overrides)),
      channelMutesProvider.overrideWith(
        () => _Mutes(mutesReady, muted, loaded),
      ),
    ],
  );
  addTearDown(container.dispose);
  return container;
}

Future<CarryoverSource> _source(ProviderContainer container) async {
  await container.read(channelsProvider.future);
  return container.read(buzzV1CarrySourceProvider);
}

FeedItem _reply(String id, String root, {bool broadcast = false}) => FeedItem(
  id: id,
  kind: 9,
  pubkey: 'sender',
  content: 'reply',
  createdAt: 10,
  channelId: 'general',
  channelName: 'general',
  category: 'mention',
  tags: [
    if (broadcast) ...[
      ['broadcast', '1'],
      ['e', root, '', 'root'],
    ],
    ['e', broadcast ? 'b' * 64 : root, '', 'reply'],
  ],
);

void main() {
  test('replacement reads share a deadline and reset retires its wake', () {
    fakeAsync((clock) {
      final gate = Completer<HomeFeedResponse>();
      var attempts = 0;
      final c = ProviderContainer(
        overrides: [
          activityProvider.overrideWithBuild((ref, notifier) {
            if (attempts++ > 0) return gate.future;
            return HomeFeedResponse(
              mentions: [],
              needsAction: [],
              activity: [],
              agentActivity: [],
              complete: false,
            );
          }),
        ],
      );
      final wait = CarryInboxWait();
      var wakes = 0;
      final ready = Provider((ref) => wait.ready(ref, () => wakes++));
      bool check() {
        c.invalidate(ready);
        return c.read(ready);
      }

      c.listen(activityProvider, (_, _) {});
      clock.flushMicrotasks();
      expect(check(), isTrue);
      c.invalidate(activityProvider);
      expect(check(), isFalse);
      clock.elapse(const Duration(seconds: 7));
      c.invalidate(activityProvider);
      expect(check(), isFalse);
      expect(wakes, 0);
      clock.elapse(const Duration(seconds: 1));
      expect(wakes, 1);
      expect(check(), isTrue);
      expect(c.read(activityProvider).isLoading, isTrue);
      wait.reset();
      expect(check(), isFalse);
      wait.reset();
      clock.elapse(const Duration(seconds: 9));
      gate.complete(
        HomeFeedResponse(
          mentions: [],
          needsAction: [],
          activity: [],
          agentActivity: [],
        ),
      );
      clock.elapse(Duration.zero);
      expect(wakes, 1);
      c.dispose();
    });
  });

  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'broadcast replies carry their thread independently of the channel',
    () async {
      final root = 'a' * 64;
      final row = ActivityRow(
        kind: ActivityRowKind.thread,
        id: root,
        rootId: root,
        channelId: 'general',
        at: 10,
        unread: false,
        muted: false,
      );
      Future<List<String?>> carried(Map<String, int> markers) async {
        final c = _container(
          channels: [_channel('general')],
          contexts: markers,
          feed: [_reply('reply', root, broadcast: true)],
        );
        await c.read(activityProvider.future);
        final source = await _source(c);
        return [
          for (final intent in carryIntents(source.inputs(), {}, {
            row.key: row,
          }))
            intent.rootId,
        ];
      }

      expect(await carried({'thread:$root': 5}), [root]);
      expect(await carried({'general': 5}), [root]);
      expect(await carried({}), isEmpty);
      for (final key in [
        'general',
        'msg:reply',
        'thread:$root',
        'thread-activity:$root',
      ]) {
        expect(await carried({'general': 5, key: 10}), isEmpty, reason: key);
      }
    },
  );

  test(
    'device-wide overrides stay local across an unrelated account save',
    () async {
      SharedPreferences.setMockInitialValues({
        'activity_inbox_local_state_v1': '{"unread":["shared"]}',
      });
      final prefs = await SharedPreferences.getInstance();
      final c = _container(
        channels: [],
        hidden: {'general'},
        prefs: prefs,
        feed: [_reply('shared', 'a' * 64)],
      );
      final source = await _source(c);
      await c.read(activityProvider.future);
      const row = ActivityRow(
        kind: ActivityRowKind.dm,
        id: 'general',
        channelId: 'general',
        at: 10,
        unread: false,
        muted: false,
      );
      List<String> carried() => [
        for (final intent in carryIntents(source.inputs(), {}, {row.key: row}))
          intent.channelId,
      ];
      expect(c.read(inboxLocalStateProvider).unreadIds, contains('shared'));
      expect(carried(), isEmpty);
      expect(source.storesNothing, isTrue);
      c.read(inboxLocalStateProvider.notifier).markDone('other');
      c.invalidate(inboxLocalStateProvider);
      expect(c.read(inboxLocalStateProvider).unreadIds, contains('shared'));
      expect(carried(), isEmpty);
      expect(source.storesNothing, isTrue);
      c.read(inboxLocalStateProvider.notifier).markUnread([
        'shared',
      ], baseline: 10);
      c.invalidate(inboxLocalStateProvider);
      expect(carried(), ['general']);
      expect(source.storesNothing, isFalse);
    },
  );

  test(
    'cold Activity completion wakes carryover with an inbox-only reply',
    () async {
      final root = 'a' * 64;
      final container = _container(
        channels: [_channel('general')],
        contexts: {'thread:$root': 5},
        feed: [_reply('reply', root)],
      );
      final source = await _source(container);
      final recovered = Completer<void>();
      final wait = CarryInboxWait();
      addTearDown(wait.reset);
      final ready = Provider((ref) => wait.ready(ref, recovered.complete));
      container.read(activityProvider);
      expect(container.read(ready), isFalse);
      await recovered.future;
      container.invalidate(ready);
      expect(container.read(ready), isTrue);
      expect(source.inputs().channels.single.unreadThreads, {root});
    },
  );

  test(
    'a reopened muted conversation carries without a saved marker',
    () async {
      final container = _container(
        channels: [_channel('general')],
        feed: [_reply('mention', 'a' * 64)],
      );
      container
          .read(inboxLocalStateProvider.notifier)
          .markUnread(['mention'], baseline: 0, scope: 'general');
      final source = await _source(container);
      const row = ActivityRow(
        kind: ActivityRowKind.channel,
        id: 'general',
        channelId: 'general',
        at: 10,
        unread: false,
        muted: true,
      );
      final intents = carryIntents(
        source.inputs(),
        {'general'},
        {activityRowKey(row.kind, row.id): row},
      );
      expect(intents.single.channelId, 'general');
      expect(intents.single.rootId, isNull);
    },
  );

  test(
    'a hidden DM carries an unread top-level mention with a saved marker',
    () async {
      const row = ActivityRow(
        kind: ActivityRowKind.dm,
        id: 'general',
        channelId: 'general',
        at: 10,
        unread: false,
        muted: false,
      );
      Future<List<String>> carried(Map<String, int> contexts) async {
        final container = _container(
          channels: [],
          hidden: {'general'},
          contexts: contexts,
          feed: [
            const FeedItem(
              id: 'mention',
              kind: 9,
              pubkey: 'sender',
              content: 'hello',
              createdAt: 10,
              channelId: 'general',
              channelName: '',
              category: 'mention',
              tags: [
                ['p', 'me'],
              ],
            ),
          ],
        );
        final source = await _source(container);
        await container.read(activityProvider.future);
        final intents = carryIntents(source.inputs(), {}, {
          activityRowKey(row.kind, row.id): row,
        });
        return [
          for (final intent in intents)
            if (intent.rootId == null) intent.channelId,
        ];
      }

      expect(await carried({'general': 5}), ['general']);
      expect(await carried({'general': 5, 'msg:mention': 10}), isEmpty);
      expect(await carried({}), isEmpty);
    },
  );

  test('partial Activity still carries unrelated unreads and a reopened '
      'mention in a hidden DM', () async {
    final container = _container(
      channels: [_channel('news')],
      hidden: {'general'},
      contexts: {'news': 5, 'general': 10},
      events: {
        'news': [_event('post', 20)],
      },
      feed: [_reply('mention', 'a' * 64)],
    );
    final source = await _source(container);
    final wait = CarryInboxWait();
    addTearDown(wait.reset);
    final ready = Provider((ref) => wait.ready(ref, null));
    await container.read(activityProvider.future);
    expect(container.read(ready), isTrue);
    container
        .read(inboxLocalStateProvider.notifier)
        .markUnread(['mention'], baseline: 10, scope: 'general');
    container.invalidate(ready);
    expect(container.read(ready), isTrue);
    final channels = source.inputs().channels;
    expect(channels.singleWhere((c) => c.id == 'news').rowUnread, isTrue);
    expect(channels.singleWhere((c) => c.id == 'general').reopened, isTrue);
  });

  test('Activity overrides reopen a listed group until a newer raw read, '
      'even without a channel marker', () async {
    final root = 'a' * 64;
    final stale = 'b' * 64;
    final container = _container(
      channels: [_channel('general')],
      feed: [
        _reply('saved', root),
        _reply('older', stale),
        _reply('newer', stale),
      ],
      contexts: {'thread:$root': 10, 'thread:$stale': 10, 'msg:newer': 11},
      events: {
        'general': [
          _event('missing', 20, root: 'other'),
          _event('read', 10, root: stale),
        ],
      },
    );
    final local = container.read(inboxLocalStateProvider.notifier);
    local.markUnread(['saved'], baseline: 10, scope: 'thread:$root');
    local.markUnread(['older'], baseline: 10, scope: 'thread:$stale');
    final source = await _source(container);
    expect(source.inputs().channels.single.unreadThreads, {root});
    final empty = _container(
      channels: [_channel('general')],
      feed: [_reply('saved', root)],
    );
    empty.read(inboxLocalStateProvider.notifier).markUnread([
      'saved',
    ], baseline: 0);
    final legacy = await _source(empty);
    expect(legacy.storesNothing, isFalse);
    expect(legacy.inputs().channels.single.unreadThreads, {root});
  });

  test('the device source carries the member channels the list shows, as '
      'the list highlights them', () async {
    final container = _container(
      channels: [
        _channel('general'),
        _channel('quiet'),
        _channel('dm1', type: 'dm'),
        _channel('left', member: false),
        _channel('old', archived: true),
      ],
      events: {
        'general': [
          _event('plain', 20),
          _event('top', 30, mention: true),
          _event('reply', 40, root: 'root', mention: true),
        ],
        'quiet': [_event('seen', 20)],
        'dm1': [_event('hello', 50, type: 'dm')],
        'left': [_event('away', 60, mention: true)],
        'old': [_event('gone', 60, mention: true)],
      },
      contexts: {'general': 10, 'quiet': 25, 'dm1': 10},
    );
    final inputs = (await _source(container)).inputs();
    final channels = {
      for (final channel in inputs.channels) channel.id: channel,
    };

    expect(channels.keys, unorderedEquals(['general', 'quiet', 'dm1']));
    expect(inputs.contexts, {'general': 10, 'quiet': 25, 'dm1': 10});
    expect(inputs.overridden, isEmpty);

    final general = channels['general']!;
    expect(general.unreadThreads, {'root'});
    expect(general.rowUnread, isTrue);
    expect(general.attention, isTrue);
    expect(general.dm, isFalse);
    expect(general.forced, isFalse);

    final quiet = channels['quiet']!;
    expect(quiet.rowUnread, isFalse);
    expect(quiet.attention, isFalse);

    final dm = channels['dm1']!;
    expect(dm.dm, isTrue);
    expect(dm.rowUnread, isTrue);
  });

  test('whether NIP-RS stores anything is read from NIP-RS alone, without '
      'walking the unread events', () async {
    final events = {
      'general': [_event('plain', 20, mention: true)],
    };
    final empty = _container(channels: [_channel('general')], events: events);
    final emptySource = await _source(empty);
    final emptyChannels = empty.read(channelsProvider.notifier) as _Channels;
    expect(emptySource.storesNothing, isTrue);
    expect(emptyChannels.walks, 0);

    final stored = _container(
      channels: [_channel('general')],
      events: events,
      contexts: {'general': 10},
    );
    final storedSource = await _source(stored);
    final storedChannels = stored.read(channelsProvider.notifier) as _Channels;
    expect(storedSource.storesNothing, isFalse);
    expect(storedChannels.walks, 0);
    // The full read does walk them, which is why it is read once.
    storedSource.inputs();
    expect(storedChannels.walks, greaterThan(0));

    // A synced unread with no read position is stored state too.
    final overridden = _container(
      channels: [_channel('general')],
      overrides: {'general'},
    );
    expect((await _source(overridden)).storesNothing, isFalse);
  });

  test('mutes are unknown until they load, then the muted set', () async {
    final loading = _container(channels: const [], mutesReady: false);
    expect((await _source(loading)).muted(), isNull);

    final cached = _container(
      channels: const [],
      muted: {'news'},
      loaded: false,
    );
    expect((await _source(cached)).muted(), isNull);

    final ready = _container(channels: const [], muted: {'news'});
    expect((await _source(ready)).muted(), {'news'});
  });
}
