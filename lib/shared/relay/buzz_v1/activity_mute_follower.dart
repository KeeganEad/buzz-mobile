import 'dart:async';
import 'dart:math' as math;

import 'activity_api.dart';
import 'activity_backoff.dart';
import 'activity_store.dart';

/// After the carryover moved mutes, a mute or unmute here is sent as
/// `set_state` too. The preference is still written, so NIP-RS keeps
/// working; the relay never writes back to it.
///
/// The baseline is what the relay has a known outcome for. A channel whose
/// last change came back unknown is sent again with its current state after
/// a backoff, even when the person changed it back meanwhile: the unknown
/// change may have landed, so only a send whose outcome is known settles
/// it.
class ActivityMuteFollower {
  ActivityMuteFollower({
    required ActivityStore store,
    required Set<String>? Function() muted,
    math.Random? random,
  }) : _store = store,
       _muted = muted,
       _random = random ?? math.Random() {
    _known = muted();
  }

  final ActivityStore _store;
  final Set<String>? Function() _muted;
  final math.Random _random;

  /// The muted set as the relay has it, as far as known outcomes say.
  Set<String>? _known;

  /// Channels whose last change came back unknown.
  final _uncertain = <String>{};
  bool _running = false;
  bool _again = false;
  int _failures = 0;
  Timer? _waiting;
  bool _closed = false;

  /// The mutes or the store changed. Safe to call on every change.
  void follow() {
    if (_closed || _waiting != null) return;
    if (_running) {
      _again = true;
      return;
    }
    final next = _muted();
    if (next == null) return;
    final known = _known;
    if (known == null) {
      _known = Set.of(next);
      return;
    }
    // Until mutes have moved, changes stay against the set it started
    // from, so one made meanwhile is sent once they have.
    if (!_store.mutesMoved) return;
    final changes = _changes(known, next);
    if (changes.isEmpty) {
      _failures = 0;
      return;
    }
    _running = true;
    unawaited(
      _send(changes).whenComplete(() {
        _running = false;
        if (!_again) return;
        _again = false;
        follow();
      }),
    );
  }

  /// `set_state` for each channel whose wanted state differs from the
  /// known one, or whose last change came back unknown.
  List<ReadIntent> _changes(Set<String> known, Set<String> next) => [
    for (final channelId in {...next, ...known, ..._uncertain})
      if (_uncertain.contains(channelId) ||
          known.contains(channelId) != next.contains(channelId))
        ReadIntent.setState(channelId, muted: next.contains(channelId)),
  ];

  Future<void> _send(List<ReadIntent> changes) async {
    final outcomes = await _store.carry(changes);
    if (_closed) return;
    final known = {...?_known};
    for (var i = 0; i < changes.length; i++) {
      final change = changes[i];
      if (outcomes[i] == IntentOutcome.unknown) {
        _uncertain.add(change.channelId);
        continue;
      }
      _uncertain.remove(change.channelId);
      change.muted == true
          ? known.add(change.channelId)
          : known.remove(change.channelId);
    }
    _known = known;
    if (_uncertain.isEmpty) {
      _failures = 0;
      return;
    }
    _waiting = Timer(oneTimeBackoff(_failures++, _random), () {
      _waiting = null;
      follow();
    });
  }

  void dispose() {
    _closed = true;
    _waiting?.cancel();
    _waiting = null;
  }
}
