import 'dart:async';
import 'dart:io';
import 'dart:math' show Random;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// How far before the newest shown message a message may be and still be
/// shown. Wakes can be handled out of order, and the relay accepts a
/// `created_at` up to 15 minutes off, so a new message can carry an earlier
/// time than one already shown. Anything older is history. This is the same
/// window the iOS notification cache uses (`presentationReorderWindow`).
const shownMessageReorderWindow = Duration(minutes: 15);

/// How long a group mention's shown marker is kept: the longest look-back a
/// group mention read has, which is how long the relay keeps a wake
/// deliverable after its message was sent (`EVENT_USEFUL_SECS` in the relay's
/// push runtime).
const shownMessageRetention = Duration(hours: 1);

/// Where a community's group mention reads start, from
/// [ShownMessageStore.groupProgress]: the time push was last set up or turned
/// back on ([floor]), which no shown message moves.
typedef ShownGroupProgress = ({DateTime? floor});

/// Starts [communityId]'s shown-message record at the time its push is set
/// up, so a wake that comes long afterwards fetches from there and not only
/// from its last 15 minutes. With [restart], as when the user turns push back
/// on, it starts the record afresh even when one exists, so the first wake
/// doesn't reach back into the time push was off. Either way it writes the
/// floor group mention reads never reach back before. On iOS only the floor
/// is used: the app exports it to the notification extension in its snapshot
/// (see [readPushFloors]), which keeps its own record otherwise.
Future<void> recordPushBaseline(
  Future<ShownMessageStore> Function() openStore,
  String communityId, {
  bool restart = false,
  DateTime Function()? now,
}) async {
  Future<void> record() async => (await openStore()).recordBaseline(
    communityId,
    (now ?? DateTime.now)(),
    restart: restart,
  );
  switch (defaultTargetPlatform) {
    case TargetPlatform.android:
      await record();
    case TargetPlatform.iOS:
      // Only the floor of group mention reads, which the extension then
      // takes from its own first push instead, so slow or failing storage
      // never holds up push.
      try {
        await record().timeout(const Duration(seconds: 2));
      } on Object catch (error) {
        debugPrint('Push floor not recorded: $error');
      }
    default:
      return;
  }
}

/// Each of [communityIds]' floors, the time push was last turned on for it
/// (see [ShownGroupProgress]), for those that have one. A record that can't
/// be read gives none.
Future<Map<String, DateTime>> readPushFloors(
  ShownMessageStore store,
  Iterable<String> communityIds,
) async {
  final floors = <String, DateTime>{};
  for (final id in communityIds) {
    final floor = await store
        .groupProgress(id)
        .then<DateTime?>((progress) => progress.floor)
        .catchError((Object _) => null);
    if (floor != null) floors[id] = floor;
  }
  return floors;
}

/// The newest time recorded for a community, and whether that is only the
/// baseline enrollment set, with no shown message at or after it.
typedef ShownRecordNewest = ({DateTime at, bool baseline});

/// The record of messages already shown in a notification, or seen in the
/// app, so later wakes don't notify for them again.
///
/// The background wake handler and the foreground app both write it, from
/// different isolates and possibly different processes, so [claim] must be
/// atomic: of any number of concurrent claims for one message, exactly one
/// returns true, and none does once [recordShown] has recorded it.
///
/// Group mentions, which no ordinary read returns, keep their own record
/// apart: an ordinary claim or record never counts or removes one, and a group
/// mention's never counts or removes an ordinary one. Each path checks the
/// other's record for the message before it claims, so a message shown either
/// way isn't shown again the other way.
abstract interface class ShownMessageStore {
  /// The newest time among the messages recorded for [community], or null
  /// when none is. Fetches start [shownMessageReorderWindow] before it.
  ///
  /// `baseline` is true while that time is a baseline's and no shown message
  /// is as new; a tie with a shown message counts as shown.
  ///
  /// Every wake calls it first, so it may also do a bounded amount of
  /// cleanup.
  Future<ShownRecordNewest?> newestShown(String community);

  /// Starts the record of [community] at [at], when it has none: the time its
  /// push was set up, so a wake that comes long after has a start for its
  /// fetch. Without one a fetch looks back only [shownMessageReorderWindow]
  /// from the wake, and a message that arrived while the phone was unreachable
  /// longer than that would be missed.
  ///
  /// Does nothing when the community already has a record, so enrolling again
  /// never moves it, unless [restart]: then it records [at] even so, and
  /// keeps every shown message, so a message shown before is still not shown
  /// again. Neither moves [newestShown] backwards.
  Future<void> recordBaseline(
    String community,
    DateTime at, {
    bool restart = false,
  });

  /// Records [eventId] as shown and returns true, unless it is already
  /// recorded or is older than [shownMessageReorderWindow] before the newest
  /// recorded message, in which case it returns false and the caller must not
  /// notify.
  ///
  /// Either way the caller fetched the message, so the first claim for it
  /// moves [newestShown] up to its time, capped at the present then. A claim
  /// lost to [recordShown] still advances the next fetch past what the app
  /// already received, and a later claim for the same message moves nothing.
  ///
  /// Callers claim before they post, so a message is posted at most once. If
  /// posting then fails, the message is not offered again, which is better
  /// than repeating it. For the same reason, a caller that stops waiting for a
  /// claim must report it as lost (`PushWakeResult.unreported`), even though
  /// the claim may yet return false and cost only a needless fallback.
  ///
  /// A [groupMention] claim is the group mention reads' own, in their own
  /// record: it isn't held to the reorder window of other messages (the group
  /// reads keep their own start, [groupProgress]) and doesn't move
  /// [newestShown].
  Future<bool> claim(
    String community,
    String eventId,
    DateTime createdAt, {
    bool groupMention = false,
  });

  /// What a group mention read starts from: see [ShownGroupProgress]. It may
  /// also do a bounded amount of cleanup of the group mentions' record.
  Future<ShownGroupProgress> groupProgress(String community);

  /// Whether [eventId], created at [createdAt], is already recorded as shown
  /// either way. A read only: it records nothing. A group read asks it before
  /// reading what a message needs to be decided, so a message already shown
  /// costs no further reads.
  Future<bool> isShown(String community, String eventId, DateTime createdAt);

  /// What group mention reads remembered for [community] at the last wake
  /// that read them (the viewer's groups, and the verdicts on messages that
  /// didn't show), as [writeGroupMemory] saved it, or null when there is none
  /// or it can't be read. The wake owns its format.
  Future<String?> readGroupMemory(String community);

  /// Saves [memory] for [readGroupMemory], replacing what was there. With
  /// [replaces], only when it says yes to what is there, read under the same
  /// lock as the write, so no other write lands between the two.
  Future<void> writeGroupMemory(
    String community,
    String memory, {
    bool Function(String? current)? replaces,
  });

  /// Records [eventId] as shown, so no later [claim] for it wins, and touches
  /// nothing else. The app calls it for each message it receives live, which
  /// says nothing about the messages before it, so unlike [claim] it never
  /// moves [newestShown]: a wake still fetches what the app never received.
  ///
  /// With [groupMention], the message is a group mention no ordinary filter
  /// selects, recorded in the group mentions' record.
  Future<void> recordShown(
    String community,
    String eventId,
    DateTime createdAt, {
    bool groupMention = false,
  });
}

/// Opens the shown-message record that the app and background wakes share.
Future<ShownMessageStore> openShownMessageStore() async {
  final support = await getApplicationSupportDirectory();
  return DirectoryShownMessageStore(
    Directory('${support.path}/shown_messages'),
  );
}

/// A [ShownMessageStore] kept as empty marker files:
///
/// - `c-<time>-<id>`, the claim marker. Its name holds only the message's own
///   time and id, which never change, so every claim for one message names
///   the same file, and creating it exclusively is atomic across isolates and
///   processes with no lock to take. The claim that creates it wins.
///   [recordShown] creates only this marker.
/// - `w-<time>-<id>`, the watermark, kept in the `w` subdirectory so a won
///   claim can read the newest one without listing every claim marker the
///   app recorded during a long foreground session. It is written by the
///   first wake to claim the message, whether it won or lost to
///   [recordShown]: the message's time capped at the present, so a
///   future-dated message can't hold back later ones. Uncapped, its name is
///   derived from the message alone, so a later lost claim stops at it with
///   one exclusive create.
/// - `a-<time>-<id>`, written only when the watermark was capped, whose name
///   then depends on the clock: a wake has accounted for this message. A
///   later lost claim stops at it, so a future-dated message moves the
///   watermark once.
///
/// Group mentions keep their record in the `groups` subdirectory, which
/// nothing above lists, counts or prunes:
///
/// - `c-<time>-<id>`, a group mention's claim marker, created exclusively as
///   an ordinary one is. Group claims are kept as long as a group read can
///   reach them ([shownMessageRetention] and the reorder window), and at most
///   [maxGroupRecorded], pruned only by the group path.
/// - `f-<time>-<id>`, the floor: the time push was last set up or turned back
///   on, written beside each baseline and never pruned, so no shown message
///   moves the group reads' start before it. One dated after the present,
///   written while the clock ran fast, is retired like the baseline.
/// - `memory.json` and its lock: what group reads remember between wakes.
///
/// Before an ordinary claim or record creates its claim marker, it checks
/// whether a group claim marker exists for the message, read only; one that
/// can't be read in time counts as absent. A group claim or record checks for
/// an ordinary claim marker first. A message claimed both ways at the same
/// moment can be shown twice.
///
/// Stores written before the `w` subdirectory keep their watermarks beside
/// the claim markers. [newestShown] reads both, and a won claim takes the
/// newest it read as a floor, so those still count until newer ones replace
/// them. A claim with no [newestShown] before it lists both too. Those
/// stores wrote no accounting marker, so a lost claim for a message with one
/// of their watermarks writes nothing.
///
/// No lost claim lists the directory, and an uncapped one at or below the
/// newest watermark this store last read for the community touches nothing
/// after its failed create: its watermark could not raise the newest.
/// [newestShown] is the newest watermark, so it needs no shared cursor file
/// whose concurrent read-modify-write could move it backwards. If the process
/// dies between the files, a community with an earlier watermark only fetches
/// from earlier: the next wake accounts for the message, and the claim markers
/// drop what was already shown. One with none yet fetches from the clock, as
/// it would had the claim marker been the only file written.
///
/// Markers whose time is older than the reorder window before the newest
/// watermark are deleted by [newestShown], which every wake calls first,
/// watermarks first, and by won claims, which after a [newestShown] see only
/// watermarks. Together they try at most [maxPrunedPerWake] for each community
/// between one [newestShown] and the next. Retention
/// follows the time in each name. For the claim and accounting markers that
/// is the message's own time, not the capped watermark: a future-dated
/// message still matches the fetch window after its watermark has aged out,
/// so they must outlive that.
class DirectoryShownMessageStore implements ShownMessageStore {
  DirectoryShownMessageStore(this._root, {DateTime Function()? now})
    : _now = now ?? DateTime.now;

  final Directory _root;
  final DateTime Function() _now;

  /// Each community's group claim marker names, as the last read of the
  /// group record that has finished found them. The ordinary path never waits
  /// for a read: one starts at each [newestShown], and in the app after
  /// [groupRecordRefresh], and a claim or record uses only what one already
  /// read.
  final _groupNames = <String, Set<String>>{};

  /// The read of each community's group record in flight, and since when the
  /// last one started.
  final _groupReading = <String, Future<void>>{};
  final _groupReadStarted = <String, Stopwatch>{};

  /// How long the app keeps using the group claim names it read before
  /// reading them again.
  static const groupRecordRefresh = Duration(seconds: 30);

  Directory _directory(String community) => Directory(
    '${_root.path}/${sha256.convert(community.codeUnits).toString()}',
  );

  static Directory _watermarks(Directory directory) =>
      Directory('${directory.path}/w');

  /// The group mentions' record, in [directory].
  static Directory _groups(Directory directory) =>
      Directory('${directory.path}/groups');

  /// Each community's directory, created once for [recordShown], which the
  /// app calls on its UI isolate for every message it receives.
  final _created = <String, Future<Directory>>{};

  /// The newest message watermark [newestShown] last read for each community,
  /// never a baseline, which may later be retired or dropped as future-dated.
  /// A lost claim for an uncapped message at or below it can't raise the
  /// newest message watermark, so it writes nothing more, and a won claim's
  /// window and prune start no earlier than it. The newest message watermark
  /// on disk is never pruned, so it can only be at or above this. A community is a key here, with no value when
  /// there was no watermark, from its first [newestShown] on: only then has
  /// this store read any watermark kept beside the claim markers.
  final _floor = <String, int?>{};

  /// The messages with a watermark beside the claim markers, from an older
  /// store, when [newestShown] last read each community. That store wrote no
  /// accounting marker for a capped watermark, so a lost claim for one of
  /// these writes nothing: its watermark is already there.
  final _beside = <String, Set<String>>{};

  static const _maxMarkerSeconds = 999999999999;

  /// The most stale markers a wake tries to delete for one community, between
  /// its [newestShown] and its won claims, so a directory the app filled
  /// during a long foreground session can't hold up the fetch that follows.
  /// The rest wait for later wakes. Won claims list only watermarks, so what
  /// the app recorded doesn't slow them either.
  static const maxPrunedPerWake = 256;

  /// What is left of each community's [maxPrunedPerWake], reset by
  /// [newestShown].
  final _pruneBudget = <String, int>{};

  /// The most claim markers [recordShown] keeps for one community. Only a
  /// wake prunes by age, and Android drops every wake while notifications are
  /// off, so the app's records need a bound of their own. A message beyond it
  /// may notify again, as it would with no record.
  static const maxRecorded = 2048;

  /// The most group mention claims kept for one community, apart from
  /// [maxRecorded].
  static const maxGroupRecorded = 512;

  /// The most a read-only check of the other record for a message may take
  /// on the ordinary path before it counts as absent.
  static const otherRecordCheck = Duration(milliseconds: 200);

  /// How many records [recordShown] made for each community since its last
  /// [trimRecorded]. The first record trims, then every [maxPrunedPerWake]th.
  final _sinceTrim = <String, int>{};

  /// Each community's last [trimRecorded], so the next one lists only after
  /// it, and two trims in a burst don't delete the same markers.
  final _trimming = <String, Future<void>>{};

  static int _seconds(DateTime time) =>
      (time.millisecondsSinceEpoch ~/ 1000).clamp(0, _maxMarkerSeconds);

  static String _digits(int seconds) => seconds.toString().padLeft(12, '0');

  static final _marker = RegExp(r'^([caw])-([0-9]{12})-([0-9a-f]{64})$');

  static final _eventId = RegExp(r'^[0-9a-f]{64}$');

  static void _checkEventId(String eventId) {
    if (!_eventId.hasMatch(eventId)) {
      throw ArgumentError.value(eventId, 'eventId', 'must be 64 hex digits');
    }
  }

  static File _file(Directory directory, String kind, int seconds, String id) =>
      File('${directory.path}/$kind-${_digits(seconds)}-$id');

  /// The markers of [directory], without a baseline dated after the present.
  ///
  /// A baseline is capped at the phone's clock when it is written, so one
  /// written while the clock ran fast is in the future once the clock is
  /// corrected, and as the newest watermark it would hold back every message
  /// until real time caught up. Message watermarks are capped at the present
  /// when written too, but only a baseline is deleted here: it names no
  /// message, so dropping it loses no record. It is deleted, not only skipped,
  /// so that once real time passes it, it doesn't come back above the claims
  /// made since.
  Future<List<_Marker>> _markers(Directory directory) async {
    if (!await directory.exists()) return const [];
    final markers = <_Marker>[];
    await for (final entry in directory.list()) {
      if (entry is! File) continue;
      final match = _marker.firstMatch(entry.uri.pathSegments.last);
      if (match == null) continue;
      final marker = (
        kind: match.group(1)!,
        seconds: int.parse(match.group(2)!),
        id: match.group(3)!,
        file: entry,
      );
      // Read the clock after listing the file: its writer read the clock
      // before creating it, so a valid baseline is never later than this.
      if (_isBaseline(marker) && marker.seconds > _seconds(_now())) {
        await _delete(entry);
        continue;
      }
      markers.add(marker);
    }
    return markers;
  }

  /// The baseline's marker names no message, so every baseline names the same
  /// id.
  static final _baselineId = sha256.convert('baseline'.codeUnits).toString();

  static bool _isBaseline(_Marker marker) =>
      marker.kind == 'w' && marker.id == _baselineId;

  static int? _newest(Iterable<_Marker> all) {
    final watermarks = [
      for (final marker in all)
        if (marker.kind == 'w') marker.seconds,
    ];
    return watermarks.isEmpty ? null : watermarks.reduce(_max);
  }

  /// The newest watermark of a message, leaving out the baseline. Only this
  /// drives pruning: a baseline written with the clock ahead is later dropped
  /// as future-dated, and if it had pruned, the records of messages shown
  /// just before it would be gone with it.
  static int? _newestMessage(Iterable<_Marker> all) =>
      _newest(all.where((marker) => !_isBaseline(marker)));

  static Future<void> _delete(File file) async {
    try {
      await file.delete();
    } on Object {
      // Pruned first by another claim, or undeletable. Bookkeeping only: the
      // next prune tries again, and one stuck file holds up no other.
    }
  }

  /// Deletes markers of [all] older than [cutoff], as many as is left of
  /// [community]'s budget. Failed deletes count too, so a directory where
  /// deletes fail is still bounded.
  Future<void> _prune(
    String community,
    Iterable<_Marker> all,
    int cutoff,
  ) async {
    for (final marker in all) {
      final left = _pruneBudget[community] ?? maxPrunedPerWake;
      if (left <= 0) return;
      if (marker.seconds < cutoff) {
        _pruneBudget[community] = left - 1;
        await _delete(marker.file);
      }
    }
  }

  /// The watermarks of [directory], and with [everything] also the markers
  /// beside them, where older stores kept their watermarks too. Those are
  /// listed first: a concurrent wake may delete one after writing a newer
  /// watermark into the subdirectory, which this listing then still sees.
  Future<List<_Marker>> _listed(
    Directory directory, {
    required bool everything,
  }) async {
    final beside = everything ? await _markers(directory) : const [];
    return [...await _markers(_watermarks(directory)), ...beside];
  }

  @override
  Future<ShownRecordNewest?> newestShown(String community) async {
    final directory = _directory(community);
    final all = await _listed(directory, everything: true);
    _beside[community] = {
      for (final marker in all)
        if (marker.kind == 'w' && marker.file.parent.path == directory.path)
          marker.file.uri.pathSegments.last.substring(15),
    };
    final newest = _newest(all);
    final newestMessage = _newestMessage(all);
    _floor[community] = newestMessage;
    _pruneBudget[community] = maxPrunedPerWake;
    // Each wake pass reads the group claims afresh, beside its fetch, and
    // never waits for them.
    _readGroupNames(community);
    if (newest == null) return null;
    // Every wake starts here, so a wake whose claims all lose, which never
    // lists the directory, still cleans up. The deletes are bounded so a
    // directory the app filled can't hold up the fetch that follows. Stale
    // watermarks go first, since they are all a won claim lists. A baseline
    // bounds the fetch but prunes nothing.
    if (newestMessage != null) {
      await _prune(
        community,
        all,
        newestMessage - shownMessageReorderWindow.inSeconds,
      );
    }
    return (
      at: DateTime.fromMillisecondsSinceEpoch(newest * 1000, isUtc: true),
      baseline: all.every(
        (marker) =>
            marker.kind != 'w' ||
            marker.seconds < newest ||
            marker.id == _baselineId,
      ),
    );
  }

  @override
  Future<void> recordBaseline(
    String community,
    DateTime at, {
    bool restart = false,
  }) async {
    final directory = _directory(community);
    await _watermarks(directory).create(recursive: true);
    final existing = await _listed(directory, everything: true);
    if (!restart && _newest(existing) != null) return;
    // A watermark is the whole baseline: it is the newest time, capped at the
    // present like a claim's, and it is pruned like one once messages pass it.
    // Two baselines, or a claim written between the check and here, only add
    // watermarks, and the newest is their maximum, so none of them loses a
    // record. A restart leaves the claims in place: they are pruned once a
    // message's watermark passes them, never by a baseline.
    //
    // A restart retires the earlier baselines first, so if the new one is
    // later dropped as future-dated, the record falls back to its claims, or
    // to none, and never to the baseline of an earlier opt-in. Deleting
    // first means a failed write leaves no baseline rather than two.
    //
    // Unlike a prune, this delete must succeed, so a failure reaches Settings,
    // which reports it and lets the user retry.
    if (restart) {
      for (final marker in existing) {
        if (!_isBaseline(marker)) continue;
        try {
          await marker.file.delete();
        } on PathNotFoundException {
          // Retired by a concurrent restart.
        }
      }
    }
    final seconds = _seconds(at);
    final now = _seconds(_now());
    await _file(
      _watermarks(directory),
      'w',
      seconds < now ? seconds : now,
      _baselineId,
    ).create();
    // Then the floor, in the group mentions' record, which nothing waits
    // for: the baseline is done, and enrollment, the lease and the push
    // switch go on. A failure is logged and leaves group reads starting at
    // the baseline instead (see [groupProgress]).
    unawaited(
      _recordFloor(directory, seconds < now ? seconds : now, restart: restart),
    );
  }

  Future<void> _recordFloor(
    Directory directory,
    int at, {
    required bool restart,
  }) async {
    try {
      final groups = _groups(directory);
      await groups.create(recursive: true);
      if (restart) {
        for (final marker in await _groupMarkers(groups)) {
          if (marker.kind == 'f') await _delete(marker.file);
        }
      }
      await _file(groups, 'f', at, _baselineId).create();
    } on Object catch (error) {
      debugPrint('Group mention floor not recorded: $error');
    }
  }

  @override
  Future<bool> claim(
    String community,
    String eventId,
    DateTime createdAt, {
    bool groupMention = false,
  }) async {
    _checkEventId(eventId);
    final directory = _directory(community);
    if (groupMention) {
      return _claimGroupMention(community, directory, eventId, createdAt);
    }
    final watermarks = _watermarks(directory);
    await watermarks.create(recursive: true);
    final created = _seconds(createdAt);
    final now = _seconds(_now());
    final capped = created > now;
    final watermark = _file(watermarks, 'w', capped ? now : created, eventId);
    final accounted = _file(directory, 'a', created, eventId);
    try {
      // Shown as a group mention already: lost, as to any earlier claim.
      if (_shownAsGroupMention(community, created, eventId)) {
        throw PathExistsException(directory.path, const OSError());
      }
      await _file(directory, 'c', created, eventId).create(exclusive: true);
    } on PathExistsException {
      // Lost, usually to the app, which records each message it receives
      // without a watermark, or to an earlier wake. This wake fetched the
      // message, so the first wake to account for it advances the next fetch:
      // otherwise a wake that reaches only messages the app already recorded
      // would fetch them all again on every wake. Later claims stop at the
      // first one's record, so a future-dated message can't move the
      // watermark again as the clock advances. Nothing here lists the
      // directory; stale markers wait for [newestShown] or a won claim.
      final floor = _floor[community];
      // At or below the newest watermark, the first claim's watermark could
      // not raise it, so it doesn't matter whether there is one.
      if (!capped && floor != null && created <= floor) return false;
      if (_beside[community]?.contains(eventId) ?? false) return false;
      try {
        if (capped) {
          await accounted.create(exclusive: true);
        } else if (await accounted.exists()) {
          // First accounted for while it was still ahead of the clock.
          return false;
        }
        await watermark.create(exclusive: !capped);
      } on Object {
        // Bookkeeping only. A missing watermark makes the fetch start earlier.
      }
      return false;
    }
    // The claim is won and can't be undone, so nothing after this may throw:
    // a throw would leave a claim that no later wake can win, for a message
    // never shown. If the bookkeeping fails, the message is shown. A missing
    // watermark only makes later fetches start earlier, and a skipped or
    // partial prune continues on the next claim or wake.
    try {
      // Before the watermark, so a crash between them leaves no watermark a
      // later claim could add a second one to.
      if (capped) await accounted.create();
      await watermark.create();
      // Check the window only after the markers exist. A concurrent claim that
      // advances the newest watermark may delete markers below its cutoff, and
      // the newest watermark never moves backwards because it is the maximum
      // of marker names and is never itself below a cutoff, so a message that
      // was shown and then pruned is rejected here instead of being claimed
      // again. After a [newestShown], only the watermarks are listed, with
      // the newest it read as a floor for any an older store kept beside the
      // claim markers.
      final floor = _floor[community];
      final all = await _listed(
        directory,
        everything: !_floor.containsKey(community),
      );
      final window = shownMessageReorderWindow.inSeconds;
      final cutoff = _max(_newest(all) ?? 0, floor ?? 0) - window;
      // This claim just wrote its own watermark, so there is always a newest
      // message here, and a baseline never sets what is pruned.
      final pruneBelow = _max(_newestMessage(all) ?? 0, floor ?? 0) - window;
      await _prune(community, all, pruneBelow);
      return created >= cutoff;
    } on Object {
      return true;
    }
  }

  @override
  Future<void> recordShown(
    String community,
    String eventId,
    DateTime createdAt, {
    bool groupMention = false,
  }) async {
    _checkEventId(eventId);
    if (groupMention) {
      return _recordGroupMention(community, eventId, createdAt);
    }
    final creating = _created[community] ??= _directory(
      community,
    ).create(recursive: true);
    final Directory directory;
    try {
      directory = await creating;
    } on Object {
      // The next message tries again.
      if (identical(_created[community], creating)) _created.remove(community);
      rethrow;
    }
    try {
      // Shown as a group mention already, so recorded.
      if (!_shownAsGroupMention(community, _seconds(createdAt), eventId)) {
        await _file(
          directory,
          'c',
          _seconds(createdAt),
          eventId,
        ).create(exclusive: true);
      }
    } on PathExistsException {
      // A wake claimed it first.
    }
    final since = _sinceTrim[community];
    if (since != null && since < maxPrunedPerWake - 1) {
      _sinceTrim[community] = since + 1;
      return;
    }
    _sinceTrim[community] = 0;
    final previous = _trimming[community] ?? Future<void>.value();
    final trimming = _trimming[community] = previous
        .catchError((Object _) {})
        .then((_) => trimRecorded(community));
    await trimming;
  }

  /// Deletes the oldest claim markers of [community] beyond the newest
  /// [maxRecorded], at most [maxPrunedPerWake] at a time, and touches no
  /// watermark or accounting marker. Deleting a claim marker can only let a
  /// later claim win, and a won claim still checks its window, so this is
  /// safe while a wake runs.
  @visibleForTesting
  Future<void> trimRecorded(String community) async {
    final claims = [
      for (final marker in await _markers(_directory(community)))
        if (marker.kind == 'c') marker,
    ]..sort((a, b) => a.seconds.compareTo(b.seconds));
    final excess = claims.length - maxRecorded;
    for (final marker in claims.take(excess.clamp(0, maxPrunedPerWake))) {
      await _delete(marker.file);
    }
  }

  /// Whether a group claim marker exists for the message, from the group
  /// claim names a read already found. On the ordinary path, so it never
  /// waits: with no finished read it is false, and the path goes on as main's.
  /// In the app, a read older than [groupRecordRefresh] starts another, in
  /// the background.
  bool _shownAsGroupMention(String community, int created, String eventId) {
    final started = _groupReadStarted[community];
    if (started == null || started.elapsed >= groupRecordRefresh) {
      _readGroupNames(community);
    }
    return _groupNames[community]?.contains('c-${_digits(created)}-$eventId') ??
        false;
  }

  /// Reads [community]'s group claim names into [_groupNames], unawaited by
  /// anything on the ordinary path, unless a read is in flight. A missing
  /// group record (as with group mentions off) costs a single existence
  /// check; a read that fails, or takes longer than [otherRecordCheck], leaves
  /// the names as they were.
  void _readGroupNames(String community) {
    if (_groupReading.containsKey(community)) return;
    _groupReadStarted[community] = Stopwatch()..start();
    Future<void> read() async {
      final groups = _groups(_directory(community));
      if (!await groups.exists()) {
        _groupNames[community] = <String>{};
        return;
      }
      _groupNames[community] = {
        await for (final entry in groups.list())
          if (entry is File && entry.uri.pathSegments.last.startsWith('c-'))
            entry.uri.pathSegments.last,
      };
    }

    _groupReading[community] = read()
        .timeout(otherRecordCheck)
        .then((_) {}, onError: (Object _) {})
        .whenComplete(() => _groupReading.remove(community));
  }

  /// Adds a group claim this store made to the names it knows.
  void _noteGroupClaim(String community, int created, String eventId) {
    (_groupNames[community] ??= <String>{}).add(
      'c-${_digits(created)}-$eventId',
    );
  }

  Future<bool> _claimGroupMention(
    String community,
    Directory directory,
    String eventId,
    DateTime createdAt,
  ) async {
    final created = _seconds(createdAt);
    // Shown the ordinary way already.
    if (await _file(directory, 'c', created, eventId).exists()) return false;
    final groups = _groups(directory);
    await groups.create(recursive: true);
    try {
      await _file(groups, 'c', created, eventId).create(exclusive: true);
      _noteGroupClaim(community, created, eventId);
      return true;
    } on PathExistsException {
      return false;
    }
  }

  Future<void> _recordGroupMention(
    String community,
    String eventId,
    DateTime createdAt,
  ) async {
    final directory = _directory(community);
    final created = _seconds(createdAt);
    if (await _file(directory, 'c', created, eventId).exists()) return;
    final groups = _groups(directory);
    await groups.create(recursive: true);
    try {
      await _file(groups, 'c', created, eventId).create(exclusive: true);
      _noteGroupClaim(community, created, eventId);
    } on PathExistsException {
      // A wake claimed it first.
    }
    final since = _sinceGroupTrim[community];
    if (since != null && since < maxPrunedPerWake - 1) {
      _sinceGroupTrim[community] = since + 1;
      return;
    }
    _sinceGroupTrim[community] = 0;
    await pruneGroupMentions(community);
  }

  /// How many group records [recordShown] made for each community since its
  /// last [pruneGroupMentions].
  final _sinceGroupTrim = <String, int>{};

  static final _groupMarker = RegExp(r'^([cf])-([0-9]{12})-([0-9a-f]{64})$');

  /// The group mentions' record in [groups], without a floor dated after the
  /// present, which is retired like the baseline it was written beside.
  Future<List<_Marker>> _groupMarkers(Directory groups) async {
    if (!await groups.exists()) return const [];
    final markers = <_Marker>[];
    await for (final entry in groups.list()) {
      if (entry is! File) continue;
      final match = _groupMarker.firstMatch(entry.uri.pathSegments.last);
      if (match == null) continue;
      final marker = (
        kind: match.group(1)!,
        seconds: int.parse(match.group(2)!),
        id: match.group(3)!,
        file: entry,
      );
      if (marker.kind == 'f' && marker.seconds > _seconds(_now())) {
        await _delete(entry);
        continue;
      }
      markers.add(marker);
    }
    return markers;
  }

  /// Deletes the group claims of [community] no group read can reach any
  /// more, and then the oldest beyond the newest [maxGroupRecorded], at most
  /// [maxPrunedPerWake] in all. It touches nothing outside the group
  /// mentions' record.
  @visibleForTesting
  Future<void> pruneGroupMentions(String community) async {
    final claims = [
      for (final marker in await _groupMarkers(_groups(_directory(community))))
        if (marker.kind == 'c') marker,
    ]..sort((a, b) => a.seconds.compareTo(b.seconds));
    final reachable =
        _seconds(_now()) -
        shownMessageRetention.inSeconds -
        shownMessageReorderWindow.inSeconds;
    final unreachable = claims.where((m) => m.seconds < reachable).length;
    final excess = claims.length - maxGroupRecorded;
    final doomed = unreachable > excess ? unreachable : excess;
    for (final marker in claims.take(doomed.clamp(0, maxPrunedPerWake))) {
      await _delete(marker.file);
    }
  }

  @override
  Future<ShownGroupProgress> groupProgress(String community) async {
    final directory = _directory(community);
    // The newest floor or baseline: a floor outlives its baseline, and a
    // baseline whose floor couldn't be written, or whose restart couldn't
    // retire an older floor, still bounds the group reads while it lasts.
    final starts = [
      for (final marker in await _groupMarkers(_groups(directory)))
        if (marker.kind == 'f') marker.seconds,
      for (final marker in await _listed(directory, everything: true))
        if (_isBaseline(marker)) marker.seconds,
    ];
    final floor = starts.isEmpty ? null : starts.reduce(_max);
    // The group stage starts here, so its record is kept in bounds.
    await pruneGroupMentions(community);
    return (
      floor: floor == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(floor * 1000, isUtc: true),
    );
  }

  @override
  Future<bool> isShown(
    String community,
    String eventId,
    DateTime createdAt,
  ) async {
    _checkEventId(eventId);
    final directory = _directory(community);
    final created = _seconds(createdAt);
    return await _file(directory, 'c', created, eventId).exists() ||
        await _file(_groups(directory), 'c', created, eventId).exists();
  }

  static final _random = Random();

  File _groupMemory(String community) =>
      File('${_groups(_directory(community)).path}/memory.json');

  @override
  Future<String?> readGroupMemory(String community) async {
    try {
      return await _groupMemory(community).readAsString();
    } on Object {
      return null;
    }
  }

  @override
  Future<void> writeGroupMemory(
    String community,
    String memory, {
    bool Function(String? current)? replaces,
  }) async {
    final file = _groupMemory(community);
    await file.parent.create(recursive: true);
    // One writer at a time, across isolates: the lock is a file created
    // exclusively, holding this write's own token. Memory is optional, so a
    // write that can't get it is dropped.
    final lock = File('${_groups(_directory(community)).path}/memory.lock');
    final token =
        '$pid-${DateTime.now().microsecondsSinceEpoch}-${_random.nextInt(1 << 32)}';
    if (!await _lockGroupMemory(lock, token)) return;
    try {
      if (replaces != null && !replaces(await readGroupMemory(community))) {
        return;
      }
      // Whole or not at all: another isolate may read it meanwhile, so each
      // write has its own temporary file.
      final temporary = File('${file.path}.$token.tmp');
      await temporary.writeAsString(memory, flush: true);
      await debugBeforeGroupMemoryRename?.call();
      // A write that stalled past the lock's age, whose lock another writer
      // has since taken over, is dropped: it may be older than theirs.
      if (!await _holdsGroupMemoryLock(lock, token)) {
        await temporary.delete().then((_) {}, onError: (Object _) {});
        return;
      }
      await temporary.rename(file.path);
    } finally {
      // Only its own lock: never one another writer took over.
      if (await _holdsGroupMemoryLock(lock, token)) {
        await lock.delete().then((_) {}, onError: (Object _) {});
      }
    }
  }

  /// Runs before a group memory write's final check and rename, in tests.
  @visibleForTesting
  static Future<void> Function()? debugBeforeGroupMemoryRename;

  static Future<bool> _holdsGroupMemoryLock(File lock, String token) =>
      lock.readAsString().then((held) => held == token, onError: (_) => false);

  /// Takes [lock] for [token] within a second. One left by an isolate that
  /// died while holding it, older than any write, is taken over; its holder,
  /// if it was only slow, then finds its token gone and writes nothing.
  static Future<bool> _lockGroupMemory(File lock, String token) async {
    final deadline = DateTime.now().add(const Duration(seconds: 1));
    while (true) {
      try {
        await lock.create(exclusive: true);
        await lock.writeAsString(token, flush: true);
        return true;
      } on FileSystemException {
        try {
          final age = DateTime.now().difference(await lock.lastModified());
          if (age > const Duration(seconds: 5)) {
            await lock.delete();
            continue;
          }
        } on FileSystemException {
          // Released meanwhile.
        }
        if (DateTime.now().isAfter(deadline)) return false;
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }
  }
}

int _max(int a, int b) => a > b ? a : b;

typedef _Marker = ({String kind, int seconds, String id, File file});
