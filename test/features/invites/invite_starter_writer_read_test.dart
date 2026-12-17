import 'package:buzz/app.dart';
import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channel_management_provider.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/features/invites/invite_join_provider.dart';
import 'package:buzz/shared/community/community.dart';
import 'package:buzz/shared/community/community_provider.dart';
import 'package:buzz/shared/community/community_storage.dart';
import 'package:buzz/shared/deeplink/deep_link.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;

import '../../shared/community/community_storage_test.dart'
    show FakeSecureStorage;

const _origin = 'https://relay.example.com';
const _invite = InviteDeepLink(
  relayUrl: 'wss://relay.example.com',
  code: 'fixture',
);

// Another invitee has just created the public `general` starter. The create
// here is refused as a duplicate, and the directory and replica-served reads
// do not show the starter yet. Only the writer can.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late String starterId;
  late CommunityStorage storage;
  late _Relay relay;
  late _Directory directory;
  late InviteJoinNotifier notifier;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    starterId = desktopStarterChannelId(
      relayHttpOrigin: _origin,
      slug: 'general',
    );
    final keys = nostr.Keys.generate();
    storage = CommunityStorage(secure: FakeSecureStorage());
    final community = Community.create(
      name: 'Example',
      relayUrl: _origin,
      nsec: keys.nsec,
      starterSetupIncomplete: true,
    );
    await storage.save(community);
    await storage.saveActiveId(community.id);
    relay = _Relay(starterId, keys.public);
    directory = _Directory(starterId, relay.joined);
    final container = ProviderContainer(
      overrides: [
        communityStorageProvider.overrideWithValue(storage),
        inviteJoinRecoveryProvider.overrideWith(
          (ref) =>
              (scope) => buildMobileInviteJoinRecovery(ref, scope),
        ),
        currentPubkeyProvider.overrideWithValue(keys.public),
        relayConfigProvider.overrideWith(() => _Config(keys.nsec)),
        relaySessionProvider.overrideWith(() => relay),
        channelsProvider.overrideWith(() => directory),
      ],
    );
    addTearDown(container.dispose);
    notifier = container.read(inviteJoinProvider.notifier);
    await notifier.prepare(_invite);
    expect(
      container.read(inviteJoinProvider).status,
      InviteJoinStatus.claiming,
    );
  });

  Future<bool> setupIncomplete() async =>
      (await storage.loadAll()).single.starterSetupIncomplete;

  test('a starter the writer can read stays recoverable', () async {
    relay.writerHasStarter = true;

    await notifier.startStarterSetupRecovery();

    expect(await setupIncomplete(), isTrue);
    expect(relay.joined, isEmpty);
    expect(relay.writerReads, 1);

    directory.starterListed = true;
    await notifier.prepare(_invite);
    await notifier.startStarterSetupRecovery();

    expect(relay.joined, [starterId]);
    expect(await setupIncomplete(), isFalse);
  });

  test('a starter the writer cannot read is skipped', () async {
    await notifier.startStarterSetupRecovery();

    expect(relay.writerReads, 1);
    expect(relay.joined, isEmpty);
    expect(await setupIncomplete(), isFalse);
  });
}

class _Config extends RelayConfigNotifier {
  _Config(this.nsec);
  final String nsec;
  @override
  RelayConfig build() => RelayConfig(baseUrl: _origin, nsec: nsec);
}

class _Directory extends ChannelsNotifier {
  _Directory(this.starterId, this.joined);
  final String starterId;
  final List<String> joined;
  bool starterListed = false;

  @override
  Future<List<Channel>> build() async => [];

  @override
  Future<List<Channel>> fetchFresh({
    bool fetchDirectory = false,
    bool fetchLastMessage = true,
  }) async => [
    _channel('welcome', 'welcome-everyone', isMember: true),
    if (starterListed)
      _channel(starterId, 'general', isMember: joined.contains(starterId)),
  ];

  Channel _channel(String id, String name, {required bool isMember}) => Channel(
    id: id,
    name: name,
    channelType: 'stream',
    visibility: 'open',
    description: '',
    createdBy: 'creator',
    createdAt: DateTime.utc(2026),
    memberCount: 1,
    isMember: isMember,
  );
}

class _Relay extends RelaySessionNotifier {
  _Relay(this.starterId, this.me);
  final String starterId;
  final String me;
  final joined = <String>[];
  bool writerHasStarter = false;
  int writerReads = 0;

  @override
  SessionState build() => const SessionState(status: SessionStatus.connected);

  @override
  Future<NostrEvent> publish(
    NostrEvent event, {
    Duration timeout = const Duration(seconds: 8),
    Future<bool> Function()? mayPublish,
  }) async {
    expect(event.getTagValue('h'), starterId);
    if (event.kind == 9007) {
      throw const RelayEventRejectedException(
        'duplicate: channel already exists',
      );
    }
    expect(event.kind, 9021);
    joined.add(starterId);
    return event;
  }

  // A replica that has not caught up with the create.
  @override
  Future<List<NostrEvent>> fetchHistory(
    NostrFilter filter, {
    Duration timeout = const Duration(seconds: 8),
  }) async => [];

  @override
  Future<List<NostrEvent>> queryRelay(
    List<NostrFilter> filters, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final filter = filters.single;
    expect(filter.extensions, {'consistency': 'strong'});
    expect(filter.tags['#d'], [starterId]);
    if (filter.kinds case [39000]) {
      writerReads++;
      return [
        if (writerHasStarter)
          _event(39000, [
            ['d', starterId],
            ['name', 'general'],
            ['t', 'stream'],
            ['public'],
          ]),
      ];
    }
    // The join confirmation reads the channel's lists by `d`; the newest
    // must name the joiner.
    expect(filter.kinds, [39002]);
    return [
      _event(39002, [
        ['d', starterId],
        if (joined.contains(starterId)) ['p', me],
      ]),
    ];
  }

  NostrEvent _event(int kind, List<List<String>> tags) => NostrEvent(
    id: '$kind',
    pubkey: 'relay',
    createdAt: 1,
    kind: kind,
    tags: tags,
    content: '',
    sig: '',
  );
}
