import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/profile/user_cache_provider.dart';
import '../../shared/profile/verified_profile_owner.dart';

export '../../shared/channels/edit_authority.dart';

/// Checks ownership for the Edit and Delete actions.
/// Returns true if [viewer] is [author], or if [author]'s signed profile
/// verifies [viewer] as its owner.
/// If a restored profile names [viewer] as owner and lacks a signed copy,
/// requests the profile again and returns false.
/// Call when actions open so the check reads the latest cached profile.
bool readCanManageMessage(WidgetRef ref, String author, String? viewer) {
  final key = author.toLowerCase();
  final me = viewer?.toLowerCase();
  if (me == null) return false;
  if (key == me) return true;
  final profile = ref.read(userCacheProvider)[key];
  final evidence = profile?.ownerEvidence;
  if (evidence == null) {
    // A restored profile without its signed copy names this viewer: fetch
    // the profile again so a later menu can verify the owner.
    if (profile?.ownerPubkey == me) {
      ref.read(userCacheProvider.notifier).get(key);
    }
    return false;
  }
  return verifiedEvidenceOwner(evidence, key) == me;
}
