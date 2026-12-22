import 'package:buzz/features/channels/channel_management_provider.dart';
import 'package:buzz/features/channels/membership_authority_store.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

const _channelA = '11111111-1111-4111-8111-111111111111';
const _channelB = '22222222-2222-4222-8222-222222222222';

/// Answers every history read with [answer], whatever it asked for.
class _AnsweringSession extends RelaySessionNotifier {
  List<NostrEvent> answer = const [];

  @override
  SessionState build() =>
      const SessionState(status: SessionStatus.disconnected);

  @override
  Future<List<NostrEvent>> fetchHistory(
    NostrFilter filter, {
    Duration timeout = const Duration(seconds: 8),
  }) async => answer;
}

NostrEvent _meta(String channelId, int at, {String? manager}) => NostrEvent(
  id: '$channelId-$at',
  pubkey: 'relay',
  createdAt: at,
  kind: 39000,
  tags: [
    ['d', channelId],
    ['name', channelId],
    if (manager != null) ['membership_authority', manager],
  ],
  content: '',
  sig: '',
);

void main() {
  test("another channel's metadata in the answer is neither shown nor kept "
      "as this channel's manager", () async {
    final session = _AnsweringSession();
    final container = ProviderContainer(
      overrides: [relaySessionProvider.overrideWith(() => session)],
    );
    addTearDown(container.dispose);
    final store = container.read(membershipAuthorityStoreProvider);
    final details = channelDetailsProvider((store, _channelA));
    final listening = container.listen(details, (_, _) {});
    addTearDown(listening.close);
    store.accept(_channelA, (
      authority: 'a' * 64,
      revision: (createdAt: 100, id: '$_channelA-100'),
    ));

    // A's read is answered with B's newer metadata, naming B's manager.
    session.answer = [_meta(_channelB, 300, manager: 'b' * 64)];
    await expectLater(container.read(details.future), throwsStateError);
    expect(store[_channelA]?.authority, 'a' * 64);
    expect(store[_channelA]?.revision?.createdAt, 100);

    // A's own removal at 200 then counts, and settings drops the manager.
    session.answer = [_meta(_channelA, 200)];
    container.invalidate(details);
    final read = await container.read(details.future);
    expect(read.membershipAuthority, isNull);
    expect(store[_channelA]?.authority, isNull);
    expect(store[_channelA]?.revision?.createdAt, 200);
  });
}
