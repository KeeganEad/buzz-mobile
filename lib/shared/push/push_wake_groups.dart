import 'dart:convert';

import '../relay/nostr_models.dart';
import 'push_subscription.dart';
import 'push_wake_eligibility.dart';

/// Most of the viewer's group join and leave notices one wake reads. A
/// group whose last notice is older is not known to the wake.
const pushWakeMaxGroupNotices = 500;

/// Most groups one wake reads metadata or members for.
const pushWakeMaxGroups = 100;

/// What a push wake knows about the viewer's groups: a message that
/// mentions one of its mentionable groups (`["g", <group id>]`) notifies the
/// viewer as a `p` tag does, from the time it joined, so the wake can find
/// and show it.
///
/// The relay works out who a group mention notifies and wakes the phone
/// through its ordinary `p` leases; the wake then has to find the message,
/// which carries no `p` tag for the viewer. A relay without group mentions
/// marks no group mentionable, so the wake finds none and nothing changes.
///
/// Read in steps: the viewer's join and leave notices say which groups it is
/// in and since when ([joined]); those groups' metadata says which are
/// mentionable ([mentionable]); and for the group-tagged messages a wake
/// found, the groups' members count who each message reaches.
class PushWakeGroups {
  /// The groups the viewer is in, each with the time it joined (Unix
  /// seconds), from its newest join notice.
  final Map<String, int> joined;

  /// Which of [joined] are mentionable, once their metadata was read.
  final Set<String> mentionable;

  const PushWakeGroups({this.joined = const {}, this.mentionable = const {}});

  static const none = PushWakeGroups();

  /// Whether there are groups to look for mentions of. Before the metadata
  /// is read, any group the viewer is in might be mentionable.
  bool get hasCandidates => joined.isNotEmpty;

  /// Whether [event] names one of the viewer's groups, whatever its time:
  /// what a group query's wire filter matches.
  bool names(NostrEvent event) => event.tags.any(
    (tag) => tag.length >= 2 && tag[0] == 'g' && joined.containsKey(tag[1]),
  );

  /// Whether [event] mentions one of the viewer's mentionable groups at or
  /// after the viewer joined it.
  bool mentions(NostrEvent event) => event.tags.any(
    (tag) =>
        tag.length >= 2 &&
        tag[0] == 'g' &&
        mentionable.contains(tag[1]) &&
        event.createdAt >= joined[tag[1]]!,
  );

  /// These groups with [mentionable] set from the metadata in [events].
  PushWakeGroups withMetadata(
    Iterable<NostrEvent> events,
    PushWakeGroupAuthority authority,
  ) => PushWakeGroups(
    joined: joined,
    mentionable: pushWakeMentionableGroups(
      events,
      authority,
    ).intersection(joined.keys.toSet()),
  );
}

/// The read that says which groups the viewer is in: its group join and
/// leave notices, those [since] (Unix seconds) only when an earlier read is
/// remembered.
Map<String, dynamic> pushWakeGroupNoticeFilter(String mine, {int? since}) => {
  'kinds': [
    EventKind.memberAddedNotification,
    EventKind.memberRemovedNotification,
  ],
  '#p': [mine],
  '#t': ['group'],
  'since': ?since,
  'limit': pushWakeMaxGroupNotices,
};

/// Most of each kind of entry the group memory keeps.
const pushWakeGroupMemoryMaxEntries = 500;

/// Most bytes of group memory a wake reads; a bigger record is ignored.
const pushWakeGroupMemoryMaxBytes = 128 * 1024;

/// How long a message whose groups' reach couldn't be read waits before a
/// wake reads its rosters again.
const pushWakeUnknownRetry = Duration(minutes: 5);

/// What group mention reads remember between wakes, so a wake neither reads
/// every notice again nor the rosters of a message already judged. It belongs
/// to one viewer ([viewer]) and one relay key ([key]); another of either
/// remembers nothing:
/// - the viewer's groups ([joined]) as of [asOf], from notices the relay
///   signed with [key], which the next read continues from;
/// - the messages judged not to notify ([quiet], until they age out of every
///   read) and those whose reach couldn't be read ([unknown], until their
///   retry is due), by id, each with the time that ends it (Unix seconds).
class PushWakeGroupMemory {
  const PushWakeGroupMemory({
    required this.viewer,
    required this.key,
    this.asOf,
    this.scannedTo,
    this.joined = const {},
    this.quiet = const {},
    this.unknown = const {},
    this.pending = const {},
  });

  final String viewer;
  final String key;
  final int? asOf;

  /// Up to when group messages were read and every one judged (Unix
  /// seconds): the next read of them starts a reorder window before it. A
  /// message left unjudged holds it back to that message's time, so it is
  /// read again.
  final int? scannedTo;
  final Map<String, int> joined;
  final Map<String, int> quiet;
  final Map<String, int> unknown;

  /// The groups whose metadata and rosters the last wake needed for messages
  /// it found but couldn't judge in time, so the next wake reads them beside
  /// its first reads instead of after them.
  final Set<String> pending;

  /// [raw] as written by [toJson], when it was written for [viewer] and
  /// [key] no later than [now] (Unix seconds); otherwise, or when it doesn't
  /// read, nothing is remembered. Memory written while the clock ran fast
  /// would start the notice read in the future and skip joins, so it is
  /// dropped and the notices are read again, as a fast-clock floor is.
  factory PushWakeGroupMemory.read(
    String? raw, {
    required String viewer,
    required String key,
    required int now,
  }) {
    final none = PushWakeGroupMemory(viewer: viewer, key: key);
    // A record past its bound is not a record to trust or hold in memory.
    if (raw == null || raw.length > pushWakeGroupMemoryMaxBytes) return none;
    try {
      final json = jsonDecode(raw) as Map<String, dynamic>;
      if (json['viewer'] != viewer || json['key'] != key) return none;
      if ((json['asOf'] as int? ?? 0) > now) return none;
      Map<String, int> times(Object? value) => {
        for (final MapEntry(:key, :value)
            in (value as Map<String, dynamic>? ?? const {}).entries)
          key: value as int,
      };
      return PushWakeGroupMemory(
        viewer: viewer,
        key: key,
        asOf: json['asOf'] as int?,
        scannedTo: json['scannedTo'] as int?,
        joined: times(json['joined']),
        quiet: times(json['quiet']),
        unknown: times(json['unknown']),
        pending: {
          for (final id in json['pending'] as List<dynamic>? ?? const [])
            id as String,
        },
      );
    } on Object {
      return none;
    }
  }

  /// Whether a message's rosters need reading at [now]: not judged quiet,
  /// nor unknown with its retry still to come.
  bool undecided(String eventId, int now) =>
      !quiet.containsKey(eventId) && (unknown[eventId] ?? 0) <= now;

  /// The memory to write at [now], keeping only what can still matter, and
  /// at most [pushWakeGroupMemoryMaxEntries] of each kind: the newest joins,
  /// and the judgements that last longest.
  String toJson(int now, {int revision = 0}) {
    Map<String, int> newest(Iterable<MapEntry<String, int>> entries) => {
      for (final entry
          in (entries.toList()..sort((a, b) => b.value.compareTo(a.value)))
              .take(pushWakeGroupMemoryMaxEntries))
        entry.key: entry.value,
    };
    return jsonEncode({
      'revision': revision,
      'viewer': viewer,
      'key': key,
      'asOf': ?asOf,
      'scannedTo': ?scannedTo,
      'joined': newest(joined.entries),
      'quiet': newest(quiet.entries.where((e) => e.value > now)),
      'unknown': newest(unknown.entries.where((e) => e.value > now)),
      if (pending.isNotEmpty)
        'pending': (pending.toList()..sort()).take(pushWakeMaxGroups).toList(),
    });
  }

  PushWakeGroupMemory copyWith({
    int? asOf,
    int? scannedTo,
    Map<String, int>? joined,
    Map<String, int>? quiet,
    Map<String, int>? unknown,
    Set<String>? pending,
  }) => PushWakeGroupMemory(
    viewer: viewer,
    key: key,
    asOf: asOf ?? this.asOf,
    scannedTo: scannedTo ?? this.scannedTo,
    joined: joined ?? this.joined,
    quiet: quiet ?? this.quiet,
    unknown: unknown ?? this.unknown,
    pending: pending ?? this.pending,
  );
}

/// The revision of group memory [raw] (see [PushWakeGroupMemory.toJson]),
/// whoever and whenever it was written for, 0 for none or one written before
/// revisions. Each save writes the next, only over the revision its wake
/// last read or wrote.
int pushWakeGroupMemoryRevision(String? raw) {
  if (raw == null || raw.length > pushWakeGroupMemoryMaxBytes) return 0;
  try {
    return ((jsonDecode(raw) as Map<String, dynamic>)['revision'] as int?) ?? 0;
  } on Object {
    return 0;
  }
}

/// Who group state must come from: the relay's [key], and a valid
/// signature, checked only on the records that decide something.
class PushWakeGroupAuthority {
  final String key;
  final bool Function(NostrEvent event) verify;

  const PushWakeGroupAuthority(this.key, this.verify);

  bool signs(NostrEvent event) => event.pubkey.toLowerCase() == key;
}

/// The viewer's groups in [events], the answer to
/// [pushWakeGroupNoticeFilter]: each group it is in, with the time it joined
/// since it last left. A join notice for someone already in the group (a
/// re-add) doesn't move that time. [known] are the groups an earlier read
/// found, already checked, which these notices continue from. Notices it
/// already applied may come again (a read overlaps the last by the reorder
/// window): applied again in order, they leave the same groups.
PushWakeGroups pushWakeGroupsFromNotices(
  Iterable<NostrEvent> events,
  PushWakeGroupAuthority authority, {
  Map<String, int> known = const {},
}) {
  final notices = [
    for (final event in events)
      if ((event.kind == EventKind.memberAddedNotification ||
              event.kind == EventKind.memberRemovedNotification) &&
          event.channelId != null &&
          authority.signs(event))
        event,
  ]..sort(_noticeOrder);
  final joined = Map<String, int>.of(known);
  final unchecked = <String, NostrEvent>{};
  for (final notice in notices) {
    final id = notice.channelId!;
    if (notice.kind == EventKind.memberRemovedNotification) {
      // A leave changes membership, so it is verified too.
      if (joined.containsKey(id) && authority.verify(notice)) {
        joined.remove(id);
        unchecked.remove(id);
      }
    } else if (!joined.containsKey(id)) {
      joined[id] = notice.createdAt;
      unchecked[id] = notice;
    }
  }
  for (final MapEntry(key: id, value: notice) in unchecked.entries) {
    if (!authority.verify(notice)) joined.remove(id);
  }
  return PushWakeGroups(joined: joined);
}

/// Oldest first; at the same second a leave before a join, so the order is
/// the same on every run and on both platforms.
int _noticeOrder(NostrEvent a, NostrEvent b) {
  final time = a.createdAt.compareTo(b.createdAt);
  return time != 0 ? time : b.kind.compareTo(a.kind);
}

/// Each group in [events] (kind 39000) whose newest metadata the relay
/// signed, and whether it is mentionable now.
Map<String, bool> _groupMetadata(
  Iterable<NostrEvent> events,
  PushWakeGroupAuthority authority,
) {
  final newest = _newestBy(
    events.where((event) => event.kind == 39000 && authority.signs(event)),
  );
  return {
    for (final MapEntry(key: id, value: event) in newest.entries)
      if (authority.verify(event)) id: _mentionable(event),
  };
}

/// The groups in [events] (kind 39000) that are mentionable now, from each
/// group's newest metadata.
Set<String> pushWakeMentionableGroups(
  Iterable<NostrEvent> events,
  PushWakeGroupAuthority authority,
) => {
  for (final MapEntry(key: id, value: on) in _groupMetadata(
    events,
    authority,
  ).entries)
    if (on) id,
};

/// The groups whose metadata the relay signed in [events], mentionable or
/// not. A group missing here is unknown, not unmentionable.
Set<String> pushWakeDescribedGroups(
  Iterable<NostrEvent> events,
  PushWakeGroupAuthority authority,
) => _groupMetadata(events, authority).keys.toSet();

Map<String, NostrEvent> _newestBy(Iterable<NostrEvent> events) {
  final newest = <String, NostrEvent>{};
  for (final event in events) {
    final id = event.getTagValue('d');
    if (id == null) continue;
    final seen = newest[id];
    if (seen == null || event.createdAt > seen.createdAt) newest[id] = event;
  }
  return newest;
}

/// The viewer's groups a wake reads metadata and mentions for: at most
/// [pushWakeMaxGroups], the newest joins first.
List<String> pushWakeGroupIds(PushWakeGroups groups) {
  final entries = groups.joined.entries.toList()
    ..sort((a, b) => b.value.compareTo(a.value));
  return [for (final entry in entries.take(pushWakeMaxGroups)) entry.key]
    ..sort();
}

/// The read of the metadata of the viewer's groups.
Map<String, dynamic> pushWakeGroupMetadataFilter(PushWakeGroups groups) {
  final ids = pushWakeGroupIds(groups);
  return {
    'kinds': [39000],
    '#d': ids,
    '#t': ['group'],
    'limit': ids.length,
    // As the messages beside it are read, so a group's metadata isn't
    // missing from an answer that has its messages.
    'consistency': 'strong',
  };
}

bool _mentionable(NostrEvent event) {
  String? type;
  var flag = false;
  var handle = false;
  for (final tag in event.tags) {
    if (tag.isEmpty) continue;
    switch (tag[0]) {
      case 't' when tag.length >= 2 && type == null:
        type = tag[1];
      case 'mentionable' when tag.length == 1:
        flag = true;
      case 'handle' when tag.length >= 2 && tag[1].isNotEmpty:
        handle = true;
      case 'archived' when tag.length >= 2 && tag[1] == 'true':
        return false;
    }
  }
  return type == 'group' && flag && handle;
}

/// Whether [subscription] is a mention lease: it selects messages that tag
/// [mine], outside any particular conversation. Only these find group
/// mentions, so a group mention keeps its mention category.
bool pushWakeIsMentionLease(BuzzPushSubscription subscription, String mine) {
  final filter = subscription.filter;
  return filter.hTags == null &&
      (filter.pTags?.any((key) => key.toLowerCase() == mine) ?? false);
}

/// [subscription]'s query with the viewer's `#p` replaced by its groups'
/// `#g`, to find the group mentions the lease's wake was for.
Map<String, dynamic> pushWakeGroupQuery(
  BuzzPushSubscription subscription,
  PushWakeGroups groups,
) => {
  ...subscription.filter.toJson()..remove('#p'),
  '#g': pushWakeGroupIds(groups),
};

BuzzPushFilter _asMention(BuzzPushFilter filter) => BuzzPushFilter(
  kinds: filter.kinds,
  authors: filter.authors,
  eTags: filter.eTags,
);

/// Whether [event] answers [subscription]'s group query: what paging counts,
/// before the join time and the lease's ignores and limit apply.
bool pushWakeGroupQueryMatches(
  BuzzPushSubscription subscription,
  NostrEvent event,
  PushWakeGroups groups,
) =>
    groups.names(event) &&
    pushFilterMatches(_asMention(subscription.filter), event);

/// Whether the mention lease [subscription] selects [event] as a group
/// mention, whichever groups it names: it names one, and the lease's filter
/// and ignore filters apply as they do to a `p` mention. The group stage
/// adds the viewer's groups ([pushWakeGroupMatches]); the app, which sees the
/// message live, records it as shown on this alone, so a later wake never
/// notifies for it.
bool pushWakeGroupLeaseSelects(
  BuzzPushSubscription subscription,
  NostrEvent event,
) =>
    pushWakeMentionedGroups([event]).isNotEmpty &&
    pushFilterMatches(_asMention(subscription.filter), event) &&
    !subscription.ignore.any((ignore) => pushFilterMatches(ignore, event));

/// Whether the mention lease [subscription] selects [event] as a mention of
/// one of the viewer's mentionable [groups] ([pushWakeGroupLeaseSelects]).
/// Its `p_tags_max` is checked by [pushWakeWithinReach], as for every
/// message that names a group.
bool pushWakeGroupMatches(
  BuzzPushSubscription subscription,
  NostrEvent event,
  PushWakeGroups groups,
) => groups.mentions(event) && pushWakeGroupLeaseSelects(subscription, event);

/// The groups [events] mention, for reading their members.
Set<String> pushWakeMentionedGroups(Iterable<NostrEvent> events) => {
  for (final event in events)
    for (final tag in event.tags)
      if (tag.length >= 2 && tag[0] == 'g' && tag[1].isNotEmpty) tag[1],
};

/// The read of the metadata and members of [ids] (at most
/// [pushWakeMaxGroups]): which of them count, and who is in them.
List<Map<String, dynamic>> pushWakeGroupReachFilters(Iterable<String> ids) {
  final list = (ids.toList()..sort()).take(pushWakeMaxGroups).toList();
  return [
    for (final kind in [39000, 39002])
      {
        'kinds': [kind],
        '#d': list,
        '#t': ['group'],
        'limit': list.length,
      },
  ];
}

/// Who the groups a message names reach, the answer to
/// [pushWakeGroupReachFilters]: which groups' metadata was read
/// ([described]), which of those are mentionable now, and the members of
/// those whose roster was read.
typedef PushWakeGroupReach = ({
  Set<String> described,
  Set<String> mentionable,
  Map<String, Set<String>> members,
});

PushWakeGroupReach pushWakeGroupReach(
  Iterable<NostrEvent> events,
  PushWakeGroupAuthority authority,
) {
  final metadata = _groupMetadata(events, authority);
  final mentionable = {
    for (final MapEntry(key: id, value: on) in metadata.entries)
      if (on) id,
  };
  final rosters = _newestBy(
    events.where(
      (event) =>
          event.kind == 39002 &&
          authority.signs(event) &&
          mentionable.contains(event.getTagValue('d')),
    ),
  );
  return (
    described: metadata.keys.toSet(),
    mentionable: mentionable,
    members: {
      for (final MapEntry(key: id, value: roster) in rosters.entries)
        if (authority.verify(roster))
          id: {
            for (final tag in roster.tags)
              if (tag.length >= 2 && tag[0] == 'p') tag[1].toLowerCase(),
          },
    },
  );
}

/// What a group-only match comes to once its groups' reach is read.
enum PushWakeGroupVerdict {
  /// It shows.
  notify,

  /// It is known not to notify: past the lease's limit, say.
  quiet,

  /// What would decide it couldn't be read, so the wake can't say.
  unknown,
}

/// What the mention lease [subscription]'s group-only match of [event] comes
/// to, given [reach], the named groups' newest metadata and rosters.
///
/// It notifies [mine] only through a named group it is in by [groups] from
/// before the message, that is still mentionable, and whose newest roster
/// still lists it: a member who left since, or a group whose mentions were
/// turned off, isn't notified.
///
/// As the relay counts against the lease's `p_tags_max` (block/buzz
/// `push_runtime.rs`, `Recipients`): the event's `p` tags without a workflow
/// owner attribution ([pushWakePTagCount]), plus each member of a mentionable
/// group it names who is neither its author nor already tagged. A group whose
/// metadata says it isn't mentionable now reaches nobody.
///
/// People known to be reached already past the limit make it
/// [PushWakeGroupVerdict.quiet], as does no named group that could notify
/// [mine]. Otherwise a named group whose reach wasn't read (no metadata, or no
/// roster for a mentionable one) makes it [PushWakeGroupVerdict.unknown].
PushWakeGroupVerdict pushWakeGroupVerdict(
  BuzzPushSubscription subscription,
  NostrEvent event,
  PushWakeGroups groups,
  PushWakeGroupReach reach, {
  required String mine,
}) {
  final named = {
    for (final tag in event.tags)
      if (tag.length >= 2 && tag[0] == 'g') tag[1],
  };
  final author = event.pubkey.toLowerCase();
  final tagged = pushWakeMentionedReaders(event);
  // Group members the `p` tags don't already name; never the author, whom
  // writing to a group doesn't mention.
  final members = <String>{};
  var unread = false;
  // Whether a group notifies [mine], or might once its reach is read.
  var lists = false;
  var mightList = false;
  for (final id in named) {
    final joinedAt = groups.joined[id];
    final member = joinedAt != null && event.createdAt >= joinedAt;
    if (!reach.described.contains(id)) {
      unread = true;
      mightList |= member;
    } else if (reach.mentionable.contains(id)) {
      final roster = reach.members[id];
      if (roster == null) {
        unread = true;
        mightList |= member;
      } else {
        lists |= member && roster.contains(mine);
        members.addAll(
          roster.where((key) => key != author && !tagged.contains(key)),
        );
      }
    }
  }
  final maximum = subscription.suppress?.pTagsMax;
  if (maximum != null && pushWakePTagCount(event) + members.length > maximum) {
    return PushWakeGroupVerdict.quiet;
  }
  if (!lists) {
    return mightList
        ? PushWakeGroupVerdict.unknown
        : PushWakeGroupVerdict.quiet;
  }
  return unread ? PushWakeGroupVerdict.unknown : PushWakeGroupVerdict.notify;
}
