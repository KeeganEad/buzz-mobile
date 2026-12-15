import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../community/community_provider.dart';
import 'hosted_environment.dart';
import 'hosted_relay_auth.dart';
import 'known_community_sync.dart';

/// Account sync is owned by the app, independent of the active relay session.
final knownCommunitySyncProvider = Provider<KnownCommunitySync?>((ref) {
  if (!HostedEnvironment.enabled) return null;
  final sync = KnownCommunitySync(
    account: ref.watch(builderlabAccountProvider),
    localCommunities: () =>
        ref.read(communityStorageProvider).loadForAccountSync(),
    acknowledgeRemoval: (revision) =>
        ref.read(communityStorageProvider).acknowledgeRemoval(revision),
    // Through the list notifier, which copies each new stamp onto the record
    // it holds in memory: a save made from that record then keeps the stamp.
    claimUnowned: (owner) =>
        ref.read(communityListProvider.notifier).claimForAccountSync(owner),
  );
  ref.onDispose(sync.dispose);
  return sync;
});
