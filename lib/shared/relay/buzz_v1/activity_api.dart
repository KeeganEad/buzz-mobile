/// The relay's private activity and read-state API, `/buzz/v1` version 2
/// (block/buzz `docs/buzz-v1-activity.md`). Wire shapes and parsing only:
/// `activity_client.dart` signs and sends them.
library;

/// The only contract this client speaks. A relay advertising another version
/// shows no relay read state, as the contract asks.
const buzzV1Version = 2;

/// Requests are signed for and sent to exactly this prefix, so a relay that
/// advertises another one fails closed.
const buzzV1BasePath = '/buzz/v1';

/// Rows asked for per page. The contract's maximum, as a whole-list view uses.
const activityPageLimit = 500;

/// The most intents one `POST /me/read-state` carries.
const activityMaxIntents = 100;

/// Only a document can confirm absence and retire pending edits.
bool discoverBuzzV1(Object? info) {
  if (info is! Map) throw const FormatException('Expected a NIP-11 object');
  return buzzV1Advertised(info);
}

/// Whether a NIP-11 document advertises this contract: `buzz_v1` with
/// version 2 at `/buzz/v1`. Anything else, absent included, means the relay
/// keeps no read state this client can use.
bool buzzV1Advertised(Object? info) {
  if (info is! Map) return false;
  final descriptor = info['buzz_v1'];
  return descriptor is Map &&
      descriptor['version'] == buzzV1Version &&
      descriptor['base_path'] == buzzV1BasePath;
}

/// Whether a NIP-11 document lists `buzz-v1-follow-sync`: the relay takes a
/// dated `set_follow` and serves `/me/follows`.
bool followSyncAdvertised(Object? info) {
  final extensions = info is Map ? info['supported_extensions'] : null;
  return extensions is List && extensions.contains('buzz-v1-follow-sync');
}

/// A migration may seed mute state without overwriting an explicit choice.
bool carryStateAdvertised(Object? info) {
  final extensions = info is Map ? info['supported_extensions'] : null;
  return extensions is List && extensions.contains('buzz-v1-carry-state');
}

/// Who signs the read-state signal, by which the relay tells a person's
/// connections that another of their devices changed read state: the relay's
/// own key, or null when its NIP-11 document lists no signal or no key.
String? buzzV1SignalAuthor(Object? info) {
  if (info is! Map) return null;
  final extensions = info['supported_extensions'];
  final self = info['self'];
  return extensions is List &&
          extensions.contains('buzz-v1-read-state-signal') &&
          self is String &&
          _hex.hasMatch(self)
      ? self
      : null;
}

enum ActivityRowKind { channel, dm, solo, thread }

/// One conversation or thread. The preview keeps only its id, author and
/// time: its text is never parsed or saved by this client.
class ActivityRow {
  const ActivityRow({
    required this.kind,
    required this.id,
    required this.channelId,
    required this.at,
    required this.unread,
    required this.muted,
    this.rootId,
    this.preview,
  });

  final ActivityRowKind kind;
  final String id;
  final String channelId;
  final String? rootId;

  /// The relay's arrival time of the preview message, in Unix seconds.
  final int at;
  final ActivityPreview? preview;
  final bool unread;
  final bool muted;

  /// The key rows are replaced by, `(kind, id)` as the contract says.
  String get key => activityRowKey(kind, id);

  @override
  bool operator ==(Object other) =>
      other is ActivityRow &&
      other.kind == kind &&
      other.id == id &&
      other.channelId == channelId &&
      other.rootId == rootId &&
      other.at == at &&
      other.preview == preview &&
      other.unread == unread &&
      other.muted == muted;

  @override
  int get hashCode =>
      Object.hash(kind, id, channelId, rootId, at, preview, unread, muted);

  /// Back in the relay's shape, so a saved list is parsed again exactly as
  /// a relay page is.
  Map<String, Object?> toWire() => {
    'kind': kind.name,
    'id': id,
    'channel_id': channelId,
    'root_id': ?rootId,
    'at': at,
    'preview': preview?.toWire(),
    'unread': unread,
    'state': muted ? 'muted' : 'default',
  };
}

String activityRowKey(ActivityRowKind kind, String id) => '${kind.name}:$id';

class ActivityPreview {
  const ActivityPreview({
    required this.id,
    required this.pubkey,
    required this.createdAt,
  });

  final String id;
  final String pubkey;

  /// The author's time, for display only.
  final int createdAt;

  @override
  bool operator ==(Object other) =>
      other is ActivityPreview &&
      other.id == id &&
      other.pubkey == pubkey &&
      other.createdAt == createdAt;

  @override
  int get hashCode => Object.hash(id, pubkey, createdAt);

  Map<String, Object?> toWire() => {
    'id': id,
    'pubkey': pubkey,
    'created_at': createdAt,
  };
}

/// Unread rows of each kind over the whole list; `mention` stops at 99.
class ActivityTotals {
  const ActivityTotals({
    required this.channel,
    required this.dm,
    required this.solo,
    required this.thread,
    required this.mention,
  });

  final int channel;
  final int dm;
  final int solo;
  final int thread;
  final int mention;

  Map<String, int> toWire() => {
    'channel': channel,
    'dm': dm,
    'solo': solo,
    'thread': thread,
    'mention': mention,
  };
}

class ActivityPage {
  const ActivityPage({
    required this.rows,
    required this.removed,
    this.totals,
    this.next,
    this.marker,
    this.reset = false,
    this.unchangedFollows,
  });

  final List<ActivityRow> rows;

  /// Keys of conversations left and threads taken off the list.
  final List<String> removed;

  /// Null when the read found no change: keep the totals already held.
  final ActivityTotals? totals;
  final String? next;
  final String? marker;

  /// The marker is too old or too much changed: read page one again.
  final bool reset;

  /// A relay guarantee for the interval (after, next] of a since read.
  final ({int after, int next})? unchangedFollows;
}

/// A page, row or response this client cannot read. Skipping a malformed
/// row while the marker moves on would lose that change for good, so the
/// whole read fails instead.
class ActivityFormatException extends FormatException {
  const ActivityFormatException() : super('Relay read state is malformed');
}

final _hex = RegExp(r'^[0-9a-f]{64}$');
final _channel = RegExp(r'^[a-zA-Z0-9_-]{1,128}$');
final _cursor = RegExp(r'^[A-Za-z0-9_-]{1,512}$');
final _marker = RegExp(r'^[0-9]+[.][0-9]+$');

/// Match the relay's two nonnegative signed 64-bit fields without
/// interpreting or rewriting their values.
bool validActivityMarker(String value) =>
    value.length <= 64 &&
    _marker.hasMatch(value) &&
    value.split('.').every((field) => int.tryParse(field) != null);

bool _matches(Object? value, RegExp pattern) =>
    value is String && pattern.hasMatch(value);

bool _whole(Object? value) => value is int && value >= 0;

ActivityRowKind? _kind(Object? value) {
  for (final kind in ActivityRowKind.values) {
    if (kind.name == value) return kind;
  }
  return null;
}

/// A row's preview: null when it has none; throws when it is malformed.
ActivityPreview? _preview(Object? raw) {
  if (raw == null) return null;
  if (raw is! Map ||
      !_matches(raw['id'], _hex) ||
      !_matches(raw['pubkey'], _hex) ||
      !_whole(raw['created_at'])) {
    throw const ActivityFormatException();
  }
  return ActivityPreview(
    id: raw['id'] as String,
    pubkey: raw['pubkey'] as String,
    createdAt: raw['created_at'] as int,
  );
}

/// One row, or null for a well-formed row of a kind this client doesn't
/// know, which the contract says to ignore. Throws for a malformed row.
ActivityRow? parseActivityRow(Object? raw) {
  if (raw is! Map || raw['kind'] is! String) {
    throw const ActivityFormatException();
  }
  final kind = _kind(raw['kind']);
  if (kind == null) return null;
  final id = raw['id'];
  final thread = kind == ActivityRowKind.thread;
  final channelId = thread ? raw['channel_id'] : id;
  final state = raw['state'];
  final valid =
      _matches(id, thread ? _hex : _channel) &&
      _matches(channelId, _channel) &&
      (!thread || raw['root_id'] == id) &&
      _whole(raw['at']) &&
      raw['unread'] is bool &&
      (state == 'default' || state == 'muted');
  if (!valid) throw const ActivityFormatException();
  return ActivityRow(
    kind: kind,
    id: id as String,
    channelId: channelId as String,
    rootId: thread ? id : null,
    at: raw['at'] as int,
    preview: _preview(raw['preview']),
    unread: raw['unread'] as bool,
    muted: state == 'muted',
  );
}

String? _token(Object? value, RegExp pattern) {
  if (value == null) return null;
  if (!_matches(value, pattern)) throw const ActivityFormatException();
  return value as String;
}

const _totalKinds = ['channel', 'dm', 'solo', 'thread', 'mention'];

ActivityTotals? _totals(Object? raw) {
  if (raw == null) return null;
  if (raw is! Map || !_totalKinds.every((kind) => _whole(raw[kind]))) {
    throw const ActivityFormatException();
  }
  return ActivityTotals(
    channel: raw['channel'] as int,
    dm: raw['dm'] as int,
    solo: raw['solo'] as int,
    thread: raw['thread'] as int,
    mention: raw['mention'] as int,
  );
}

/// Removed entries as row keys. A well-formed entry of an unknown kind is
/// skipped; anything else malformed fails the read, as a row does.
List<String> _removed(Object? raw) {
  if (raw == null) return const [];
  if (raw is! List) throw const ActivityFormatException();
  final keys = <String>[];
  for (final entry in raw) {
    if (entry is! Map || entry['kind'] is! String) {
      throw const ActivityFormatException();
    }
    final kind = _kind(entry['kind']);
    if (kind == null) continue;
    final id = entry['id'];
    if (!_matches(id, kind == ActivityRowKind.thread ? _hex : _channel)) {
      throw const ActivityFormatException();
    }
    keys.add(activityRowKey(kind, id as String));
  }
  return keys;
}

/// A `GET /me/activity` response, or a saved list in the same shape.
ActivityPage parseActivityPage(Object? raw) {
  if (raw is! Map || raw['rows'] is! List) {
    throw const ActivityFormatException();
  }
  final marker = _token(raw['marker'], _marker);
  if (marker != null && !validActivityMarker(marker)) {
    throw const ActivityFormatException();
  }
  final reset = raw['reset'];
  if (reset != null && reset is! bool) throw const ActivityFormatException();
  return ActivityPage(
    rows: [for (final value in raw['rows'] as List) ?parseActivityRow(value)],
    removed: _removed(raw['removed']),
    totals: _totals(raw['totals']),
    next: _token(raw['next'], _cursor),
    marker: marker,
    reset: reset == true,
    unchangedFollows: switch (raw['follow_changes']) {
      {'changed': false, 'after': int after, 'next': int next}
          when reset != true &&
              raw['next'] == null &&
              after >= 0 &&
              next >= after =>
        (after: after, next: next),
      _ => null,
    },
  );
}

/// The path and query of one list read: page one (or the page after
/// [before]), or what changed since [since]. The relay takes one or the
/// other, never both.
String activityQuery({String? since, String? before}) {
  if (since != null && before != null) {
    throw ArgumentError('since and before do not combine');
  }
  final query = since != null
      ? {'since': since}
      : {'limit': '$activityPageLimit', 'before': ?before};
  return Uri(path: '/me/activity', queryParameters: query).toString();
}

/// What a thread's follow is on the relay: `auto` when the person reset it.
enum RelayFollowState { followed, unfollowed, auto }

/// One thread the person followed, unfollowed or reset, and when, in Unix
/// seconds: 0 when the relay has no time for it.
class RelayFollow {
  const RelayFollow({
    required this.channelId,
    required this.rootId,
    required this.follow,
    required this.at,
  });

  final String channelId;
  final String rootId;
  final RelayFollowState follow;
  final int at;
}

/// One `GET /me/follows` page.
class FollowPage {
  const FollowPage({
    required this.follows,
    required this.next,
    required this.more,
    required this.reset,
  });

  final List<RelayFollow> follows;

  /// Where the next read continues: the next page, or later changes.
  final int next;
  final bool more;

  /// The relay never reached the position asked for: read from the start.
  final bool reset;
}

RelayFollow _follow(Object? raw) {
  final follow = raw is Map
      ? RelayFollowState.values.asNameMap()[raw['follow']]
      : null;
  if (raw is! Map ||
      follow == null ||
      !_matches(raw['channel_id'], _channel) ||
      !_matches(raw['root_id'], _hex) ||
      !_whole(raw['at'])) {
    throw const ActivityFormatException();
  }
  return RelayFollow(
    channelId: raw['channel_id'] as String,
    rootId: raw['root_id'] as String,
    follow: follow,
    at: raw['at'] as int,
  );
}

/// A `GET /me/follows` response. A malformed follow fails the page, since
/// [FollowPage.next] would move past that change.
FollowPage parseFollowPage(Object? raw) {
  if (raw is! Map ||
      raw['follows'] is! List ||
      (raw['follows'] as List).length > activityPageLimit ||
      !_whole(raw['next']) ||
      raw['more'] is! bool ||
      raw['reset'] is! bool) {
    throw const ActivityFormatException();
  }
  return FollowPage(
    follows: [for (final value in raw['follows'] as List) _follow(value)],
    next: raw['next'] as int,
    more: raw['more'] as bool,
    reset: raw['reset'] as bool,
  );
}

/// The path and query of one follows read.
String followsQuery(int after) =>
    '/me/follows?after=$after&limit=$activityPageLimit';

enum ReadIntentType {
  markThrough,
  markRead,
  markUnread,
  carryUnread,
  carryState,
  setState,
  setFollow,
}

/// One `POST /me/read-state` intent. A target without [rootId] is the
/// channel timeline; with it, that thread.
class ReadIntent {
  const ReadIntent._(
    this.type,
    this.channelId, {
    this.rootId,
    this.messageId,
    this.muted,
    this.follow,
    this.at,
  });

  /// Moves the read position forward to [messageId] and clears a manual
  /// unread.
  const ReadIntent.markThrough(
    String channelId,
    String messageId, {
    String? rootId,
  }) : this._(
         ReadIntentType.markThrough,
         channelId,
         rootId: rootId,
         messageId: messageId,
       );

  /// Reads one message without moving the position.
  const ReadIntent.markRead(
    String channelId,
    String messageId, {
    String? rootId,
  }) : this._(
         ReadIntentType.markRead,
         channelId,
         rootId: rootId,
         messageId: messageId,
       );

  /// Flags the scope unread, or with [messageId] marks it unread from there.
  const ReadIntent.markUnread(
    String channelId, {
    String? rootId,
    String? messageId,
  }) : this._(
         ReadIntentType.markUnread,
         channelId,
         rootId: rootId,
         messageId: messageId,
       );

  /// The one-time NIP-RS carryover for a scope.
  const ReadIntent.carryUnread(String channelId, {String? rootId})
    : this._(ReadIntentType.carryUnread, channelId, rootId: rootId);

  const ReadIntent.carryState(String channelId, {required bool muted})
    : this._(ReadIntentType.carryState, channelId, muted: muted);

  const ReadIntent.setState(
    String channelId, {
    required bool muted,
    String? rootId,
  }) : this._(ReadIntentType.setState, channelId, rootId: rootId, muted: muted);

  /// Follows or unfollows a thread, as chosen at [at] in Unix seconds: a
  /// newer choice the relay has stands.
  const ReadIntent.setFollow(
    String channelId,
    String rootId, {
    required bool follow,
    required int at,
  }) : this._(
         ReadIntentType.setFollow,
         channelId,
         rootId: rootId,
         follow: follow,
         at: at,
       );

  final ReadIntentType type;
  final String channelId;
  final String? rootId;
  final String? messageId;
  final bool? muted;
  final bool? follow;
  final int? at;

  static const _wireTypes = {
    ReadIntentType.markThrough: 'mark_through',
    ReadIntentType.markRead: 'mark_read',
    ReadIntentType.markUnread: 'mark_unread',
    ReadIntentType.carryUnread: 'carry_unread',
    ReadIntentType.carryState: 'carry_state',
    ReadIntentType.setState: 'set_state',
    ReadIntentType.setFollow: 'set_follow',
  };

  Map<String, Object?> toWire() => {
    'type': _wireTypes[type],
    'target': {'channel_id': channelId, 'root_id': ?rootId},
    'message_id': ?messageId,
    if (muted != null) 'state': muted! ? 'muted' : 'default',
    if (follow != null) 'follow': follow! ? 'followed' : 'unfollowed',
    'at': ?at,
  };
}

enum IntentOutcome { applied, blocked, invalid, unknown }

class IntentResponse {
  const IntentResponse(
    this.outcomes,
    this.rows, [
    this.follows = const [],
    this.signal,
  ]);

  /// Content of the signal reserved for this write alone, with intact rows.
  final String? signal;

  /// One per intent, in request order.
  final List<IntentOutcome> outcomes;

  /// The applied targets' rows as the relay now has them, when it sent them.
  final List<ActivityRow> rows;

  /// What each thread an applied `set_follow` named is now.
  final List<RelayFollow> follows;
}

/// The relay sends each outcome as `{"status": ...}`; anything else, a bare
/// string included, is unreadable and so [IntentOutcome.unknown].
IntentOutcome _outcome(Object? value) {
  final status = value is Map ? value['status'] : null;
  return switch (status) {
    'applied' => IntentOutcome.applied,
    'blocked' => IntentOutcome.blocked,
    'invalid' => IntentOutcome.invalid,
    _ => IntentOutcome.unknown,
  };
}

/// Outcomes in request order. A missing or unreadable outcome is
/// [IntentOutcome.unknown], which the caller retries with the same operands.
/// Echoed rows are only a hint, so a malformed one is skipped here.
IntentResponse parseIntentResponse(Object? raw, int count) {
  final body = raw is Map ? raw : const {};
  final listed = body['outcomes'] is List ? body['outcomes'] as List : const [];
  // More outcomes than intents can't be matched by position: trust none.
  final values = listed.length > count ? const [] : listed;
  final rows = <ActivityRow>[];
  for (final value in body['rows'] is List ? body['rows'] as List : const []) {
    try {
      if (parseActivityRow(value) case final row?) rows.add(row);
    } on ActivityFormatException {
      continue;
    }
  }
  final follows = <RelayFollow>[];
  final named = body['follows'] is List ? body['follows'] as List : const [];
  for (final value in named.take(count)) {
    try {
      follows.add(_follow(value));
    } on ActivityFormatException {
      continue;
    }
  }
  final signal = body['signal'];
  return IntentResponse(
    [
      for (var i = 0; i < count; i++)
        _outcome(i < values.length ? values[i] : null),
    ],
    rows,
    follows,
    signal is String &&
            signal.isNotEmpty &&
            signal.length <= 256 &&
            body['rows'] is List &&
            rows.length == (body['rows'] as List).length
        ? signal
        : null,
  );
}
