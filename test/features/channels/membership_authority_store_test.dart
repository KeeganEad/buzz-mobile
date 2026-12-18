import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/membership_authority_store.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

void main() {
  MembershipAuthorityCopy copy(String? authority, int at, String id) =>
      (authority: authority, revision: (createdAt: at, id: id));

  test('keeps the newest copy per channel and tells only its listeners', () {
    final store = MembershipAuthorityStore();
    final heard = <String>[];
    store.listen('one', () => heard.add('one'));
    final stopTwo = store.listen('two', () => heard.add('two'));

    // (copy, held afterwards): a removal is kept; an older copy, a copy
    // without a revision and a higher id at the same time are not.
    final steps = [
      (copy('a' * 64, 100, '5' * 64), 'a' * 64),
      (copy(null, 200, '5' * 64), null),
      (copy('b' * 64, 150, '1' * 64), null),
      ((authority: 'b' * 64, revision: null), null),
      (copy('b' * 64, 200, '9' * 64), null),
      (copy('c' * 64, 200, '1' * 64), 'c' * 64),
    ];
    for (final (next, held) in steps) {
      store.accept('one', next);
      expect(store['one']?.authority, held);
    }
    expect(heard, ['one', 'one', 'one']);

    stopTwo();
    store.accept('two', copy('a' * 64, 100, '1' * 64));
    expect(heard, hasLength(3));
    expect(store['two']?.authority, 'a' * 64);
  });

  test('a row for an unopened channel, a DM or a Solo chat is not kept', () {
    final store = MembershipAuthorityStore();
    Channel channel(
      String id, {
      String type = 'stream',
      bool removed = false,
      List<String>? labels,
    }) => Channel(
      id: id,
      authorityScope: store.scope,
      name: id,
      channelType: type,
      labels: labels ?? const [],
      visibility: 'open',
      description: '',
      createdBy: 'c' * 64,
      createdAt: DateTime(2026),
      memberCount: 1,
      isMember: true,
      membershipAuthority: removed ? null : 'a' * 64,
      metadataRevision: (createdAt: removed ? 200 : 100, id: '1' * 64),
    );

    store.acceptChannel(channel('one'), onlyTracked: true);

    store.acceptChannel(channel('dm', type: 'dm'));
    store.acceptChannel(channel('solo', labels: const ['buzz.solo']));
    for (final id in ['one', 'dm', 'solo']) {
      expect(store.tracks(id), isFalse, reason: id);
    }

    store.acceptChannel(
      Channel.fromJson(
        channel('restored').toJson(),
        authorityScope: store.scope,
      ),
    );
    expect(store['restored'], isNull);
    store.acceptChannel(channel('restored', removed: true), onlyTracked: true);
    expect(store['restored'], copy(null, 200, '1' * 64));
    store.acceptChannel(channel('one'));
    store.acceptChannel(channel('one', removed: true), onlyTracked: true);
    expect(store['one'], copy(null, 200, '1' * 64));
  });

  test('starts empty for another relay or signing identity', () {
    final container = ProviderContainer(
      overrides: [
        relayConfigProvider.overrideWith(_RelayConfig.new),
        myPubkeyProvider.overrideWith((ref) => ref.watch(_signer)),
      ],
    );
    addTearDown(container.dispose);
    MembershipAuthorityStore store() =>
        container.read(membershipAuthorityStoreProvider);
    store().accept('one', copy('a' * 64, 100, '1' * 64));
    expect(store()['one'], isNotNull);

    container.read(_signer.notifier).switchTo('f' * 64);
    expect(store()['one'], isNull);
    store().accept('one', copy('a' * 64, 100, '1' * 64));

    container
        .read(relayConfigProvider.notifier)
        .update(baseUrl: 'https://other.example');
    expect(store()['one'], isNull);
  });
}

final _signer = NotifierProvider<_Signer, String?>(_Signer.new);

class _Signer extends Notifier<String?> {
  @override
  String? build() => 'e' * 64;

  void switchTo(String pubkey) => state = pubkey;
}

class _RelayConfig extends RelayConfigNotifier {
  @override
  RelayConfig build() => const RelayConfig(baseUrl: 'https://relay.example');

  @override
  void update({required String baseUrl, String? nsec}) {
    state = RelayConfig(baseUrl: baseUrl, nsec: nsec);
  }
}
