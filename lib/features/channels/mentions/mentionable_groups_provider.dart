import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:hooks_riverpod/misc.dart' show ProviderListenable;

export '../../../shared/mentions/mention_tags.dart'
    show readGroupMentionTags, tagsAddress;
import '../../../shared/relay/relay.dart';
import '../../../shared/relay/relay_author_provider.dart';
import '../../../shared/relay/relay_document.dart';
import '../../../shared/verified_profiles/verified_profile_directory.dart';

/// The NIP-11 extension a relay advertises when it routes `g` mentions.
const mentionableGroupsExtension = 'buzz-mentionable-groups';

/// The most groups one read lists. A community with more lists the newest.
const maxMentionableGroups = 1000;

/// A group anyone in the community can mention: a `group` channel whose
/// kind:39000 carries the bare `["mentionable"]` flag and a `handle`.
@immutable
class MentionableGroup {
  final String id;

  /// What a mention writes after the `@`.
  final String handle;

  /// The group's name, shown beside the handle.
  final String name;

  const MentionableGroup({
    required this.id,
    required this.handle,
    required this.name,
  });

  @override
  bool operator ==(Object other) =>
      other is MentionableGroup &&
      other.id == id &&
      other.handle == handle &&
      other.name == name;

  @override
  int get hashCode => Object.hash(id, handle, name);
}

final _handle = RegExp(r'^[a-z0-9-]{1,64}$');

/// The relay's canonical form of a group id in a `g` tag: a lowercase,
/// hyphenated UUID. Any other spelling is no group the relay would accept.
final _groupId = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);

/// [event] as a mentionable group, or null when it is not one: not a
/// relay-signed group, archived, without the flag, with no valid handle or
/// with an id that is not a canonical lowercase UUID.
MentionableGroup? mentionableGroupFromEvent(NostrEvent event) {
  String? id;
  String? handle;
  String? name;
  String? type;
  var mentionable = false;
  for (final tag in event.tags) {
    if (tag.isEmpty) continue;
    switch (tag[0]) {
      case 'd' when tag.length >= 2:
        id = tag[1];
      // The channel type is the first `t`; a later `["t", "mentionable"]`
      // is the relay's label for the query, which older channels may carry
      // as an ordinary label.
      case 't' when tag.length >= 2 && type == null:
        type = tag[1];
      case 'mentionable':
        mentionable = true;
      case 'handle' when tag.length >= 2:
        handle = tag[1];
      case 'name' when tag.length >= 2:
        name = tag[1];
      case 'archived' when tag.length >= 2 && tag[1] == 'true':
        return null;
    }
  }
  if (type != 'group' || !mentionable || id == null) return null;
  if (!_groupId.hasMatch(id)) return null;
  if (handle == null || !_handle.hasMatch(handle)) return null;
  return MentionableGroup(id: id, handle: handle, name: name ?? handle);
}

/// [groups] by id, leaving out every group whose handle another group also
/// has: a handle that names two groups is ambiguous, so neither is offered
/// in the picker nor drawn as a chip, and no `g` tag is sent for it.
Map<String, MentionableGroup> mentionableGroupsById(
  Iterable<MentionableGroup> groups,
) {
  final byHandle = <String, int>{};
  for (final group in groups) {
    byHandle.update(group.handle, (n) => n + 1, ifAbsent: () => 1);
  }
  return {
    for (final group in groups)
      if (byHandle[group.handle] == 1) group.id: group,
  };
}

/// The relay's NIP-11 document when it routes group mentions, else null. The
/// document is the one profile discovery reads on each connection (see
/// [relayDocumentProvider]), so this makes no request of its own. Loading,
/// with no value, until this community's relay has answered: a community that
/// was never asked, or a document that could not be read, offers no groups,
/// and one community's answer never stands for another's.
final mentionableGroupsRelayProvider = Provider<AsyncValue<RelayInformation?>>((
  ref,
) {
  // Watched so discovery stays up to read the document on each connection.
  ref.watch(verifiedProfilesProvider.notifier).requestRelayDocument();
  final info = ref.watch(relayDocumentProvider);
  if (info == null) return const AsyncLoading();
  return AsyncData(
    info.extensions.contains(mentionableGroupsExtension) ? info : null,
  );
});

/// Whether the relay routes group mentions. Until its NIP-11 document says
/// so, and when it can't be read, mobile offers no groups and sends no `g`.
final mentionableGroupsEnabledProvider = Provider<bool>(
  (ref) => ref.watch(mentionableGroupsRelayProvider).value != null,
);

/// The mentionable groups read last in this community, kept while the
/// session reconnects so chips and the picker don't flicker away.
class _GroupsMemo {
  Map<String, MentionableGroup>? groups;
}

/// Whether the latest full read of the community's groups has answered, whole,
/// in this community, as against a lookup of some groups by id (which also
/// writes the cache): only the first says a group missing from them is gone.
/// Cleared when a full read is begun, so one that fails (after an earlier that
/// answered) leaves the list unknown, whatever lookups follow. Not set by one
/// that came back with [maxMentionableGroups] groups: it may be cut short, and
/// a group it lacks may only be one past the cap. Its own state, so that its
/// answering is heard even when the groups it brings are those already held.
class _DiscoveryNotifier extends Notifier<bool> {
  @override
  bool build() {
    ref.watch(relayConfigProvider);
    return false;
  }

  void mark(bool discovered) {
    if (state != discovered) state = discovered;
  }
}

final _discoveryProvider = NotifierProvider<_DiscoveryNotifier, bool>(
  _DiscoveryNotifier.new,
);

/// Whether the last full read of the community's groups failed, and none has
/// answered since: apart from the groups' state, which a send's lookup of a
/// few groups replaces with what it read, so that it cannot hide that the
/// list is incomplete.
final _directoryFailedProvider = NotifierProvider<_DiscoveryNotifier, bool>(
  _DiscoveryNotifier.new,
);

final _groupsMemoProvider = Provider<_GroupsMemo>((ref) {
  ref.watch(relayConfigProvider);
  return _GroupsMemo();
});

/// Every mentionable group in the community, for the picker: read once on
/// each connection, with no live follows. A send reads the groups it names
/// again (see [readNamedGroups]).
class CommunityGroupsNotifier
    extends AsyncNotifier<Map<String, MentionableGroup>> {
  @override
  Future<Map<String, MentionableGroup>> build() async {
    if (!ref.watch(mentionableGroupsEnabledProvider)) return const {};
    final memo = ref.watch(_groupsMemoProvider);
    final connected = ref.watch(
      relaySessionProvider.select(
        (state) => state.status == SessionStatus.connected,
      ),
    );
    if (!connected) return memo.groups ?? const {};
    final author = ref.watch(mentionableGroupsRelayProvider).value?.self;
    if (author == null) return memo.groups ?? const {};
    var disposed = false;
    ref.onDispose(() => disposed = true);
    // Not while this build is being set up: the provider it changes may not
    // be changed from here, but a turn later.
    scheduleMicrotask(() {
      if (!disposed) ref.read(_discoveryProvider.notifier).mark(false);
    });
    // The relay labels a mentionable group's metadata `["t", "mentionable"]`,
    // so one read lists them all, named-only groups included.
    final List<NostrEvent> events;
    try {
      events = await ref
          .read(relaySessionProvider.notifier)
          .fetchHistory(
            NostrFilter(
              kinds: const [39000],
              authors: [author],
              tags: const {
                '#t': ['mentionable'],
              },
              limit: maxMentionableGroups,
            ),
          );
    } catch (_) {
      if (!disposed) ref.read(_directoryFailedProvider.notifier).mark(true);
      rethrow;
    }
    if (disposed) return memo.groups ?? const {};
    ref.read(_directoryFailedProvider.notifier).mark(false);
    // A read that filled the cap may have left groups out: only one that fell
    // short has them all.
    ref
        .read(_discoveryProvider.notifier)
        .mark(events.length < maxMentionableGroups);
    final groups = mentionableGroupsFromEvents(events, author);
    final previous = memo.groups;
    return memo.groups = previous != null && mapEquals(previous, groups)
        ? previous
        : groups;
  }

  /// Reads the metadata of [ids] afresh and replaces what the cache holds for
  /// them: a group the relay no longer marks mentionable (or no longer has)
  /// goes. One read, for a few ids. Returns those the relay still marks
  /// mentionable, or null when nothing was read: the read failed, or the
  /// relay routes no group mentions. A failed read changes nothing.
  Future<Set<String>?> refreshGroups(Set<String> ids) async {
    final author = ref.read(mentionableGroupsRelayProvider).value?.self;
    if (ids.isEmpty || author == null) return null;
    final List<NostrEvent> events;
    try {
      // A replica can still show a group as off after the writer turned it
      // on, and the send would go out without its tag, silently: the read
      // pins the writer pool with `consistency: strong`, which only the
      // HTTP query path honors (a WebSocket REQ reads replicas).
      events = await ref.read(relaySessionProvider.notifier).queryRelay([
        NostrFilter(
          kinds: const [39000],
          authors: [author],
          // With the relay's marker, an empty answer means exactly "no
          // longer mentionable", whatever the token's scope.
          tags: {
            '#d': ids.toList()..sort(),
            '#t': const ['mentionable'],
          },
          limit: ids.length,
          extensions: const {'consistency': 'strong'},
        ),
      ]);
    } catch (error) {
      debugPrint('[CommunityGroups] group refresh failed: $error');
      return null;
    }
    if (!ref.mounted) return null;
    final found = mentionableGroupsFromEvents(events, author);
    forget(ids.where((id) => !found.containsKey(id)));
    if (found.isNotEmpty) {
      _install({...?(state.value ?? _memo.groups), ...found});
    }
    return found.keys.toSet();
  }

  /// Drops [ids] from the cache, for groups the relay turned off or refused.
  void forget(Iterable<String> ids) {
    final held = state.value ?? _memo.groups;
    if (held == null || !held.keys.any(ids.contains)) return;
    _install({
      for (final entry in held.entries)
        if (!ids.contains(entry.key)) entry.key: entry.value,
    });
  }

  _GroupsMemo get _memo => ref.read(_groupsMemoProvider);

  void _install(Map<String, MentionableGroup> groups) {
    final held = state.value ?? _memo.groups;
    if (held != null && mapEquals(held, groups)) return;
    _memo.groups = groups;
    state = AsyncData(groups);
  }
}

/// Reads a provider, as a widget's `ref.read` or a container's `read`.
typedef ReadProvider = T Function<T>(ProviderListenable<T> provider);

/// Before a send relies on the picked [groupIds], reads the metadata of every
/// one of them afresh, the viewer's own groups too: the picker's list is read
/// once per connection, and the relay refuses a `g` tag for a group turned
/// off since. Returns the read's
/// verdict for each id it checked: true when the relay marks it mentionable,
/// false when not (the send keeps it as text). An id with no verdict was not
/// checked, because nothing is read for a send that names no group, or
/// offline, or when the read fails or the relay routes no group mentions; the
/// send then judges it from the groups known. A verdict is the last word,
/// over whatever the picker's list holds.
Future<Map<String, bool>> readNamedGroups(
  ReadProvider read,
  Iterable<String> groupIds,
) async {
  final ids = groupIds.toSet();
  if (ids.isEmpty) return const {};
  if (read(relaySessionProvider).status != SessionStatus.connected) {
    return const {};
  }
  try {
    final found = await read(
      _communityGroupsProvider.notifier,
    ).refreshGroups(ids);
    if (found == null) return const {};
    return {for (final id in ids) id: found.contains(id)};
  } catch (error) {
    debugPrint('[CommunityGroups] group refresh failed: $error');
    return const {};
  }
}

final _communityGroupsProvider =
    AsyncNotifierProvider<
      CommunityGroupsNotifier,
      Map<String, MentionableGroup>
    >(CommunityGroupsNotifier.new);

/// The mentionable groups in [events] by id, each group's newest relay-signed
/// metadata ([author]) and no other.
Map<String, MentionableGroup> mentionableGroupsFromEvents(
  Iterable<NostrEvent> events,
  String author,
) {
  final newest = <String, NostrEvent>{};
  for (final event in events) {
    final id = event.getTagValue('d');
    if (event.kind != 39000 || event.pubkey != author || id == null) continue;
    final seen = newest[id];
    if (seen == null || event.createdAt > seen.createdAt) newest[id] = event;
  }
  return {
    for (final group in [
      for (final event in newest.values) ?mentionableGroupFromEvent(event),
    ])
      group.id: group,
  };
}

/// The mentionable groups for the picker, chips and sends: the community's
/// ([CommunityGroupsNotifier]), the viewer's own among them. Whether they are
/// known is [communityGroupsSettledProvider]'s to say.
final mentionableGroupsProvider =
    Provider<AsyncValue<Map<String, MentionableGroup>>>(
      (ref) => AsyncData(
        mentionableGroupsById(
          ref.watch(_communityGroupsProvider).value?.values ??
              const <MentionableGroup>[],
        ),
      ),
    );

/// Whether the last read of the community's mentionable groups failed, while
/// it is retried too: the picker says so and offers [retryMentionableGroups]
/// rather than showing the groups it has, or none, as all there are.
final mentionableGroupsFailedProvider = Provider<bool>(
  // A relay that offers no groups has no list to have failed.
  (ref) =>
      ref.watch(mentionableGroupsEnabledProvider) &&
      (ref.watch(_communityGroupsProvider).hasError ||
          ref.watch(_directoryFailedProvider)),
);

/// Reads the community's mentionable groups again, after a failed read.
void retryMentionableGroups(WidgetRef ref) =>
    ref.invalidate(_communityGroupsProvider);

/// Whether the full read of the community's mentionable groups has answered
/// (not still being read, nor failed, whatever lookups of single groups have
/// put in the cache since): only then is a group missing from
/// [mentionableGroupsProvider] known to be gone.
final communityGroupsSettledProvider = Provider<bool>((ref) {
  final community = ref.watch(_communityGroupsProvider);
  return ref.watch(_discoveryProvider) &&
      community.hasValue &&
      !community.isLoading &&
      !community.hasError;
});
