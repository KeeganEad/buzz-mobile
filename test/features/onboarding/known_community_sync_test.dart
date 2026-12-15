import 'dart:async';

import 'package:buzz/shared/community/community.dart';
import 'package:buzz/shared/community/community_storage.dart';
import 'package:buzz/shared/hosted/hosted_environment.dart';
import 'package:buzz/shared/hosted/builderlab_account.dart';
import 'package:buzz/shared/hosted/hosted_communities.dart';
import 'package:buzz/shared/hosted/known_community_address.dart';
import 'package:buzz/shared/hosted/known_community_sync.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../shared/community/community_storage_test.dart'
    show FakeSecureStorage;

class _Account extends BuilderlabAccountClient {
  final subject = ValueNotifier<String?>('owner');
  final calls = <({String subject, String path, String? relay})>[];
  Object? failure;

  /// Addresses the service refuses, while it accepts every other one.
  final refused = <String>{};
  Future<void> Function()? pause;
  List<Object> rows = [];

  @override
  ValueListenable<String?> get subjectChanges => subject;
  @override
  BuilderlabAccount? get account => subject.value == null
      ? null
      : BuilderlabAccount(
          subject: subject.value!,
          expiresAt: DateTime.now().add(const Duration(hours: 1)),
        );
  @override
  Future<BuilderlabAccount?> restore() async => account;
  @override
  Future<Map<String, dynamic>> post(
    String path,
    Map<String, dynamic> body, {
    String? expectedSubject,
    String? signer,
  }) async {
    if (account?.subject != expectedSubject) {
      throw AccountFailure.differentAccount;
    }
    calls.add((
      subject: expectedSubject!,
      path: path,
      relay: body['community_url'] as String?,
    ));
    await pause?.call();
    if (failure case final error?) throw error;
    if (refused.contains(body['community_url'])) throw AccountFailure.rejected;
    return path.endsWith('/list') ? {'communities': rows} : {};
  }
}

Community _claimed(
  String url, {
  String owner = 'owner',
  String revision = 'first',
}) => Community(
  id: url,
  name: url,
  relayUrl: url,
  addedAt: DateTime(2026),
  accountSyncOwner: '${HostedEnvironment.origin.origin}\n$owner',
  accountSyncRevision: revision,
);

void main() {
  test('a destination saved with no account goes to the next verified account, '
      'and one stamped for another account never does', () async {
    final account = _Account();
    final storage = CommunityStorage(
      secure: FakeSecureStorage(),
      visible: (_) => true,
    );
    Community unstamped(String url) => _claimed(
      url,
    ).copyWith(accountSyncOwner: null, accountSyncRevision: null);
    await storage.save(_claimed('wss://private-a.example'));
    await storage.save(unstamped('wss://legacy.example'));
    final sync = KnownCommunitySync(
      account: account,
      storage: FakeSecureStorage(),
      localCommunities: storage.loadForAccountSync,
      acknowledgeRemoval: storage.acknowledgeRemoval,
      claimUnowned: storage.claimForAccountSync,
    );
    addTearDown(sync.dispose);
    await sync.synchronize();
    await sync.synchronize();
    // Each address once: the stamped one, then the one saved with no account.
    expect(account.calls.map((c) => (c.subject, c.path, c.relay)), [
      ('owner', '/v1/buzz/known-communities/add', 'wss://private-a.example'),
      ('owner', '/v1/buzz/known-communities/add', 'wss://legacy.example'),
    ]);
    final stamped = await storage.loadAll();
    expect(stamped.map((c) => c.accountSyncOwner).toSet(), {
      '${HostedEnvironment.origin.origin}\nowner',
    });
    // Saved while signed out, with a second account signing in afterwards.
    account.subject.value = null;
    await sync.synchronize();
    await storage.save(unstamped('wss://signed-out.example'));
    await sync.synchronize();
    expect(account.calls, hasLength(2));
    account.subject.value = 'another';
    await sync.synchronize();
    await sync.synchronize();
    expect(account.calls.skip(2).map((c) => (c.subject, c.relay)), [
      ('another', 'wss://signed-out.example'),
    ]);
    // The first account's records keep their owner and revision.
    final after = await storage.loadAll();
    for (final before in stamped) {
      final kept = after.singleWhere((c) => c.id == before.id);
      expect(kept.accountSyncOwner, before.accountSyncOwner);
      expect(kept.accountSyncRevision, before.accountSyncRevision);
    }
    await storage.save(
      await sync.prepareAddition(_claimed('wss://explicit-b.example')),
    );
    await sync.synchronize();
    expect(account.calls.last.subject, 'another');
    expect(account.calls.last.relay, 'wss://explicit-b.example');
    expect(account.calls, hasLength(4));
    // Left, then saved again with no stamp, before the removal was sent. The
    // community is saved here, so the account keeps its address: the queued
    // removal is dropped and never sent.
    await storage.remove(
      'wss://explicit-b.example',
      accountSyncOwner: '${HostedEnvironment.origin.origin}\nanother',
    );
    await storage.save(unstamped('wss://explicit-b.example'));
    Future<Iterable<String>> queuedRemovals() async =>
        (await storage.loadForAccountSync())
            .where((c) => c.accountSyncRemoved)
            .map((c) => c.relayUrl);
    expect(await queuedRemovals(), ['wss://explicit-b.example']);
    await sync.synchronize();
    await sync.synchronize();
    expect(account.calls.skip(4).map((c) => (c.subject, c.path, c.relay)), [
      ('another', '/v1/buzz/known-communities/add', 'wss://explicit-b.example'),
    ]);
    expect(await queuedRemovals(), isEmpty);
    // A newly stamped address the service refuses waits by itself: the other
    // address stamped in that pass is still uploaded.
    account.refused.add('wss://refused.example');
    await storage.save(unstamped('wss://refused.example'));
    await storage.save(unstamped('wss://beside.example'));
    await sync.synchronize();
    await sync.synchronize();
    expect(account.calls.skip(5).map((c) => (c.subject, c.relay)), [
      ('another', 'wss://refused.example'),
      ('another', 'wss://beside.example'),
    ]);
    expect(sync.failure, AccountFailure.rejected);
    // It keeps its stamp, so an explicit retry sends it once more.
    sync.retry();
    await sync.synchronize();
    expect(account.calls.skip(7).map((c) => c.relay), [
      'wss://refused.example',
    ]);
  });

  test('reconciles owned secure additions, then records removals', () async {
    final account = _Account();
    var local = [
      'https://team.example:8443/',
      'wss://one.communities.buzz.xyz',
      'ws://insecure.example',
    ];
    final sync = KnownCommunitySync(
      account: account,
      storage: FakeSecureStorage(),
      localCommunities: () async => local.map(_claimed).toList(),
    );
    addTearDown(sync.dispose);
    await sync.synchronize();
    expect(account.calls.map((c) => c.relay), [
      'wss://team.example:8443',
      'wss://one.communities.buzz.xyz',
    ]);
    expect(account.calls.every((c) => c.path.endsWith('/add')), isTrue);
    await sync.synchronize();
    expect(account.calls, hasLength(2));
    await sync.remove('wss://team.example:8443');
    // Failed/cancelled local removal cannot delete the account entry.
    await sync.synchronize();
    expect(account.calls, hasLength(2));
    local = ['wss://one.communities.buzz.xyz'];
    await sync.synchronize();
    expect(account.calls.last.path, endsWith('/remove'));
    expect(account.calls.last.relay, 'wss://team.example:8443');
    expect(await sync.pendingRemovals('owner'), isEmpty);
  });

  test(
    'offline removal survives restart and retries without another user action',
    () async {
      final account = _Account();
      final storage = FakeSecureStorage();
      var local = ['wss://team.example'];
      var sync = KnownCommunitySync(
        account: account,
        storage: storage,
        localCommunities: () async => local.map(_claimed).toList(),
      );
      await sync.synchronize();
      account.failure = AccountFailure.unavailable;
      await sync.remove(local.single);
      local = [];
      await sync.synchronize();
      expect(await sync.pendingRemovals('owner'), {'wss://team.example'});
      sync.dispose();
      account.failure = null;
      sync = KnownCommunitySync(
        account: account,
        storage: storage,
        localCommunities: () async => local.map(_claimed).toList(),
      );
      addTearDown(sync.dispose);
      await sync.synchronize();
      expect(account.calls.last.path, endsWith('/remove'));
      expect(await sync.pendingRemovals('owner'), isEmpty);
    },
  );

  test(
    'a removal queued during an add wins over the late add response',
    () async {
      final account = _Account();
      final started = Completer<void>();
      final release = Completer<void>();
      account.pause = () async {
        if (!started.isCompleted) started.complete();
        await release.future;
      };
      var local = ['wss://team.example'];
      final sync = KnownCommunitySync(
        account: account,
        storage: FakeSecureStorage(),
        localCommunities: () async => local.map(_claimed).toList(),
      );
      addTearDown(sync.dispose);
      final running = sync.synchronize();
      await started.future;
      await sync.remove(local.single);
      local = [];
      sync.trigger();
      release.complete();
      await running;
      expect(account.calls.map((c) => c.path.split('/').last), [
        'add',
        'remove',
      ]);
      expect(await sync.pendingRemovals('owner'), isEmpty);
    },
  );

  test('old account work never drains using a new account session', () async {
    final account = _Account();
    final storage = FakeSecureStorage();
    final started = Completer<void>();
    final release = Completer<void>();
    final sync = KnownCommunitySync(
      account: account,
      storage: storage,
      localCommunities: () async => [],
    );
    addTearDown(sync.dispose);
    await sync.remove('wss://old.example');
    // The service refuses the old account's request, and its answer arrives
    // only after the switch.
    account.pause = () async {
      if (started.isCompleted) return;
      started.complete();
      await release.future;
      throw AccountFailure.rejected;
    };
    final shown = <Object?>[];
    sync.addListener(() => shown.add(sync.failure));
    final running = sync.synchronize();
    await started.future;
    account.subject.value = 'another';
    // The new account makes the same edit for itself.
    await sync.remove('wss://old.example');
    release.complete();
    await running;
    // The late refusal belongs to the old account. The new one is never shown
    // as failed, and its own edit for that address is not left waiting.
    expect(account.calls.map((c) => c.subject), ['owner', 'another']);
    expect(shown, everyElement(isNull));
    expect(await sync.pendingRemovals('another'), isEmpty);
    expect(await sync.pendingRemovals('owner'), {'wss://old.example'});
    account.subject.value = 'owner';
    await sync.synchronize();
    expect(account.calls.map((c) => c.subject), ['owner', 'another', 'owner']);
    expect(await sync.pendingRemovals('owner'), isEmpty);
  });

  // One row per way the service can refuse. `first` is on the device before
  // the first pass and `later` arrives after it. `sent` is every request of
  // the first three passes. `again` is what an explicit retry sends, and
  // then what a new sign-in sends.
  const a = 'wss://a.example';
  const b = 'wss://b.example';
  const c = 'wss://c.example';
  Community removal(String url, {String revision = 'first'}) => _claimed(
    url,
    revision: '$url $revision',
  ).copyWith(accountSyncRemoved: true);
  for (final row
      in <
        ({
          String name,
          Object? denied,
          List<Community> first,
          Community later,
          List<(String, String)> sent,
          Set<String> unsynced,
          List<(String, String)> again,
          Community? remade,
        })
      >[
        (
          name: 'a refused upload waits by itself',
          denied: null,
          first: [_claimed(a), _claimed(b)],
          later: removal(c),
          sent: [('add', a), ('add', b), ('remove', c)],
          unsynced: {},
          again: [('add', a)],
          remade: _claimed(a, revision: 'second'),
        ),
        (
          name: 'a refused removal waits by itself',
          denied: null,
          first: [removal(a), removal(b)],
          later: _claimed(c),
          sent: [('remove', a), ('remove', b), ('add', c)],
          unsynced: {a},
          again: [('remove', a)],
          remade: removal(a, revision: 'second'),
        ),
        (
          name: 'a denied account stops every edit',
          denied: AccountFailure.denied,
          first: [_claimed(a), _claimed(b)],
          later: removal(c),
          sent: [('add', a)],
          unsynced: {c},
          again: [('remove', c)],
          remade: null,
        ),
      ]) {
    test('${row.name} until a retry or the next sign-in', () async {
      final account = _Account()..failure = row.denied;
      if (row.denied == null) account.refused.add(a);
      final local = [...row.first];
      final sync = KnownCommunitySync(
        account: account,
        storage: FakeSecureStorage(),
        localCommunities: () async => [...local],
        acknowledgeRemoval: (revision) async => local.removeWhere(
          (item) =>
              item.accountSyncRemoved && item.accountSyncRevision == revision,
        ),
      );
      addTearDown(sync.dispose);
      var seen = 0;
      List<(String, String)> requests() {
        final next = account.calls.skip(seen).toList();
        seen = account.calls.length;
        return [
          for (final call in next) (call.path.split('/').last, call.relay!),
        ];
      }

      await sync.synchronize();
      local.add(row.later);
      await sync.synchronize();
      await sync.synchronize();
      expect(requests(), row.sent);
      expect(sync.failure, row.denied ?? AccountFailure.rejected);
      expect(await sync.pendingRemovals('owner'), row.unsynced);

      sync.retry();
      await sync.synchronize();
      expect(requests(), row.again);
      account.subject.value = null;
      await sync.synchronize();
      account.subject.value = 'owner';
      await sync.synchronize();
      expect(requests(), row.again);
      expect(sync.failure, row.denied ?? AccountFailure.rejected);

      final remade = row.remade;
      if (remade == null) return;
      // Withdrawn on the device, the refused edit stops counting as failed.
      local.removeWhere((item) => item.relayUrl == a);
      await sync.synchronize();
      expect(requests(), isEmpty);
      expect(sync.failure, isNull);
      // Made again, it is a new edit and goes out without a sign-in.
      account.refused.clear();
      local.add(remade);
      await sync.synchronize();
      expect(requests(), [row.again.single]);
      expect(sync.failure, isNull);
      expect(await sync.pendingRemovals('owner'), isEmpty);
    });
  }

  test('a retry during a pass sends the refused edit again after the rest, '
      'not ahead of it', () async {
    final account = _Account()..refused.add(a);
    final sync = KnownCommunitySync(
      account: account,
      storage: FakeSecureStorage(),
      localCommunities: () async => [_claimed(a), _claimed(b), _claimed(c)],
    );
    addTearDown(sync.dispose);
    // "Retry account sync" arrives while the second upload is in flight.
    account.pause = () async {
      if (account.calls.length == 2) sync.retry();
    };
    await sync.synchronize();
    expect(account.calls.map((call) => call.relay), [a, b, c, a]);
    expect(sync.failure, AccountFailure.rejected);
    await sync.synchronize();
    expect(account.calls, hasLength(4));
  });

  test(
    'transient retries pause in background and resume without user action',
    () {
      fakeAsync((clock) {
        final account = _Account()..failure = AccountFailure.unavailable;
        final sync = KnownCommunitySync(
          account: account,
          storage: FakeSecureStorage(),
          localCommunities: () async => [_claimed('wss://team.example')],
        );
        sync.trigger();
        clock.flushMicrotasks();
        expect(account.calls, hasLength(1));
        clock.elapse(const Duration(seconds: 2));
        expect(account.calls, hasLength(2));
        sync.setActive(false);
        clock.elapse(const Duration(minutes: 1));
        expect(account.calls, hasLength(2));
        account.failure = null;
        sync.setActive(true);
        clock.flushMicrotasks();
        expect(account.calls, hasLength(3));
        clock.elapse(const Duration(minutes: 1));
        expect(account.calls, hasLength(3));
        sync.dispose();
      });
    },
  );

  test(
    'account discovery preserves supported external addresses and ports',
    () async {
      final account = _Account()
        ..rows = [
          {'community_url': 'wss://team.example:8443/'},
          {'community_url': 'wss://team.example:9443'},
          {'community_url': 'wss://one.communities.buzz.xyz:8443'},
          {'community_url': 'wss://one.communities.buzz.xyz:443'},
          {'community_url': 'wss://one.communities.buzz.xyz/'},
          {'community_url': 'ws://insecure.example'},
          {'community_url': 'wss://user:pass@team.example'},
          {'community_url': 'wss://team.example/path'},
        ];
      // Skipped addresses are counted in the log, never named.
      final logged = <String>[];
      final log = debugPrint;
      debugPrint = (message, {wrapWidth}) => logged.add(message ?? '');
      addTearDown(() => debugPrint = log);
      final all = await loadKnownAccountCommunities(account);
      debugPrint = log;
      // A hosted-domain address this build cannot enter is still listed, so
      // it can be seen and removed; admission refuses it on selection.
      expect(all.map((c) => c.relayUrl), [
        'wss://team.example:8443',
        'wss://team.example:9443',
        'wss://one.communities.buzz.xyz:8443',
        'wss://one.communities.buzz.xyz',
      ]);
      expect(logged, ['Known communities: skipped 3 unusable address(es)']);
      expect(all.take(2).map((c) => c.name), [
        'team.example:8443',
        'team.example:9443',
      ]);
      expect(knownCommunityAddress('wss://team.example:65536'), isNull);
      expect(knownCommunityAddress('wss://team.example:0'), isNull);
    },
  );
}
