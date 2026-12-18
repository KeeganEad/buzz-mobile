import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/mentions/agent_identity_provider.dart';
import '../../shared/profile/user_cache_provider.dart';
import '../../shared/identity_archives/identity_archives.dart';
import '../../shared/verified_profiles/verified_profile_directory.dart';
import '../../shared/profile/directory_user.dart';

/// Older statuses store handles as prose and carry no mention keys.
Iterable<String> statusHandles(String text) => RegExp(
  r'(?:^|[\s(\[])(@([\w-]+(?:\.[\w-]+)*))(?![\w@-])',
).allMatches(text).map((match) => match[2]!.toLowerCase()).toSet().take(16);

final statusMentionProvider = Provider.autoDispose
    .family<DirectoryUser?, String>((ref, handle) {
      final archived = ref.watch(hiddenArchivedIdentitiesProvider);
      final profiles = ref.watch(userCacheProvider);
      final verified = ref.watch(verifiedProfilesProvider);
      final agents = ref.watch(agentDirectoryDisplayNamesProvider);
      final verifiedKeys = verified.entries
          .where(
            (e) =>
                !archived.contains(e.key) &&
                e.value.checked &&
                !e.value.multipleIssuers &&
                e.value.username.toLowerCase() == handle,
          )
          .map((e) => e.key);
      final handles = profiles.entries
          .where(
            (e) =>
                !archived.contains(e.key) &&
                e.value.name?.toLowerCase() == handle,
          )
          .map((e) => e.key);
      final matches = verifiedKeys.isNotEmpty
          ? verifiedKeys
          : handles.isNotEmpty
          ? handles
          : {
              for (final e in profiles.entries)
                if (!archived.contains(e.key) &&
                    e.value.displayName?.toLowerCase() == handle)
                  e.key,
              for (final e in agents.entries)
                if (!archived.contains(e.key) &&
                    e.value.toLowerCase() == handle)
                  e.key,
            };
      final key = matches.singleOrNull;
      if (key == null) return null;
      return DirectoryUser(
        pubkey: key,
        isAgent: agents.containsKey(key) || profiles[key]?.isAgent == true,
      );
    });
