import 'dart:async';

import 'package:buzz/shared/hosted/builderlab_account.dart';
import 'package:buzz/shared/hosted/browser_auth.dart';
import 'package:buzz/shared/hosted/account_identity_store.dart';
import 'package:buzz/shared/hosted/hosted_flow.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/hosted_communities_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  Future<HostedCommunitiesFixture> fixture({bool backup = true}) async {
    final result = HostedCommunitiesFixture();
    await result.initialize(backup: backup);
    addTearDown(result.dispose);
    return result;
  }

  for (final changedAccount in [false, true]) {
    test(
      'picker snapshot rejects ${changedAccount ? "changed" : "expired"} account',
      () async {
        final f = HostedCommunitiesFixture();
        await f.initialize(widget: true);
        addTearDown(f.dispose);
        f.rows = [f.row('one')];
        await f.flow.signInAccount();
        final choices = f.flow.captureCommunityChoices()!;
        await f.flow.leave();
        if (changedAccount) {
          f.subject = 'other-owner';
        } else {
          f.expired = true;
        }
        expect(f.flow.restoreCommunityChoices(choices), isFalse);
        expect(f.flow.stage, HostedFlowStage.idle);
        expect(f.flow.communities, isEmpty);
        expect(f.admitted, isEmpty);
      },
    );
  }

  for (final failure in ['binding', 'backup']) {
    test(
      '$failure proof failure blocks discovery and preserves saved identity',
      () async {
        final f = await fixture(backup: failure != 'backup');
        if (failure == 'binding') f.bound = '2' * 64;
        final before = await const FlutterSecureStorage().readAll();
        await f.flow.signInAccount();
        if (failure == 'backup') {
          expect(f.flow.stage, HostedFlowStage.confirmBackup);
          await f.flow.confirmBackup!();
        }
        expect(f.flow.stage, HostedFlowStage.blocked);
        if (failure == 'binding') {
          expect(f.flow.problem, HostedFlowProblem.identityMismatch);
        }
        expect(
          f.requests.any((path) => path.endsWith('/known-communities/list')),
          isFalse,
        );
        expect(await const FlutterSecureStorage().readAll(), before);
        expect(f.admitted, isEmpty);
      },
    );
  }

  test('selecting a skipped relay retries only that community', () async {
    final f = await fixture();
    f.rows = [f.row('one'), f.row('two'), f.row('three')];
    f.beforeAdmission = (name) async {
      if (name != 'one.communities.buzz.xyz') {
        throw AccountFailure.unavailable;
      }
    };
    await f.flow.signInAccount();
    await f.flow.addSelectedCommunities();
    await f.flow.skipFailedCommunity();
    expect(f.flow.stage, HostedFlowStage.blocked);
    f.flow.backToCommunityChoices();
    f.flow.chooseLandingCommunity('wss://two.communities.buzz.xyz');
    f.beforeAdmission = null;
    await f.flow.addSelectedCommunities();
    expect(f.admitted, [
      'one.communities.buzz.xyz',
      'two.communities.buzz.xyz',
    ]);
    expect(f.openedCommunity, 'wss://two.communities.buzz.xyz');
  });

  // The account's list can hold an address this build cannot use its session
  // for. The picker sends such a row elsewhere before it reaches the flow; the
  // flow must also refuse it by itself.
  for (final unusable in [
    'wss://team.example',
    'wss://team.communities.buzz.xyz:8443',
  ]) {
    test('never selects or lands on $unusable, which this build cannot '
        'enter', () async {
      const one = 'wss://one.communities.buzz.xyz';
      const two = 'wss://two.communities.buzz.xyz';
      final f = await fixture();
      f.rows = [
        {'community_url': unusable},
        f.row('one'),
        f.row('two'),
      ];
      await f.flow.signInAccount();
      expect(f.flow.communities.map((item) => item.relayUrl), [
        unusable,
        one,
        two,
      ]);
      // First in the list, it is still not the default landing community.
      expect(f.flow.landingRelay, one);
      var changes = 0;
      f.flow.addListener(() => changes++);
      f.flow.chooseLandingCommunity(unusable);
      expect(changes, 0);
      expect(f.flow.selectedRelays, {one, two});
      expect(f.flow.landingRelay, one);
      await f.flow.addSelectedCommunities();
      expect(f.admitted, [
        'one.communities.buzz.xyz',
        'two.communities.buzz.xyz',
      ]);
      expect(f.openedCommunity, one);

      // Listed alone, it leaves nothing to select or admit.
      final alone = await fixture();
      alone.rows = [
        {'community_url': unusable},
      ];
      await alone.flow.signInAccount();
      expect(alone.flow.stage, HostedFlowStage.chooseCommunities);
      expect(alone.flow.landingRelay, isNull);
      alone.flow.chooseLandingCommunity(unusable);
      await alone.flow.addSelectedCommunities();
      expect(alone.flow.stage, HostedFlowStage.chooseCommunities);
      expect(alone.flow.selectedRelays, isEmpty);
      expect(alone.admitted, isEmpty);
      expect(alone.openedCommunity, isNull);
    });
  }

  test('malformed list targets cannot authorize admission', () async {
    final f = await fixture();
    f.rows = [
      {...f.row('one'), 'community_url': 42},
    ];
    await f.flow.signInAccount();
    expect(f.flow.problem, HostedFlowProblem.invalidResponse);
    expect(f.admitted, isEmpty);
  });
  test('expired A batch is discarded after browser login as B', () async {
    final f = await fixture();
    await f.flow.initialize();
    f.rows = [f.row('a-one'), f.row('a-two')];
    f.beforeAdmission = (name) async {
      if (name == 'a-two.communities.buzz.xyz') {
        throw AccountFailure.unavailable;
      }
    };
    await f.flow.signInAccount();
    expect(f.flow.stage, HostedFlowStage.chooseCommunities);
    expect(f.admitted, isEmpty);
    await f.flow.addSelectedCommunities();
    expect(f.admitted, ['a-one.communities.buzz.xyz']);
    f.expired = true;
    await f.flow.retry();
    expect(f.flow.stage, HostedFlowStage.signIn);
    expect(f.browser.startedIntent, {'type': 'account'});
    f.expired = false;
    f.subject = 'other-owner';
    f.rows = [f.row('b-one')];
    await f.store.create(f.keys.nsec);
    await f.store.confirmBackup(
      BackupReceipt(
        backend: BuilderlabAccountClient.origin.toString(),
        subject: f.subject,
        pubkey: f.keys.public,
        backupId: 'other-backup',
      ),
    );
    final completed = Completer<void>();
    f.flow.addListener(() {
      if (f.flow.stage == HostedFlowStage.chooseCommunities &&
          !completed.isCompleted) {
        completed.complete();
      }
    });
    f.browser.callbacks.add(
      BrowserAuthCode('other-code', 'a' * 43, {'type': 'account'}),
    );
    await completed.future.timeout(const Duration(seconds: 2));
    await f.flow.addSelectedCommunities();
    expect(f.admitted, [
      'a-one.communities.buzz.xyz',
      'b-one.communities.buzz.xyz',
    ]);
  });
}
