import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../relay/relay.dart';
import '../verified_profiles/verified_profile_directory.dart';
import 'user_profile.dart';
import 'profile_event_parser.dart';
import 'profile_snapshot.dart';

// A visible batch may render valid peers while skipping a malformed
// profile. A queue check needs the outcome for the specific key it joined.
class _ProfileBatch {
  final done = Completer<bool>();
  final skipped = <String>{};
  Future<bool> verified(String key) =>
      done.future.then((ok) => ok && !skipped.contains(key));
}

/// Cache of user profiles, fetched in batches from the relay.
///
/// Verified profiles persist per identity and relay ([ProfileSnapshotStorage])
/// so names and avatars render on launch, even on a slow link. Restored
/// profiles are served immediately and revalidated on their first lookup.
///
/// Lookups requested via [get] or [preload] are coalesced into a single
/// kind:0 batch query (NIP-01 `authors` filter) every 50ms. Larger requests
/// drain sequentially in pages bounded by the relay response limit.
class UserCacheNotifier extends Notifier<Map<String, UserProfile>> {
  // The relay clamps each history response to DEFAULT_MAX_PAGE_LIMIT (1000).
  static const _maximumProfilesPerQuery = 1000;
  static const _snapshotWriteDelay = Duration(seconds: 2);

  final Set<String> _pending = {};
  final Map<String, ({int createdAt, String eventId})> _profileEventOrders = {};
  int _generation = 0;
  bool _flushInFlight = false;
  Future<void> _verificationQueue = Future.value();

  /// The worker slot for lookups nobody waits on ([requestInBackground],
  /// [admit]), so their parsing never holds up [_verificationQueue].
  Future<void> _backgroundVerificationQueue = Future.value();
  Timer? _batchTimer;
  _ProfileBatch? _batchCompleter;

  /// Restored from the snapshot and not yet checked with the relay this scope.
  final Set<String> _unrevalidated = {};
  final Set<String> _legacyProfiles = {};

  /// Lookups whose batch query is on the wire.
  final Set<String> _inFlight = {};

  /// Keys the relay confirmed have no profile this scope, with when it said
  /// so: [requestLinked] skips them until [_absentFor] passes, so a link to a
  /// nameless key costs one query, not one per rebuild.
  final Map<String, DateTime> _absentSince = {};
  static const _absentFor = Duration(minutes: 5);

  /// Keys [requestLinked] asked for that no batch has answered yet. A failed
  /// batch leaves them here; it is asked once more at once while connected,
  /// and again on the next reconnect.
  final Set<String> _linkedUnanswered = {};
  ProviderSubscription<SessionStatus>? _reconnects;

  /// A reconnect came while unanswered keys were still in flight, so they
  /// are asked again once that flight settles.
  var _retryAfterFlight = false;

  /// Linked keys whose failed batch was already asked once more on a live
  /// connection, so a relay that keeps failing is not asked in a loop. Only
  /// linked keys: no rebuild asks them again, while a preload's caller does.
  final Set<String> _retriedLive = {};
  static const _maxAbsent = 1000;

  /// Linked keys asked for in the background ([requestInBackground]) that
  /// no batch has answered yet. Their batches start only while no
  /// foreground lookup is pending or on the wire, and run on their own
  /// flight, so a lookup someone waits on never queues behind them.
  final Set<String> _background = {};
  final Set<String> _backgroundPending = {};
  final Set<String> _backgroundInFlight = {};

  /// Keys a background lookup or [admit] answered (a profile, or that there
  /// is none) without tracking their verified names. Empty when no
  /// conversation is named, so nothing then tracks more than main does. A surface that shows one of these names
  /// tracks it then ([trackSeen]), as it would have looked it up itself.
  final Set<String> _untracked = {};
  bool _backgroundFlushing = false;
  Timer? _backgroundTimer;

  /// Completes when the batch query on the wire has finished.
  _ProfileBatch? _flightCompleter;
  Completer<Set<String>>? _backgroundFlight;
  void Function()? _snapshotWriter;
  Timer? _snapshotTimer;
  Map<String, UserProfile> _latest = const {};

  @override
  Map<String, UserProfile> build() {
    final config = ref.watch(relayConfigProvider);
    _generation++;
    _profileEventOrders.clear();
    _unrevalidated.clear();
    _legacyProfiles.clear();
    _inFlight.clear();
    _checks.clear();
    _missingChecks.clear();
    _queueConnection = null;
    _absentSince.clear();
    _linkedUnanswered.clear();
    _retryAfterFlight = false;
    _retriedLive.clear();
    _background.clear();
    _backgroundInFlight.clear();
    _untracked.clear();
    // A rebuild closes the subscription, so the next link opens a new one.
    _reconnects = null;
    ref.onDispose(() {
      _generation++;
      _pending.clear();
      _batchTimer?.cancel();
      _batchTimer = null;
      _batchCompleter?.done.complete(false);
      _batchCompleter = null;
      _backgroundPending.clear();
      _backgroundTimer?.cancel();
      _backgroundTimer = null;
      // Flush rather than drop: switching community must not lose the
      // profiles learned since the last write.
      if (_snapshotTimer?.isActive ?? false) _snapshotWriter?.call();
      _snapshotTimer?.cancel();
      _snapshotTimer = null;
      _snapshotWriter = null;
    });
    return _restoreSnapshot(config);
  }

  Map<String, UserProfile> _restoreSnapshot(RelayConfig config) {
    final storage = ref.read(profileSnapshotStorageProvider);
    final pubkey = pubkeyFromNsec(config.nsec);
    if (storage == null || pubkey == null) return {};
    final relay = config.baseUrl;
    final token = storage.capture(pubkey, relay);
    _snapshotWriter = () {
      final profiles = [
        for (final MapEntry(:key, value: order) in _profileEventOrders.entries)
          // A name only a background read stored, which nobody has seen,
          // is left out, so the next launch looks it up and tracks its
          // verified name on first view, as on main.
          if (_latest[key] case final profile? when !_untracked.contains(key))
            (
              profile: profile,
              createdAt: order.createdAt,
              eventId: order.eventId,
            ),
      ];
      storage
          .write(token, profiles, needsRefresh: _legacyProfiles)
          .then(
            (saved) {
              if (!saved) debugPrint('[UserCache] snapshot was not saved');
            },
            onError: (Object error, StackTrace stack) {
              debugPrint('[UserCache] snapshot write failed: $error');
            },
          );
    };
    final restored = <String, UserProfile>{};
    for (final parsed in storage.read(
      pubkey,
      relay,
      needsRefresh: _legacyProfiles,
    )) {
      final key = parsed.profile.pubkey;
      restored[key] = parsed.profile;
      _profileEventOrders[key] = (
        createdAt: parsed.createdAt,
        eventId: parsed.eventId,
      );
      _unrevalidated.add(key);
    }
    return _latest = restored;
  }

  Set<String>? changedNames;
  void _publishProfiles(Map<String, UserProfile> next, Iterable<String> keys) {
    changedNames = {
      for (final key in keys)
        if (state[key]?.displayName != next[key]?.displayName) key,
    };
    try {
      state = next;
    } finally {
      changedNames = null;
    }
  }

  @override
  set state(Map<String, UserProfile> value) {
    super.state = _latest = value;
    _scheduleSnapshot();
  }

  /// Writes the snapshot after [_snapshotWriteDelay], coalesced.
  void _scheduleSnapshot() {
    if (_snapshotWriter == null) return;
    _snapshotTimer ??= Timer(_snapshotWriteDelay, () {
      _snapshotTimer = null;
      _snapshotWriter?.call();
    });
  }

  /// Whether a restored name still needs relay verification.
  bool awaitingRefresh(String key) => _unrevalidated.contains(key);

  bool _isCached(String pubkey) =>
      state.containsKey(pubkey) && !_unrevalidated.contains(pubkey);

  /// Request a profile for [pubkey]. Returns immediately from cache if
  /// available, otherwise schedules a batch fetch.
  UserProfile? get(String pubkey) {
    _trackVerified([pubkey]);
    final key = pubkey.toLowerCase();
    _scheduleFetch(key);
    return state[key];
  }

  /// Whether [requestLinked] would ask the relay for [pubkey], or enroll it
  /// for the reconnect retry: it has no profile, or only a restored one not
  /// yet revalidated, no recent answer said it has none, and it isn't
  /// already enrolled. An enrolled key is asked again once after a failure
  /// and then only when the relay reconnects, so a lookup that failed on a
  /// live connection isn't resent on every rebuild. A key another lookup already has on the way still enrolls
  /// once, so a link to it is retried if that batch fails. A key only a
  /// background lookup has asked for is needed once more, so a link someone
  /// sees moves it to the foreground. Cheap, so a build can check it.
  bool needsLinkedLookup(String pubkey) {
    final key = pubkey.toLowerCase();
    if (_isCached(key)) return false;
    if (_background.contains(key)) return true;
    if (_linkedUnanswered.contains(key)) return false;
    final absent = _absentSince[key];
    return absent == null || DateTime.now().difference(absent) >= _absentFor;
  }

  /// Whether a surface that shows [pubkey]'s cached name should call
  /// [trackSeen]: a background lookup stored the profile without tracking
  /// its verified name. Cheap, so a build can check it.
  bool needsSeenTracking(String pubkey) =>
      _untracked.contains(pubkey.toLowerCase());

  /// Tracks the verified names of [pubkeys] someone sees whose profiles only
  /// a background lookup stored ([needsSeenTracking]); others are already
  /// tracked by whatever loaded them. Reads no kind 0.
  void trackSeen(Iterable<String> pubkeys) {
    final keys = [
      for (final pubkey in pubkeys)
        if (needsSeenTracking(pubkey)) pubkey.toLowerCase(),
    ];
    if (keys.isNotEmpty) _trackVerified(keys);
  }

  /// Notes the [keys] a background read answered, with a profile or that
  /// there is none, whose verified names nothing tracks yet. A cached
  /// profile keeps its mark as long as the cache keeps the profile; an
  /// answer that there is none leaves with its absent mark, after which a
  /// visible link looks the key up again and tracks it.
  void _noteUntracked(Iterable<String> keys) {
    final verified = ref.read(verifiedProfilesProvider.notifier);
    _untracked.addAll(keys.where(verified.needsTracking));
  }

  /// Whether a link someone sees to [pubkey] should call [requestLinked]:
  /// its profile needs a lookup ([needsLinkedLookup]), or only a background
  /// read answered for it, without tracking its verified name
  /// ([needsSeenTracking]). With no background reads this is exactly
  /// [needsLinkedLookup]. Cheap, so a build can check it.
  bool needsLinkedRequest(String pubkey) =>
      needsLinkedLookup(pubkey) || needsSeenTracking(pubkey);

  /// Requests profiles for keys named outside any roster, such as by
  /// identity links or edits. Restored profiles are revalidated, so a
  /// renamed key's link shows its current name, and a restored owner hint
  /// gets its signed profile; a key the relay just said has no profile is
  /// not asked again for [_absentFor]; and a failed batch is retried once
  /// at once, and again when the relay reconnects. Coalesced with every other lookup.
  void requestLinked(Iterable<String> pubkeys) =>
      _requestLinked(pubkeys, background: false);

  /// [requestLinked] for lookups nobody is waiting on: the keys are asked
  /// for only while no other lookup is pending or on the wire, on a flight
  /// of their own, and a later foreground lookup of one asks for it at once
  /// instead of waiting.
  void requestInBackground(Iterable<String> pubkeys) =>
      _requestLinked(pubkeys, background: true);

  void _requestLinked(Iterable<String> pubkeys, {required bool background}) {
    // Verified names matter only for a name someone sees: a background
    // lookup needs the profile alone, and a link that becomes visible later
    // tracks its key then, even when only a background read answered for it.
    if (!background) {
      _trackVerified([
        for (final pubkey in pubkeys)
          if (needsLinkedLookup(pubkey) || needsSeenTracking(pubkey)) pubkey,
      ]);
    }
    final keys = [
      for (final pubkey in pubkeys)
        // A key already waiting in the background is asked again only by
        // someone who sees it, never by another background ask.
        if (needsLinkedLookup(pubkey) &&
            !(background && _background.contains(pubkey.toLowerCase())))
          pubkey.toLowerCase(),
    ];
    if (keys.isEmpty) return;
    _linkedUnanswered.addAll(keys);
    // Bounded like the absent answers: the oldest unanswered key goes first.
    if (_linkedUnanswered.length > _maxAbsent) {
      while (_linkedUnanswered.length > _maxAbsent) {
        _linkedUnanswered.remove(_linkedUnanswered.first);
      }
      _background.retainAll(_linkedUnanswered);
    }
    if (background) {
      _background.addAll(keys);
    } else {
      // Someone sees these now: none waits for the foreground to idle.
      _background.removeAll(keys);
    }
    keys.forEach(_scheduleLinked);
    _reconnects ??= ref.listen(
      relaySessionProvider.select((session) => session.status),
      (previous, next) {
        if (next == SessionStatus.connected &&
            previous != SessionStatus.connected) {
          _linkedUnanswered.forEach(_scheduleLinked);
          if (_linkedUnanswered.any(
            (key) =>
                _inFlight.contains(key) || _backgroundInFlight.contains(key),
          )) {
            _retryAfterFlight = true;
          }
        }
      },
    );
  }

  /// Stores profiles another reader fetched with the batch filter, checked
  /// and admitted as a batch's are, and counts their keys as answered, so
  /// they aren't downloaded again. Returns whether they were stored.
  Future<bool> admit(List<NostrEvent> events) async {
    if (events.isEmpty) return true;
    final generation = _generation;
    final malformed = <String>{};
    if (!await _verifyAndMerge(
      events,
      generation,
      background: true,
      malformed: malformed,
    )) {
      return false;
    }
    final keys = {for (final event in events) event.pubkey.toLowerCase()};
    _noteUntracked(keys);
    // A restored name whose record couldn't be read is still checked again.
    _unrevalidated.removeAll(keys.difference(malformed));
    _linkedUnanswered.removeAll(keys);
    _retriedLive.removeAll(keys);
    _background.removeAll(keys);
    _backgroundPending.removeAll(keys);
    return true;
  }

  /// Stores a profile that was fetched or updated outside the batch loader.
  void put(UserProfile profile) {
    _publishProfiles(
      {...state, profile.pubkey.toLowerCase(): profile},
      [profile.pubkey.toLowerCase()],
    );
  }

  /// Resolves profiles through verified batch admission.
  ///
  /// Unlike [preload], failures propagate to callers whose result requires
  /// profile hydration. Set [refreshCached] for a full revalidation; otherwise
  /// cached profiles remain reusable within this scope.
  Future<Map<String, UserProfile>> resolve(
    List<String> pubkeys, {
    bool refreshCached = false,
  }) async {
    final requested = pubkeys.map((pubkey) => pubkey.toLowerCase()).toSet();
    _trackVerified(requested);
    final toFetch = requested
        .where((pubkey) => refreshCached || !_isCached(pubkey))
        .toList();
    final generation = _generation;
    final session = ref.read(relaySessionProvider.notifier);
    for (final batch in _profileQueryBatches(toFetch)) {
      if (!_isCurrent(generation)) {
        throw StateError('Profile request belongs to a retired cache');
      }
      final events = await session.fetchHistory(
        NostrFilters.profilesBatch(batch),
      );
      if (!await _verifyAndMerge(events, generation)) {
        throw StateError('Profile request belongs to a retired cache');
      }
    }
    if (!_isCurrent(generation)) {
      throw StateError('Profile request belongs to a retired cache');
    }
    _unrevalidated.removeAll(toFetch);
    return {for (final pubkey in requested) pubkey: ?state[pubkey]};
  }

  /// Preload profiles for a list of pubkeys (e.g. channel members).
  /// Returns whether the batch completed successfully.
  Future<bool> preload(List<String> pubkeys) {
    _trackVerified(pubkeys);
    final normalized = pubkeys.map((pk) => pk.toLowerCase()).toSet();
    final shared = normalized.where(_hasForegroundCheck).toList();
    if (shared.isNotEmpty) {
      final remaining = normalized.difference(shared.toSet());
      return Future.wait([
        ...shared.map((key) => _checks[key]!).toSet(),
        if (remaining.isNotEmpty) preload(remaining.toList()),
      ]).then((answers) => answers.every((ok) => ok));
    }
    // Restored profiles being revalidated already render; don't wait on them.
    final alreadyPending = normalized.any(
      (pk) => _pending.contains(pk) && !state.containsKey(pk),
    );
    // A batch already on the wire answers these; asking again would download
    // the same profiles twice.
    final flight = _flightCompleter;
    final awaitsFlight =
        flight != null &&
        normalized.any(
          (pk) => _inFlight.contains(pk) && !state.containsKey(pk),
        );
    final uncached = normalized
        .where(
          (pk) =>
              !state.containsKey(pk) &&
              !_pending.contains(pk) &&
              !_inFlight.contains(pk),
        )
        .toList();
    // Restored profiles already render; revalidate them without making the
    // caller wait on the network.
    normalized.where(_unrevalidated.contains).forEach(_scheduleFetch);
    if (uncached.isEmpty && !alreadyPending) {
      return awaitsFlight ? flight.done.future : Future.value(true);
    }
    _pending.addAll(uncached);
    _backgroundPending.removeAll(uncached);
    _background.removeAll(uncached);
    final completer = _batchCompleter ??= _ProfileBatch();
    _scheduleBatch();
    if (!awaitsFlight) return completer.done.future;
    return Future.wait([
      flight.done.future,
      completer.done.future,
    ]).then((results) => results.every((succeeded) => succeeded));
  }

  ProviderSubscription<SessionStatus>? _queueConnection;
  final _checks = <String, Future<bool>>{};
  final _missingChecks = <String, DateTime>{};

  void retryMissingNames(Iterable<String> keys) {
    for (final key in keys.toList()) {
      if (_missingChecks.remove(key) != null) _checks.remove(key);
    }
  }

  bool _hasCheck(String key) {
    final when = _missingChecks[key];
    if (when != null && DateTime.now().difference(when) >= _absentFor) {
      retryMissingNames([key]);
    }
    return _checks.containsKey(key);
  }

  void _rememberCheck(String key, Future<bool> answer) {
    _checks[key] = answer;
    _missingChecks.remove(key);
    unawaited(
      answer.then((ok) {
        if (!identical(_checks[key], answer)) return;
        if (!ok || _isCached(key)) {
          _checks.remove(key);
        } else {
          _missingChecks[key] = DateTime.now();
        }
      }),
    );
  }

  Future<bool> verifyQueueNames(List<String> keys) async =>
      (await unverifiedQueueNames(keys)).isEmpty;

  Future<Set<String>> unverifiedQueueNames(List<String> keys) async {
    if (ref.exists(relaySessionProvider)) {
      _queueConnection ??= ref.listen(
        relaySessionProvider.select((s) => s.status),
        (_, _) {
          _checks.clear();
          _missingChecks.clear();
        },
      );
    }
    final fresh = keys
        .where(
          (k) =>
              !_hasCheck(k) &&
              !_pending.contains(k) &&
              !_inFlight.contains(k) &&
              !_backgroundInFlight.contains(k),
        )
        .toList();
    if (fresh.isNotEmpty) {
      final skipped = <String>{};
      final batch = refresh(fresh, skipped: skipped);
      for (final key in fresh) {
        _rememberCheck(key, batch.then((ok) => ok && !skipped.contains(key)));
      }
    }
    // Only the caller joins different flights. Visible names must be able
    // to retry immediately even while an unrelated background read stalls.
    final failed = <String>{};
    await Future.wait(
      keys.map((key) async {
        if (!_checks.containsKey(key)) {
          final answer = _pending.contains(key)
              ? _batchCompleter!.verified(key)
              : _inFlight.contains(key)
              ? _flightCompleter!.verified(key)
              : _backgroundFlight!.future.then(
                  (skipped) => !skipped.contains(key),
                );
          _rememberCheck(key, answer);
        }
        if (!await _checks[key]!) failed.add(key);
      }),
    );
    return failed;
  }

  /// Force-refresh profiles for identity-sensitive gates.
  ///
  /// Unlike [preload], this fetches cached pubkeys too so stale human profiles
  /// cannot be trusted after a verified agent-owner profile was published.
  Future<bool> refresh(List<String> pubkeys, {Set<String>? skipped}) async {
    final normalized = pubkeys
        .map((pubkey) => pubkey.toLowerCase())
        .where((pubkey) => pubkey.isNotEmpty)
        .toSet()
        .toList();
    if (normalized.isEmpty) return true;
    _trackVerified(normalized);
    final generation = _generation;
    try {
      final session = ref.read(relaySessionProvider.notifier);
      for (final batch in _profileQueryBatches(normalized)) {
        if (!_isCurrent(generation)) return false;
        final events = await session.fetchHistory(
          NostrFilters.profilesBatch(batch),
        );
        if (!_isCurrent(generation)) return false;
        if (!await _verifyAndMerge(events, generation, malformed: skipped)) {
          return false;
        }
      }
      _answered(
        normalized.where((key) => !(skipped?.contains(key) ?? false)).toList(),
      );
      if (skipped != null && skipped.isNotEmpty) {
        _afterFlight(skipped, failed: true);
      }
      return true;
    } catch (error) {
      if (_isCurrent(generation) &&
          (error is! RelayClosedException ||
              classifyRelayClosed(error.message) !=
                  RelayClosedClass.terminal)) {
        for (final key in normalized) {
          final check = _checks[key];
          if (check == null || !_linkedUnanswered.contains(key)) continue;
          unawaited(
            check.then((ok) {
              if (!ok &&
                  _isCurrent(generation) &&
                  !_hasCheck(key) &&
                  _linkedUnanswered.contains(key) &&
                  ref.read(relaySessionProvider).status ==
                      SessionStatus.connected &&
                  _retriedLive.add(key)) {
                _scheduleLinked(key);
              }
            }),
          );
        }
      }
      return false;
    }
  }

  /// Applies a live kind:0 profile event to the cache.
  ///
  /// Surfaces that keep a participant-scoped profile subscription can use this
  /// to update names and avatars without discarding the rest of the cache.
  void cacheProfileEvent(NostrEvent event) {
    if (event.kind != 0) return;
    final updated = Map<String, UserProfile>.from(state);
    if (_cacheProfileEvent(event, updated)) {
      _publishProfiles(updated, [event.pubkey]);
    }
  }

  /// Anyone whose name is needed may also have a NIP-FI verified name.
  void _trackVerified(Iterable<String> pubkeys) {
    final keys = [for (final pubkey in pubkeys) pubkey.toLowerCase()];
    var seenCached = false;
    for (final key in keys) {
      if (_untracked.remove(key) && _latest.containsKey(key)) {
        seenCached = true;
      }
    }
    // A cached name someone now sees can be saved for the next launch.
    if (seenCached) _scheduleSnapshot();
    ref.read(verifiedProfilesProvider.notifier).track(keys);
  }

  /// Schedules a linked key on the path it was asked for.
  void _scheduleLinked(String pubkey) => _background.contains(pubkey)
      ? _scheduleBackground(pubkey)
      : _scheduleFetch(pubkey);

  // A Solo check may be waiting on a speculative read. Only share
  // foreground work with someone who needs a visible name now.
  bool _hasForegroundCheck(String key) =>
      !_backgroundInFlight.contains(key) && _hasCheck(key);

  void _scheduleFetch(String pubkey) {
    if (_hasForegroundCheck(pubkey) ||
        _isCached(pubkey) ||
        _pending.contains(pubkey) ||
        _inFlight.contains(pubkey)) {
      return;
    }
    // Someone needs it now: it no longer waits for the foreground to idle.
    _backgroundPending.remove(pubkey);
    _background.remove(pubkey);
    _pending.add(pubkey);
    _batchCompleter ??= _ProfileBatch();
    _scheduleBatch();
  }

  void _answered(Iterable<String> batch, {bool background = false}) {
    // Confirmed by the relay, whether or not it still has a profile; a
    // restored name whose record couldn't be read is checked again.
    _unrevalidated.removeAll(batch);
    _linkedUnanswered.removeAll(batch);
    _retriedLive.removeAll(batch);
    _background.removeAll(batch);
    if (background) _noteUntracked(batch);
    final answered = DateTime.now();
    for (final pubkey in batch) {
      if (state.containsKey(pubkey)) continue;
      // Reinserted at the end, so the oldest answer is evicted first.
      _absentSince
        ..remove(pubkey)
        ..[pubkey] = answered;
      if (_absentSince.length > _maxAbsent) {
        final evicted = _absentSince.keys.first;
        _absentSince.remove(evicted);
        if (!state.containsKey(evicted)) _untracked.remove(evicted);
      }
    }
  }

  Future<void> _flushPending() async {
    _batchTimer = null;
    if (_pending.isEmpty) return;

    final pubkeys = _pending.toList();
    _pending.clear();
    final completer = _batchCompleter ?? _ProfileBatch();
    _batchCompleter = null;
    _flightCompleter = completer;

    _flushInFlight = true;
    _inFlight.addAll(pubkeys);
    final generation = _generation;
    var succeeded = false;
    var result = (unanswered: pubkeys.toSet(), failed: false);
    try {
      result = await _fetchProfiles(
        pubkeys,
        generation,
        skipped: completer.skipped,
        onAnswered: () {
          // All requested pages are ready.
          succeeded = true;
          completer.done.complete(true);
        },
      );
    } finally {
      if (_isCurrent(generation)) {
        _inFlight.removeAll(pubkeys);
        _afterFlight(result.unanswered, failed: result.failed);
      }
      if (!completer.done.isCompleted) completer.done.complete(succeeded);
      if (identical(_flightCompleter, completer)) _flightCompleter = null;
      _flushInFlight = false;
      if (ref.mounted) {
        if (_pending.isNotEmpty) {
          _scheduleBatch();
        } else {
          _scheduleBackgroundBatch();
        }
      }
    }
  }

  void _scheduleBackground(String pubkey) {
    if (_hasCheck(pubkey) ||
        _isCached(pubkey) ||
        _pending.contains(pubkey) ||
        _inFlight.contains(pubkey) ||
        _backgroundInFlight.contains(pubkey)) {
      return;
    }
    _backgroundPending.add(pubkey);
    _scheduleBackgroundBatch();
  }

  bool get _foregroundBusy =>
      _flushInFlight || _pending.isNotEmpty || _batchTimer != null;

  /// Starts a background batch once the foreground is idle; a foreground
  /// flight that ends calls this again.
  void _scheduleBackgroundBatch() {
    if (_backgroundFlushing || _backgroundPending.isEmpty || _foregroundBusy) {
      return;
    }
    _backgroundTimer ??= Timer(
      const Duration(milliseconds: 50),
      _flushBackground,
    );
  }

  Future<void> _flushBackground() async {
    _backgroundTimer = null;
    if (!ref.mounted || _foregroundBusy || _backgroundFlushing) return;
    final pubkeys = _backgroundPending
        .where((key) => !_hasCheck(key) && !_isCached(key))
        .toList();
    _backgroundPending.clear();
    if (pubkeys.isEmpty) return;
    _backgroundFlushing = true;
    final flight = _backgroundFlight = Completer<Set<String>>();
    final skipped = <String>{};
    _backgroundInFlight.addAll(pubkeys);
    final generation = _generation;
    var result = (unanswered: pubkeys.toSet(), failed: false);
    try {
      result = await _fetchProfiles(
        pubkeys,
        generation,
        background: true,
        skipped: skipped,
      );
    } finally {
      if (_isCurrent(generation)) {
        _backgroundInFlight.removeAll(pubkeys);
        _afterFlight(result.unanswered, failed: result.failed);
      }
      flight.complete({...result.unanswered, ...skipped});
      _backgroundFlight = null;
      _backgroundFlushing = false;
      if (ref.mounted) _scheduleBackgroundBatch();
    }
  }

  /// Fetches [pubkeys] page by page and stores each page's answers. Calls
  /// [onAnswered] once every page is stored. Returns the keys no page
  /// answered, and whether the lookup failed in a way worth retrying.
  Future<({Set<String> unanswered, bool failed})> _fetchProfiles(
    List<String> pubkeys,
    int generation, {
    void Function()? onAnswered,
    bool background = false,
    Set<String>? skipped,
  }) async {
    final unanswered = pubkeys.toSet();
    final malformed = skipped ?? <String>{};
    try {
      final session = ref.read(relaySessionProvider.notifier);
      var remaining = pubkeys.length;
      for (final batch in _profileQueryBatches(pubkeys)) {
        if (!_isCurrent(generation)) break;
        final events = await session.fetchHistory(
          NostrFilters.profilesBatch(batch),
        );
        if (!_isCurrent(generation)) break;
        if (!await _verifyAndMerge(
          events,
          generation,
          background: background,
          malformed: malformed,
        )) {
          break;
        }
        final answered = batch
            .where((key) => !malformed.contains(key))
            .toList();
        _answered(answered, background: background);
        unanswered.removeAll(answered);
        remaining -= batch.length;
        if (remaining == 0) onAnswered?.call();
      }
      return (unanswered: unanswered, failed: malformed.isNotEmpty);
    } catch (error) {
      // Non-gating callers show pubkeys, or the restored profile, until a
      // later lookup answers. A refusal or server deadline would repeat.
      return (
        unanswered: unanswered,
        failed:
            error is! RelayClosedException ||
            classifyRelayClosed(error.message) != RelayClosedClass.terminal,
      );
    }
  }

  /// Retries after a flight: what a reconnect asked again during it, and
  /// once more on a live connection the linked keys a failed flight left
  /// [unanswered]; after that, only a reconnect retries them. A marker
  /// lasts as long as its key stays linked, which also bounds the markers.
  void _afterFlight(Set<String> unanswered, {required bool failed}) {
    if (_retryAfterFlight && ref.mounted) {
      _retryAfterFlight = false;
      _linkedUnanswered.forEach(_scheduleLinked);
    }
    if (failed &&
        ref.mounted &&
        ref.read(relaySessionProvider).status == SessionStatus.connected) {
      for (final pubkey in unanswered) {
        if (_linkedUnanswered.contains(pubkey) && _retriedLive.add(pubkey)) {
          final joined = _checks[pubkey];
          if (joined == null) {
            _scheduleLinked(pubkey);
          } else {
            final generation = _generation;
            unawaited(
              joined.then((_) {
                if (_isCurrent(generation) &&
                    _linkedUnanswered.contains(pubkey)) {
                  _scheduleLinked(pubkey);
                }
              }),
            );
          }
        }
      }
      _retriedLive.retainAll(_linkedUnanswered);
    }
  }

  Iterable<List<String>> _profileQueryBatches(List<String> pubkeys) sync* {
    for (
      var start = 0;
      start < pubkeys.length;
      start += _maximumProfilesPerQuery
    ) {
      final end = start + _maximumProfilesPerQuery;
      yield pubkeys.sublist(start, end < pubkeys.length ? end : pubkeys.length);
    }
  }

  void _scheduleBatch() {
    if (_flushInFlight) return;
    _batchTimer ??= Timer(const Duration(milliseconds: 50), _flushPending);
  }

  Future<bool> _verifyAndMerge(
    List<NostrEvent> events,
    int generation, {
    bool background = false,
    Set<String>? malformed,
  }) {
    // Both refresh and preload share one worker slot. Keep this queue across
    // community changes so an old worker cannot overlap a new community's job.
    // Background work has a slot of its own, so it never delays them; a merge
    // reads the state current when its parsing ends, so the two can't undo
    // each other.
    final queue = background
        ? _backgroundVerificationQueue
        : _verificationQueue;
    final result = queue.then((_) async {
      if (!_isCurrent(generation)) return false;
      // Match live-cache admission before parsing. In particular, a malformed
      // stale profile must not fail a refresh that previously ignored it.
      final pending = [
        for (final event in events)
          if (event.kind == 0 &&
              _admits(
                event.pubkey.toLowerCase(),
                event.createdAt,
                event.id,
                evidence: carriesOwnerAttestation(event),
              ))
            event,
      ];
      if (pending.isEmpty) return true;
      final parse = ref.read(profileEventBatchParserProvider);
      List<ParsedProfileEvent> profiles;
      try {
        profiles = await parse(pending);
      } catch (_) {
        if (!background && malformed == null) rethrow;
        // A lookup nobody waits on keeps the peers of a malformed profile:
        // the batch is parsed again in one call that leaves out what fails.
        if (!_isCurrent(generation)) return false;
        profiles = await parseProfileEventBatchSkippingMalformed(pending);
        final parsed = {for (final p in profiles) p.profile.pubkey};
        malformed?.addAll(
          pending
              .map((event) => event.pubkey.toLowerCase())
              .where((key) => !parsed.contains(key)),
        );
      }
      if (!_isCurrent(generation)) return false;
      _mergeParsedProfiles(profiles);
      return true;
    });
    // Callers receive the original error; only the sequencing tail recovers so
    // one rejected batch does not poison all future refreshes.
    final tail = result.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {},
    );
    if (background) {
      _backgroundVerificationQueue = tail;
    } else {
      _verificationQueue = tail;
    }
    return result;
  }

  bool _isCurrent(int generation) => ref.mounted && generation == _generation;

  void _mergeParsedProfiles(List<ParsedProfileEvent> profiles) {
    // Read the current state after the isolate completes: live events and other
    // batches may have installed newer profiles while this batch was parsing.
    final updated = Map<String, UserProfile>.from(state);
    var changed = false;
    for (final parsed in profiles) {
      if (!_admits(
        parsed.profile.pubkey,
        parsed.createdAt,
        parsed.eventId,
        evidence: parsed.profile.ownerEvidence != null,
      )) {
        continue;
      }
      _legacyProfiles.remove(parsed.profile.pubkey);
      updated[parsed.profile.pubkey] = parsed.profile;
      _profileEventOrders[parsed.profile.pubkey] = (
        createdAt: parsed.createdAt,
        eventId: parsed.eventId,
      );
      changed = true;
    }
    if (changed) {
      _publishProfiles(updated, profiles.map((p) => p.profile.pubkey));
    }
  }

  bool _isNewer(String pubkey, int createdAt, String eventId) {
    final current = _profileEventOrders[pubkey];
    return current == null ||
        createdAt > current.createdAt ||
        (createdAt == current.createdAt &&
            eventId.compareTo(current.eventId) < 0);
  }

  /// Whether a profile event replaces the stored one: it is newer, or it is
  /// the same event filling missing profile fields, owner evidence or an
  /// unknown agent declaration in a restored snapshot.
  bool _admits(
    String pubkey,
    int createdAt,
    String eventId, {
    required bool evidence,
  }) =>
      _isNewer(pubkey, createdAt, eventId) ||
      (_profileEventOrders[pubkey]?.eventId == eventId &&
          (_legacyProfiles.contains(pubkey) ||
              (evidence && state[pubkey]?.ownerEvidence == null) ||
              state[pubkey]?.declaresAgent == null));

  bool _cacheProfileEvent(NostrEvent event, Map<String, UserProfile> profiles) {
    if (event.kind != 0) return false;
    final pubkey = event.pubkey.toLowerCase();
    if (!_admits(
      pubkey,
      event.createdAt,
      event.id,
      evidence: carriesOwnerAttestation(event),
    )) {
      return false;
    }
    profiles[pubkey] = parseProfileEvent(event).profile;
    _legacyProfiles.remove(pubkey);
    _profileEventOrders[pubkey] = (
      createdAt: event.createdAt,
      eventId: event.id,
    );
    return true;
  }
}

/// Profile history parser, isolated from provider state so batch completion can
/// be delayed independently of relay delivery.
final profileEventBatchParserProvider =
    Provider<Future<List<ParsedProfileEvent>> Function(List<NostrEvent>)>(
      (ref) => parseProfileEventBatch,
    );

final userCacheProvider =
    NotifierProvider<UserCacheNotifier, Map<String, UserProfile>>(
      UserCacheNotifier.new,
    );
