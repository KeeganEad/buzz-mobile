import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';

import '../../hosted/hosted_relay_auth.dart' show HostedRequestExpired;
import '../../read_state/thread_follows_format.dart';
import 'activity_api.dart';
import 'activity_client.dart' show BuzzV1Exception;
import 'activity_store.dart' show buzzV1RetryDelay, buzzV1Transient;

/// Pages one read takes at most; the next read continues from there.
const _readPages = 20;
// Bound the copy across reads too. A later delta may add new threads.
const _maxChoices = _readPages * activityPageLimit;

/// Back in the foreground, still connected, a read this soon after the last one
/// is skipped: a follow made on another device also arrives live over NIP-RS,
/// and is read for then.
const followsReadFloor = Duration(seconds: 60);

/// A choice dated further ahead than this is ignored: the next one, stamped
/// later still, could reach the top of the range, where none can replace it.
/// A day leaves room for a slow clock here.
const _ahead = Duration(days: 1);

final _uuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);

/// Sends the person's thread follows to the relay and keeps a copy of what it
/// holds, per block/buzz `docs/buzz-v1-activity.md` "What a client does". One
/// way: the synced NIP-RS choices stay the durable record, and nothing read
/// from the relay is written to them. Each one the relay lacks, or holds an
/// older choice for, is sent as a `set_follow` with its own time, so none can
/// undo a newer choice made elsewhere. One made on this device goes at once.
/// One from another device waits for a read, as the relay usually has it.
class RelayFollowSync {
  RelayFollowSync({
    required this.read,
    required this.write,
    required this.entries,
    required this.channels,
    required this.publish,
    required this.random,
    this.onWait,
    this.onMissing,
    this.waitUntil,
  });

  final Future<FollowPage> Function(int after) read;
  final Future<IntentResponse> Function(List<ReadIntent> intents) write;

  /// The synced choices by thread key, without the relay's. Null while they
  /// can't be sent.
  final SyncedFollows? Function() entries;

  /// The channels the person is in, and whether each is a DM. The relay
  /// refuses a follow anywhere else. A DM's choices stay on NIP-RS: the relay
  /// takes no unfollow there.
  final Map<String, bool> Function() channels;

  /// Takes the relay's choices whenever they change.
  final void Function(RelayFollows) publish;
  final math.Random random;

  /// Shares a transient relay wait (such as 429/503 `Retry-After`) with the
  /// activity store and transfers.
  final void Function(BuzzV1Exception error)? onWait;
  final void Function()? onMissing;

  /// Shared relay wait deadline from the activity store or transfers, if any.
  final DateTime? Function()? waitUntil;

  final _known = <String, RelayFollow>{};

  /// Choices refused by the relay (`blocked` or `invalid`), kept for this
  /// session by thread, time, and direction.
  final _refused = <({String key, int at, bool follow})>{};
  Map<String, ThreadFollowChoice> _readSnapshot = const {};
  int _after = 0;
  bool _overflow = false;
  bool _restart = false;
  bool _again = false;
  bool _started = false;
  bool _loaded = false;

  /// Something learned is not published yet, maybe from a read cut short.
  bool _changed = false;

  /// The relay has been read and lacks nothing it could hold.
  bool _settled = false;
  DateTime? _readAt;
  Future<void>? _reading;
  bool _sending = false;
  int _failures = 0;
  Timer? _retryTimer;
  DateTime? _retryAt;
  bool _paused = false;
  bool _closed = false;

  bool get _stopped => _paused || _closed || _overflow;

  /// Reads what changed since the last read, or everything the first time,
  /// then sends what the relay lacks. Waits out a backoff. Unless [force], does
  /// not read again within [followsReadFloor] of the last read.
  Future<void> sync({
    bool force = false,
    ({int after, int next})? unchanged,
  }) async {
    final readAt = _readAt;
    final age = readAt == null ? null : clock.now().difference(readAt);
    final recent = age != null && !age.isNegative && age < followsReadFloor;
    if (_stopped || _retryAt != null) return;
    if (unchanged != null &&
        _loaded &&
        readAt != null &&
        !_restart &&
        _reading == null &&
        _after >= unchanged.after) {
      _after = math.max(_after, unchanged.next);
      return check();
    }
    if (!force && !_restart && recent) return check();
    // Only the read: one asked for while a send is in flight still runs.
    if (force && _reading != null) _again = true;
    await (_reading ??= _readNew().whenComplete(() => _reading = null));
    await _send(_afterRead, all: true);
  }

  Future<void> _readNew() async {
    try {
      do {
        _again = false;
        await _readAll();
      } while ((_again || _restart) && !_stopped);
    } on Object catch (error) {
      _failed(error, reading: true);
    }
  }

  /// The channel list loaded: no joins, as the first read covers them.
  void listed() {
    _settled = false;
    unawaited(check());
  }

  /// The person joined a channel. Its earlier choices are behind the position
  /// already read, so this reads from the start.
  void joined() {
    _settled = false;
    _restart = true;
    // Not before the first read, but also after one refused for good.
    if (_started) unawaited(sync(force: true));
  }

  Future<void> _readAll() async {
    _started = true;
    // Keep the last published copy visible, but never send from a partial
    // replacement or use its position as proof that a range is covered.
    _loaded = false;
    // Cut short, this read is not a recent one.
    _readAt = null;
    if (_restart) _after = 0;
    _restart = false;
    _readSnapshot = entries()?.all ?? const {};
    for (var page = 0; page < _readPages; page++) {
      if (_stopped) return;
      final result = await read(_after);
      if (_closed || _overflow) return;
      if (result.reset) {
        if (_after == 0) break;
        _after = 0;
        _known.clear();
        _changed = true;
        _settled = false;
        continue;
      }
      result.follows.forEach(_learn);
      _after = result.next;
      if (!result.more) {
        _loaded = true;
        _readAt = clock.now();
        _publish();
        return;
      }
    }
  }

  static bool _dated(int at) =>
      at <= clock.now().add(_ahead).millisecondsSinceEpoch ~/ 1000;

  static int _rank(RelayFollowState state) => switch (state) {
    RelayFollowState.followed => 0,
    RelayFollowState.auto => 1,
    RelayFollowState.unfollowed => 2,
  };

  /// Keeps the newer choice; on equal `at`, `unfollowed` beats `auto` and
  /// `auto` beats `followed`.
  void _learn(RelayFollow follow) {
    if (!_dated(follow.at)) return;
    final key = threadFollowKey(follow.channelId, follow.rootId);
    final known = _known[key];
    if (known != null &&
        (follow.at < known.at ||
            follow.at == known.at &&
                _rank(follow.follow) <= _rank(known.follow))) {
      return;
    }
    if (known == null && _known.length >= _maxChoices) {
      _overflow = true;
      _loaded = false;
      throw StateError(
        'Relay follow copy incomplete: more than $_maxChoices choices',
      );
    }
    _known[key] = follow;
    _changed = true;
  }

  void _publish() {
    if (!_loaded || !_changed) return;
    _changed = false;
    publish(Map.of(_known));
  }

  /// The choices among [choices] that the relay lacks and could hold: in a
  /// channel the person is in, and not a DM.
  List<ReadIntent> _due(Map<String, ThreadFollowChoice> choices) {
    final newer = [
      for (final MapEntry(:key, :value) in choices.entries)
        if (outdatesRelayFollow(value, _known[key])) (key, value),
    ];
    if (newer.isEmpty) return const [];
    final dm = channels();
    return [
      for (final (key, choice) in newer)
        if (threadFollowChannel(key) case final channel
            when dm[channel] == false &&
                _uuid.hasMatch(channel) &&
                _dated(choice.at) &&
                !_refused.contains((
                  key: key,
                  at: choice.at,
                  follow: choice.follow,
                )))
          ReadIntent.setFollow(
            channel,
            threadFollowRoot(key),
            follow: choice.follow,
            at: choice.at,
          ),
    ];
  }

  /// The choices made here that still win the merge. Sending a replaced one
  /// too could alternate forever with the winner if the relay refuses both.
  static Map<String, ThreadFollowChoice> _mine(SyncedFollows synced) => {
    for (final MapEntry(:key, :value) in synced.own.entries)
      if (synced.all[key] == value) key: value,
  };

  /// Peer choices already present when the last read started, plus current
  /// local choices. Newer peer choices wait for their own read first.
  Map<String, ThreadFollowChoice> _afterRead(SyncedFollows synced) => {
    for (final MapEntry(:key, :value) in _readSnapshot.entries)
      if (synced.all[key] == value) key: value,
    ..._mine(synced),
  };

  /// The synced choices changed: sends the ones made here, and reads for one
  /// from another device.
  Future<void> check() async {
    // A read sends what it finds missing; a send ends here again.
    if (_stopped || !_loaded || _retryAt != null) return;
    if (_reading != null || _restart || _sending) return;
    final synced = entries();
    if (synced == null) return;
    if (_due(_mine(synced)).isNotEmpty) return _send(_mine);
    if (!_settled) return _send(_afterRead, all: true);
    if (_due(synced.all).isNotEmpty) return sync(force: true);
  }

  /// Sends what the relay lacks of the choices [of] picks, once its own copy
  /// has been read. [all]: they are every synced one present at read start.
  Future<void> _send(
    Map<String, ThreadFollowChoice> Function(SyncedFollows) of, {
    bool all = false,
  }) async {
    if (_stopped ||
        !_loaded ||
        _sending ||
        _reading != null ||
        _restart ||
        _retryAt != null) {
      return;
    }
    _sending = true;
    try {
      while (true) {
        final synced = entries();
        if (_paused ||
            !_loaded ||
            _reading != null ||
            _restart ||
            _retryAt != null ||
            synced == null) {
          return;
        }
        final batch = _due(of(synced)).take(activityMaxIntents).toList();
        if (batch.isEmpty) break;
        final response = await write(batch);
        if (_closed) return;
        // Learn returned follows first so a same-second `auto` or newer choice
        // from the relay wins over inferring from `applied`.
        response.follows.forEach(_learn);
        var unknown = false;
        for (final (index, intent) in batch.indexed) {
          final outcome = response.outcomes[index];
          switch (outcome) {
            case IntentOutcome.unknown:
              unknown = true;
            case IntentOutcome.applied:
              _learn(
                RelayFollow(
                  channelId: intent.channelId,
                  rootId: intent.rootId!,
                  follow: intent.follow!
                      ? RelayFollowState.followed
                      : RelayFollowState.unfollowed,
                  at: intent.at!,
                ),
              );
            case IntentOutcome.blocked || IntentOutcome.invalid:
              _refused.add((
                key: threadFollowKey(intent.channelId, intent.rootId!),
                at: intent.at!,
                follow: intent.follow!,
              ));
          }
        }
        if (unknown) return _retryLater(null);
      }
      // Only here: a read that works says nothing about a write that fails.
      _failures = 0;
      if (all) _settled = true;
    } on Object catch (error) {
      _failed(error);
      // Dropped unsent as the app left: the next trigger sends it.
      if (error is HostedRequestExpired) return;
    } finally {
      _sending = false;
      if (!_closed) _publish();
    }
    // What came from another device meanwhile.
    await check();
  }

  /// A request dropped unsent as the app left waits for the next trigger; one
  /// dropped while active (for example during a shared relay `Retry-After`
  /// wait) schedules a retry. One the relay refused for good waits for the
  /// next read.
  void _failed(Object error, {bool reading = false}) {
    if (_closed) return;
    if (error is HostedRequestExpired) {
      if (!_stopped) _retryLater(null);
      return;
    }
    debugPrint('buzz_v1 follow sync failed: $error');
    if (buzzV1Transient(error)) {
      if (error is BuzzV1Exception) onWait?.call(error);
      return _retryLater(error);
    }
    _loaded = false;
    if (reading &&
        error is BuzzV1Exception &&
        (error.status == 404 || error.status == 410)) {
      onMissing?.call();
    }
  }

  /// A retry reads first: another device may have chosen since.
  void _retryLater(Object? error) {
    _failures++;
    _readAt = null;
    final backoff = clock.now().add(buzzV1RetryDelay(error, _failures, random));
    final shared = waitUntil?.call();
    _retryAt = shared != null && shared.isAfter(backoff) ? shared : backoff;
    _armRetry();
  }

  void _armRetry() {
    final retryAt = _retryAt;
    _retryTimer?.cancel();
    if (_stopped || retryAt == null) return;
    _retryTimer = Timer(retryAt.difference(clock.now()), () {
      _retryAt = null;
      unawaited(sync(force: true));
    });
  }

  /// In the background no request starts; a wait still holds.
  void pause() {
    _paused = true;
    _retryTimer?.cancel();
  }

  void unpause() {
    if (!_paused) return;
    _paused = false;
    final retryAt = _retryAt;
    if (retryAt != null && !clock.now().isBefore(retryAt)) _retryAt = null;
    _armRetry();
  }

  void dispose() {
    _closed = true;
    _retryTimer?.cancel();
  }
}
