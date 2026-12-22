part of '../activity_page.dart';

/// Whether an author has a verified owner: their cached profile names one or,
/// while none is cached, the agent directory's owner read did. That answer is
/// kept after the directory's latest page drops the agent, so a reconnect
/// doesn't show it as a person until its profile loads. Kept for this
/// account and community, and for the feed's current authors, only.
bool Function(String pubkey) _useOwnedAuthors(
  WidgetRef ref,
  List<InboxItem> items,
) {
  final account = ref.watch(myPubkeyProvider);
  final community = ref.watch(relayConfigProvider).baseUrl;
  final held = useMemoized(() => <String>{}, [account, community]);
  final profiles = ref.watch(userCacheProvider);
  // Null while a reconnect reads them again.
  final owners = ref.watch(agentOwnersProvider).asData?.value;
  final authors = {
    for (final item in items)
      for (final e in item.groupItems) e.pubkey.toLowerCase(),
  };
  // A read that failed, even in part, may lack authors a retry brings back.
  if (ref.watch(activityProvider).asData?.value.complete ?? false) {
    held.retainAll(authors);
  }
  if (owners != null) held.addAll(authors.where(owners.containsKey));
  return (pk) => switch (profiles[pk]) {
    final profile? => profile.ownerPubkey != null,
    null => held.contains(pk),
  };
}
