import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channel_mutes/channel_mutes_provider.dart';
import 'package:buzz/features/channels/channel_mutes/channel_mutes_storage.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/features/channels/unread_badge/observed_unread_event.dart';
import 'package:buzz/shared/read_state/read_state_provider.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_carryover.dart';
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
  _Channels(this.channels, this.events);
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

  @override
  Map<String, Map<String, ObservedUnreadEvent>>
  get observedUnreadEventsByChannel => {
    for (final MapEntry(:key, :value) in events.entries)
      key: {for (final event in value) event.id: event},
  };
}

class _Reads extends ReadStateNotifier {
  _Reads(this.contexts);
  final Map<String, int> contexts;

  @override
  ReadStateState build() => ReadStateState(
    isReady: true,
    pubkey: 'reader',
    contexts: contexts,
    version: 1,
  );
}

class _Mutes extends ChannelMutesNotifier {
  _Mutes(this.ready, this.muted);
  final bool ready;
  final Set<String> muted;

  @override
  ChannelMutesState build() => ChannelMutesState(
    isReady: ready,
    store: ChannelMuteStore(
      channels: {
        for (final id in muted) id: ChannelMuteEntry(muted: true, updatedAt: 1),
      },
    ),
  );
}

ProviderContainer _container({
  required List<Channel> channels,
  Map<String, List<ObservedUnreadEvent>> events = const {},
  Map<String, int> contexts = const {},
  bool mutesReady = true,
  Set<String> muted = const {},
  bool historyIncomplete = false,
}) {
  final container = ProviderContainer(
    overrides: [
      channelsProvider.overrideWith(() => _Channels(channels, events)),
      readStateProvider.overrideWith(() => _Reads(contexts)),
      channelMutesProvider.overrideWith(() => _Mutes(mutesReady, muted)),
      unreadHistoryIncompleteProvider.overrideWithValue(historyIncomplete),
    ],
  );
  addTearDown(container.dispose);
  return container;
}

Future<CarryoverSource> _source(ProviderContainer container) async {
  await container.read(channelsProvider.future);
  return container.read(buzzV1CarrySourceProvider);
}

void main() {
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
    expect(general.rowUnread, isTrue);
    expect(general.attention, isTrue);
    expect(general.dm, isFalse);
    expect(general.forced, isFalse);
    expect(general.unreadThreads, {'root': 1});

    final quiet = channels['quiet']!;
    expect(quiet.rowUnread, isFalse);
    expect(quiet.attention, isFalse);
    expect(quiet.unreadThreads, isEmpty);

    final dm = channels['dm1']!;
    expect(dm.dm, isTrue);
    expect(dm.rowUnread, isTrue);
  });

  test('a reply read past its mark is not an unread thread', () async {
    final container = _container(
      channels: [_channel('general')],
      events: {
        'general': [_event('reply', 40, root: 'root', mention: true)],
      },
      contexts: {'general': 10, 'thread:root': 45},
    );
    final general = (await _source(container)).inputs().channels.single;
    expect(general.unreadThreads, isEmpty);
  });

  test('mutes are unknown until they load, then the muted set', () async {
    final loading = _container(channels: const [], mutesReady: false);
    expect((await _source(loading)).muted(), isNull);

    final ready = _container(channels: const [], muted: {'news'});
    expect((await _source(ready)).muted(), {'news'});
  });

  test('evidence waits for complete history', () async {
    final incomplete = _container(channels: const [], historyIncomplete: true);
    expect((await _source(incomplete)).evidenceReady, isFalse);
  });
}
