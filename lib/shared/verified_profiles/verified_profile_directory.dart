import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../relay/gif_capability.dart';
import '../relay/relay.dart';
import '../relay/nip11_document.dart';
import '../relay/relay_document.dart';
import 'verified_profile.dart';
import 'verified_profile_discovery_fetch.dart';
import 'verified_profile_proof.dart';

const _wantedLimit = 1024;

/// Records kept after their subject stops being tracked. A roster larger than
/// [_wantedLimit] keeps evicting and re-tracking the same people; their last
/// known names stay on screen, unchecked, instead of blinking to fallbacks.
const _cachedHeadLimit = 4 * _wantedLimit;
const _eoseTimeout = Duration(seconds: 10);
const _discoveryRefresh = Duration(minutes: 5);

/// A relay returns one current projection per subject; a few duplicates are
/// tolerated, a flood before EOSE fails the batch instead of buffering it.
const _maxEarlyPerSubject = 4;

/// Batches smaller than [verifiedProfileBatchSize] allowed before the smallest
/// are merged into the next new one until it fills a batch.
const _maxPartialBatches = 4;

/// Subjects one [VerifiedProfilesNotifier.confirmedExport] lists at most.
const verifiedProfileExportLimit = 256;

class _Batch {
  _Batch(this.subjects, this.interest, this.factEpoch);
  final List<String> subjects;

  /// The notifier's fact epoch when the subscription opened. Its snapshot
  /// confirms nothing for the notification extension if the epoch moved
  /// before EOSE, as when the extension's sign-in changed mid-response.
  final int factEpoch;

  /// The newest interest when the batch opened. A subject whose interest is
  /// newer was evicted and tracked again since, which dropped its `_checked`
  /// mark and maybe its cached head, so the batch must be read again.
  final int interest;
  final List<NostrEvent> early = [];

  /// Live events awaiting proof, newest per subject, so a fast stream cannot
  /// queue unbounded work.
  final Map<String, NostrEvent> pending = {};
  Future<void> tail = Future.value();

  /// The relay retried this subscription. Its replay resumes from the last
  /// event and skips events already delivered, so it is not a snapshot: the
  /// next sync replaces the batch with a fresh subscription.
  bool stale = false;

  /// Bumped by each retry, so a job that awaited proof across one doesn't
  /// promote records the retry left unchecked.
  int retries = 0;

  /// Subjects that were checked when the retry began, checked again at the
  /// replay's EOSE.
  final Set<String> resume = {};

  /// The relay sent something before EOSE that the snapshot could not use,
  /// such as an oversized or malformed event. Its silence about a subject then
  /// proves nothing to the notification extension.
  bool tainted = false;
  void Function()? unsubscribe;

  /// Retires this batch so the next sync can reopen it.
  void Function() fail = () {};
  Timer? timeout;
  bool active = true;
  bool ready = false;
  int candidates = 0;

  void stop() {
    active = false;
    timeout?.cancel();
    unsubscribe?.call();
    unsubscribe = null;
  }
}

/// Verified profiles for the community's currently relevant subjects, keyed by
/// lowercase pubkey. Empty unless a successful discovery enables the feature.
///
/// Records survive disconnects as `checked: false` (cached) and are only
/// reconciled by a completed subscription on the current connection.
class VerifiedProfilesNotifier extends Notifier<Map<String, VerifiedProfile>> {
  late final Map<String, int> _wanted = newInterestMap();
  final Map<String, NostrEvent> _heads = {};
  final Set<String> _checked = {};

  /// What the relay itself confirmed for the notification extension, per
  /// subject: the exact signed head it sent, or a clean absence, and when.
  /// Recorded only from an accepted live head or a complete, non-retried
  /// response whose head still wins; never rebuilt from [_heads] or
  /// [_checked], so a truncated response, a retry's replay, a publish or a
  /// discovery refresh cannot renew a name. A newer head seen any other way
  /// moves its subject's fact without renewing it ([_advance]).
  final Map<String, _ExportFact> _facts = {};

  /// Bumped whenever recorded facts stop applying: a community or signer
  /// change, a disable, or a new [bindExportSession]. A proof or discovery
  /// read begun under an older epoch records nothing.
  int _factEpoch = 0;

  /// The notification sign-in set by [bindExportSession].
  String? _exportBinding;

  /// What [_exportBinding] was last confirmed, if anything, kept when a
  /// community change forgets its facts before the exporter has moved on, so
  /// that [bindExportSession] can still hand it over.
  ({String binding, VerifiedProfileExport? export})? _farewell;
  final Map<String, _Batch> _batches = {};
  VerifiedProfileAuthority? _authority;
  bool _enabled = false;
  bool _discoveryFresh = false;

  /// The relay's HTTPS origin when the fresh discovery came from it, else
  /// null. Only such a discovery can confirm the signer, or that the feature
  /// is off, to the notification extension.
  String? _discoveryOrigin;

  /// When a discovery from [_discoveryOrigin] last confirmed the signer, or
  /// that the feature is off, in Unix milliseconds.
  int? _authorityConfirmedAt;
  bool _connected = false;
  bool _discoveryInFlight = false;

  /// The NIP-11 document arrived on this connection, whether or not its
  /// profile discovery parsed: [requestRelayDocument] has what it asked for.
  bool _documentRead = false;

  /// Something other than a tracked profile needs the NIP-11 document, so it
  /// is read on each connection even when no one is tracked.
  bool _documentWanted = false;
  Completer<void>? _discoveryDone;
  bool _scheduled = false;
  int _generation = 0;
  int _interest = 0;
  (String, String?)? _scope;
  Timer? _refreshTimer;

  /// The interest map, insertion-ordered by interest. Tests override this to
  /// count how many entries eviction visits.
  @visibleForTesting
  Map<String, int> newInterestMap() => {};

  @override
  Map<String, VerifiedProfile> build() {
    final scope = ref.watch(
      relayConfigProvider.select((config) => (config.baseUrl, config.nsec)),
    );
    final status = ref.watch(
      relaySessionProvider.select((session) => session.status),
    );
    if (_scope != null && _scope != scope) {
      _keepFarewell();
      _resetCommunity();
    }
    _scope = scope;
    final generation = ++_generation;
    _connected = status == SessionStatus.connected;
    _stopBatches();
    _discoveryFresh = false;
    _discoveryOrigin = null;
    _authorityConfirmedAt = null;
    _discoveryInFlight = false;
    _documentRead = false;
    ref.onDispose(() {
      _generation++;
      _stopBatches();
      _refreshTimer?.cancel();
      _refreshTimer = null;
    });
    if (_connected && (_wanted.isNotEmpty || _documentWanted)) {
      Future.microtask(() => _onConnected(generation));
    }
    return _snapshot();
  }

  void _resetCommunity() {
    _wanted.clear();
    _heads.clear();
    _clearFacts();
    _authority = null;
    _enabled = false;
  }

  void _stopBatches() {
    for (final batch in _batches.values) {
      batch.stop();
    }
    _batches.clear();
    _checked.clear();
  }

  /// The people a profile search found ([searchedPeople]). Waits for
  /// discovery when the relay's authority is not known yet, and keeps only
  /// heads with a valid signature. A kept head also names its subject here,
  /// so the search's rows show their verified names at once.
  Future<List<SearchedPerson>> searched(List<NostrEvent> events) {
    final heads = [
      for (final event in events)
        if (event.kind == verifiedProfileKind) event,
    ];
    // Without heads there is nothing to wait for or prove: answer at once.
    if (heads.isEmpty) return SynchronousFuture(searchedPeople(events, null));
    return _searchedWithHeads(events, heads);
  }

  Future<List<SearchedPerson>> _searchedWithHeads(
    List<NostrEvent> events,
    List<NostrEvent> heads,
  ) async {
    final generation = _generation;
    if (_authority == null && !_discoveryFresh) {
      unawaited(_refreshDiscovery(generation));
      await _discoveryDone?.future;
    }
    final authority = _enabled ? _authority : null;
    if (authority == null) return searchedPeople(events, null);
    final epoch = _factEpoch;
    final proven = Set<NostrEvent>.identity()..addAll(await _prove(heads));
    if (generation == _generation && authority == _authority && ref.mounted) {
      track([
        for (final head in proven) ?verifiedProfileSubject(head, authority),
      ]);
      final replaced = _accept(proven.toList(), authority);
      if (epoch == _factEpoch) _advance(replaced);
      _publish();
    }
    return searchedPeople([
      for (final event in events)
        if (event.kind != verifiedProfileKind || proven.contains(event)) event,
    ], authority);
  }

  /// Whether [track] would add [pubkey]: it is a key this directory can
  /// check and isn't tracked yet. Cheap, so a build can check it.
  bool needsTracking(String pubkey) {
    final key = pubkey.trim().toLowerCase();
    return _validKey.hasMatch(key) && !_wanted.containsKey(key);
  }

  static final _validKey = RegExp(r'^[0-9a-f]{64}$');

  /// Marks [pubkeys] relevant. Repeated calls coalesce into one scheduling pass.
  void track(Iterable<String> pubkeys) {
    var added = false;
    for (final raw in pubkeys) {
      final key = raw.trim().toLowerCase();
      if (!_validKey.hasMatch(key)) continue;
      added |= !_wanted.containsKey(key);
      _wanted[key] ??= ++_interest;
    }
    // A key's interest is set once, when it is inserted, so the map's
    // insertion order is interest order and the oldest keys come first. Take
    // them in one pass: a scan per eviction made one 4,000-member roster take
    // ~300 ms on device, and even `keys.first` per eviction is quadratic,
    // because each new iterator skips the slots earlier removals left behind.
    final overflow = _wanted.length - _wantedLimit;
    if (overflow > 0) {
      for (final oldest in _wanted.keys.take(overflow).toList()) {
        _wanted.remove(oldest);
        _checked.remove(oldest);
        _facts.remove(oldest);
      }
      _trimCachedHeads();
      added = true;
    }
    if (!added) return;
    // A fresh answer stands, though it named no authority: the document is
    // read at connect, and again on the refresh timer, not for each person.
    if (_authority == null &&
        !_discoveryInFlight &&
        !_discoveryFresh &&
        _connected) {
      unawaited(_refreshDiscovery(_generation));
    } else {
      _schedule(_generation);
      // The read that made it fresh found nothing tracked to arm a refresh
      // for, and a disabled community never reaches the batch sync that arms
      // one: arm it with the first profile tracked.
      if (_discoveryFresh && _refreshTimer == null) _armRefresh(_generation);
    }
  }

  /// Drops the oldest untracked records past [_cachedHeadLimit], in one pass.
  void _trimCachedHeads() {
    var excess = _heads.length - _cachedHeadLimit;
    if (excess <= 0) return;
    final drop = <String>[];
    for (final key in _heads.keys) {
      if (_wanted.containsKey(key)) continue;
      drop.add(key);
      if (--excess == 0) break;
    }
    drop.forEach(_heads.remove);
  }

  void _ensureDiscovery() {
    // Reopening Chats must not bring a scheduled discovery retry forward.
    if (_discoveryFresh || _refreshTimer?.isActive == true) return;
    unawaited(_refreshDiscovery(_generation));
  }

  /// Asks for the community's NIP-11 document to be read into
  /// [relayDocumentProvider], now if connected and it has not been read on
  /// this connection, and on every connection after. Shares the read that
  /// profile discovery makes, so it costs no request of its own.
  void requestRelayDocument() {
    _documentWanted = true;
    if (!_connected || _discoveryInFlight || _documentRead) return;
    final generation = _generation;
    scheduleMicrotask(() {
      if (generation == _generation) unawaited(_refreshDiscovery(generation));
    });
  }

  /// Reads the community's NIP-11 document now, for a caller that cannot wait
  /// for the next scheduled read (a failed one is not tried again for five
  /// minutes): starts the discovery read, or joins the one already out.
  /// Completes when it has settled, read or not; the document is in
  /// [relayDocumentProvider] if it was.
  Future<void> refreshRelayDocument() {
    _documentWanted = true;
    if (!_connected) return Future.value();
    if (_discoveryInFlight) return _discoveryDone?.future ?? Future.value();
    return _refreshDiscovery(_generation);
  }

  Future<void> _onConnected(int generation) async {
    if (generation != _generation) return;
    await _refreshDiscovery(generation);
  }

  void _armRefresh(int generation) {
    _refreshTimer?.cancel();
    _refreshTimer = null;
    if (generation != _generation || !_connected || _wanted.isEmpty) return;
    _refreshTimer = Timer(_discoveryRefresh, () {
      unawaited(_refreshDiscovery(generation));
    });
  }

  Future<void> _refreshDiscovery(int generation) async {
    if (_discoveryInFlight || generation != _generation || !_connected) return;
    _discoveryInFlight = true;
    final done = _discoveryDone = Completer<void>();
    try {
      // The relay the document is fetched from, taken before the await: a
      // community switch while it is out must not file the old relay's
      // document under the new one.
      final baseUrl = ref.read(relayConfigProvider).baseUrl;
      final base = Uri.parse(baseUrl);
      final epoch = _factEpoch;
      final Nip11Document discovery;
      try {
        discovery = await ref.read(verifiedProfileDiscoveryFetchProvider)();
      } catch (error) {
        if (generation == _generation) {
          final absent =
              error is Nip11StatusException &&
              (error.statusCode == 404 || error.statusCode == 410);
          final known = ref.read(relayDocumentProvider) != null;
          if (absent && !known) {
            // A relay with no document has nothing in one: an answer, as
            // buzz_v1 discovery reads it, not a failure to retry.
            ref.read(relayDocumentProvider.notifier).update(baseUrl, null);
          } else if (absent) {
            // A document read before, now gone: it stands, with what it
            // offers, and the read is a failure a refresh retries.
            ref.read(relayDocumentLostProvider.notifier).set(baseUrl, true);
          } else {
            ref
                .read(relayDocumentReadFailedProvider.notifier)
                .set(baseUrl, true);
          }
        }
        rethrow;
      }
      if (generation != _generation) return;
      ref.read(gifCapabilityProvider(base)).update(discovery.document);
      ref
          .read(relayDocumentProvider.notifier)
          .update(baseUrl, discovery.document);
      _documentRead = true;
      final result = parseVerifiedProfileDiscovery(discovery.document);
      _discoveryFresh = true;
      // A redirect elsewhere, or a transport that hides the final URL, still
      // serves the UI but tells the notification extension nothing, and so
      // does a read begun before the extension's sign-in changed.
      if (epoch == _factEpoch && discovery.isFromHttpsOrigin(base)) {
        _discoveryOrigin = base.origin;
        _authorityConfirmedAt = clock.now().millisecondsSinceEpoch;
      } else {
        _discoveryOrigin = null;
        _authorityConfirmedAt = null;
      }
      switch (result) {
        case VerifiedProfilesDisabled():
          // Hide marks but keep the historical records. Nothing confirmed
          // before the disable may be shared once the feature returns.
          _enabled = false;
          _stopBatches();
          _clearFacts();
        case VerifiedProfilesEnabled(:final authority):
          if (_authority != null && _authority!.pubkey != authority.pubkey) {
            _stopBatches();
            _heads.clear();
            _clearFacts();
          }
          _authority = authority;
          _enabled = true;
          _schedule(generation);
      }
      ref.read(verifiedNamesEnabledProvider.notifier)._update(_enabled);
    } catch (error) {
      // Failed or malformed discovery is not a disable: keep the last state,
      // but it is no longer fresh.
      if (generation == _generation) {
        _discoveryFresh = false;
        _discoveryOrigin = null;
        _authorityConfirmedAt = null;
      }
      debugPrint('[VerifiedProfiles] discovery failed: $error');
    } finally {
      if (identical(_discoveryDone, done)) _discoveryDone = null;
      done.complete();
      if (generation == _generation) {
        _discoveryInFlight = false;
        _armRefresh(generation);
        _publish();
      }
    }
  }

  void _schedule(int generation) {
    if (_scheduled) return;
    _scheduled = true;
    scheduleMicrotask(() {
      _scheduled = false;
      if (generation == _generation) _syncBatches(generation);
    });
  }

  void _syncBatches(int generation) {
    final authority = _authority;
    if (!_connected || !_enabled || authority == null) {
      _publish();
      return;
    }
    // Keep every open batch whose subjects are all still tracked since it
    // opened, so newly tracked people get a batch of their own instead of
    // re-reading everyone already checked. A retried batch is replaced so a
    // fresh snapshot can prove absence, and a batch that lost a subject to
    // eviction is replaced too, even if the subject was tracked again.
    for (final id in _batches.keys.toList()) {
      final batch = _batches[id]!;
      if (!batch.stale &&
          batch.subjects.every(
            (subject) => (_wanted[subject] ?? 1 << 62) <= batch.interest,
          )) {
        continue;
      }
      _close(id);
    }
    var uncovered = _uncoveredSubjects();
    if (uncovered.isEmpty) {
      if (_refreshTimer == null) _armRefresh(generation);
      _publish();
      return;
    }
    // Small additions each open a small batch. Past a few of those, merge the
    // smallest into the new subjects until they fill a batch, so the
    // subscription count stays near the minimum while re-reading as few
    // checked subjects as possible.
    final partial = [
      for (final batch in _batches.entries)
        if (batch.value.subjects.length < verifiedProfileBatchSize) batch,
    ];
    if (partial.length >= _maxPartialBatches) {
      partial.sort(
        (a, b) => a.value.subjects.length.compareTo(b.value.subjects.length),
      );
      // Retire at least one unless the new subjects split evenly, since
      // they can add a partial batch of their own.
      var size = uncovered.length;
      var retired = size % verifiedProfileBatchSize == 0;
      for (final MapEntry(:key, :value) in partial) {
        if (retired && size >= verifiedProfileBatchSize) break;
        size += value.subjects.length;
        retired = true;
        _close(key);
      }
      uncovered = _uncoveredSubjects();
    }
    for (var i = 0; i < uncovered.length; i += verifiedProfileBatchSize) {
      final end = i + verifiedProfileBatchSize;
      final chunk = uncovered.sublist(
        i,
        end < uncovered.length ? end : uncovered.length,
      );
      unawaited(_open(chunk.join(':'), chunk, authority, generation));
    }
    if (_refreshTimer == null) _armRefresh(generation);
    _publish();
  }

  void _close(String id) {
    final batch = _batches.remove(id)!..stop();
    _checked.removeAll(batch.subjects);
  }

  /// Tracked subjects no open batch covers, oldest interest first.
  List<String> _uncoveredSubjects() {
    final covered = {for (final batch in _batches.values) ...batch.subjects};
    return [
      for (final key in _wanted.keys)
        if (!covered.contains(key)) key,
    ];
  }

  Future<void> _open(
    String id,
    List<String> chunk,
    VerifiedProfileAuthority authority,
    int generation,
  ) async {
    final batch = _Batch(chunk, _interest, _factEpoch);
    _batches[id] = batch;
    void fail() {
      if (!batch.active) return;
      batch.stop();
      if (_batches[id] == batch) _batches.remove(id);
      _checked.removeAll(chunk);
      _publish();
      // No hot retry: the next discovery refresh, reconnect or tracked
      // subject reopens it.
    }

    batch.fail = fail;

    batch.timeout = Timer(_eoseTimeout, fail);
    try {
      final unsubscribe = await ref
          .read(relaySessionProvider.notifier)
          .subscribeWithStatus(
            NostrFilter(
              kinds: const [verifiedProfileKind],
              authors: [authority.pubkey],
              tags: {'#d': chunk},
              limit: chunk.length,
            ),
            (event) => _onEvent(batch, event, authority, generation),
            onStatusChanged: (status) => switch (status) {
              RelaySubscriptionStatus.ready => _onEose(
                batch,
                authority,
                generation,
              ),
              RelaySubscriptionStatus.retrying => _onRetry(batch),
            },
            onClosed: (_) => fail(),
          );
      if (!batch.active || generation != _generation) {
        unsubscribe();
      } else {
        batch.unsubscribe = unsubscribe;
      }
    } catch (error) {
      debugPrint('[VerifiedProfiles] subscribe failed: $error');
      fail();
    }
  }

  void _onEvent(
    _Batch batch,
    NostrEvent event,
    VerifiedProfileAuthority authority,
    int generation,
  ) {
    if (!batch.active || generation != _generation) return;
    final subject = verifiedProfileSubject(event, authority);
    if (subject == null || !batch.subjects.contains(subject)) {
      if (!batch.ready) batch.tainted = true;
      return;
    }
    if (!batch.ready) {
      if (batch.early.length >= batch.subjects.length * _maxEarlyPerSubject) {
        debugPrint('[VerifiedProfiles] too many events before EOSE');
        batch.fail();
        return;
      }
      batch.candidates++;
      batch.early.add(event);
      return;
    }
    final queued = batch.pending.isNotEmpty;
    if (supersedes(event, batch.pending[subject])) {
      batch.pending[subject] = event;
    }
    if (queued) return;
    final epoch = _factEpoch;
    _enqueue(batch, generation, () async {
      final events = batch.pending.values.toList();
      batch.pending.clear();
      final proven = await _prove(events);
      if (_live(batch, generation)) {
        // A newer signed head on the open subscription is the relay's current
        // one, even mid-retry, so a withdrawal is shared at once.
        final replaced = _accept(proven, authority);
        if (epoch == _factEpoch) {
          _record({for (final subject in replaced) subject: _heads[subject]});
        }
        _publish();
      }
    });
  }

  /// The relay closed and is retrying the subscription. Its records are cached
  /// until the replay's EOSE; replayed events, including retractions, apply as
  /// live updates. Absence is only proven by the fresh subscription the next
  /// sync opens, so a retrying relay is never resubscribed hot.
  void _onRetry(_Batch batch) {
    if (!batch.active) return;
    batch.stale = true;
    batch.retries++;
    if (!batch.ready) return;
    batch.resume.addAll(batch.subjects.where(_checked.contains));
    _checked.removeAll(batch.subjects);
    _publish();
  }

  void _onEose(
    _Batch batch,
    VerifiedProfileAuthority authority,
    int generation,
  ) {
    if (!batch.active || generation != _generation) return;
    if (batch.ready) {
      // The end of a retry's replay: queued live updates apply first.
      if (batch.resume.isEmpty) return;
      final resume = Set.of(batch.resume);
      batch.resume.clear();
      final retries = batch.retries;
      _enqueue(batch, generation, () async {
        if (batch.retries != retries) return;
        // The replay resumed after the events already delivered, so it can
        // restore the marks but not renew a confirmation or prove absence.
        _checked.addAll(resume);
        _publish();
      });
      return;
    }
    batch.ready = true;
    batch.timeout?.cancel();
    batch.timeout = null;
    final early = List.of(batch.early);
    batch.early.clear();
    final candidates = batch.candidates;
    final retries = batch.retries;
    final tainted = batch.tainted;
    final epoch = batch.factEpoch;
    _enqueue(batch, generation, () async {
      final proven = await _prove(early);
      if (!_live(batch, generation)) return;
      final replaced = _accept(proven, authority);
      // Even a response that proves nothing shows these heads are newer.
      if (epoch == _factEpoch) _advance(replaced);
      // A retry while proof ran left these subjects for the replay or the
      // replacement subscription to reconcile.
      if (batch.retries != retries) {
        _publish();
        return;
      }
      final seen = {
        for (final event in proven) verifiedProfileSubject(event, authority)!,
      };
      // A full response that omits subjects may be truncated: only a short
      // response proves absence. A retried response resumed after the events
      // already delivered, so it never does.
      final complete =
          retries == 0 &&
          (candidates < batch.subjects.length ||
              seen.length == batch.subjects.length);
      for (final subject in batch.subjects) {
        if (!complete && !seen.contains(subject)) continue;
        _checked.add(subject);
        if (!seen.contains(subject)) _heads.remove(subject);
      }
      if (complete && epoch == _factEpoch) {
        _record(
          _responseFacts(batch.subjects, early, proven, authority, tainted),
        );
      }
      _publish();
    });
  }

  bool _live(_Batch batch, int generation) =>
      batch.active && generation == _generation && ref.mounted;

  void _enqueue(_Batch batch, int generation, Future<void> Function() job) {
    batch.tail = batch.tail.then((_) async {
      if (!_live(batch, generation)) return;
      try {
        await job();
      } catch (error) {
        // Retire the batch so a later sync reconciles it again.
        debugPrint('[VerifiedProfiles] batch job failed: $error');
        batch.fail();
      }
    });
  }

  Future<List<NostrEvent>> _prove(List<NostrEvent> events) async {
    if (events.isEmpty) return const [];
    final results = await ref.read(verifiedProfileProofCheckerProvider)(events);
    return [
      for (var i = 0; i < events.length; i++)
        if (results[i]) events[i],
    ];
  }

  /// Keeps each event that supersedes its subject's head, and returns the
  /// subjects whose head it replaced.
  Set<String> _accept(
    List<NostrEvent> events,
    VerifiedProfileAuthority authority,
  ) {
    final replaced = <String>{};
    for (final event in events) {
      final subject = verifiedProfileSubject(event, authority);
      if (subject == null || !_wanted.containsKey(subject)) continue;
      if (supersedes(event, _heads[subject])) {
        _heads[subject] = event;
        replaced.add(subject);
      }
    }
    return replaced;
  }

  /// What a complete, non-retried response proves to the notification
  /// extension. A subject's newest proven event in it is a fact only while it
  /// is still the winning head: an older head the relay sent must not undo a
  /// withdrawal the app already holds. Absence is a fact only for a subject
  /// with no candidate at all, and only if every candidate passed proof and
  /// nothing else in the response was [tainted].
  Map<String, NostrEvent?> _responseFacts(
    List<String> subjects,
    List<NostrEvent> candidates,
    List<NostrEvent> proven,
    VerifiedProfileAuthority authority,
    bool tainted,
  ) {
    final sent = <String, NostrEvent>{};
    for (final event in proven) {
      final subject = verifiedProfileSubject(event, authority)!;
      if (supersedes(event, sent[subject])) sent[subject] = event;
    }
    final clean = !tainted && proven.length == candidates.length;
    final named = {
      for (final event in candidates) ?verifiedProfileSubject(event, authority),
    };
    final facts = <String, NostrEvent?>{};
    for (final subject in subjects) {
      final head = sent[subject];
      if (head != null) {
        if (_heads[subject]?.id == head.id) facts[subject] = head;
      } else if (clean && !named.contains(subject)) {
        facts[subject] = null;
      }
    }
    return facts;
  }

  void _record(Map<String, NostrEvent?> facts) {
    final now = clock.now().millisecondsSinceEpoch;
    for (final MapEntry(key: subject, value: head) in facts.entries) {
      if (_wanted.containsKey(subject)) {
        _facts[subject] = _ExportFact(head, now);
      }
    }
  }

  /// Moves the facts of [replaced] subjects to their newer heads, keeping
  /// when each was confirmed. A search or an unproven response shows a newer
  /// head but not that it is the relay's current one, so it renews nothing:
  /// the extension still learns of the change, which hides a withdrawn or
  /// renamed name at once. A new name shows with the next confirmation newer
  /// than the one the extension holds, which can be a renewal not yet sent.
  void _advance(Set<String> replaced) {
    for (final subject in replaced) {
      if (_facts[subject] case final fact?) {
        _facts[subject] = _ExportFact(_heads[subject], fact.observedAt);
      }
    }
  }

  void _clearFacts() {
    _factEpoch++;
    _facts.clear();
  }

  /// Ties what [confirmedExport] lists to one notification sign-in: the
  /// exporter's local community and session, or null before the extension
  /// has confirmed one. A different [binding] forgets every recorded fact and
  /// the discovery observation, and drops proofs and reads already in
  /// flight, so nothing seen under one sign-in is shared under another. The
  /// next confirmation and discovery refresh supply new ones; no request is
  /// made for them.
  ///
  /// Returns what the previous sign-in was last confirmed, if anything, even
  /// when a community change has already forgotten it. The extension keeps
  /// showing another community's names, so the exporter delivers this to
  /// that sign-in, which nothing confirmed later can reach.
  VerifiedProfileExport? bindExportSession(String? binding) {
    if (binding == _exportBinding) {
      // The sign-in carries on, so facts confirmed since are its own.
      _farewell = null;
      return null;
    }
    final previous = _exportBinding;
    final kept = _farewell;
    _farewell = null;
    final farewell = previous == null
        ? null
        : kept != null && kept.binding == previous
        ? kept.export
        : _export();
    _exportBinding = binding;
    _clearFacts();
    _discoveryOrigin = null;
    _authorityConfirmedAt = null;
    return farewell;
  }

  /// Keeps what the bound sign-in was last confirmed, before a community
  /// change forgets it, for [bindExportSession] to hand over. Facts confirmed
  /// after the change belong to the new community, so they are never handed
  /// over instead, and a second change keeps the first export.
  void _keepFarewell() {
    final binding = _exportBinding;
    if (binding == null || _farewell?.binding == binding) return;
    _farewell = (binding: binding, export: _export());
  }

  /// What the relay confirmed for [expected]'s community on the current
  /// connection, for the iOS notification extension. Null when nothing is
  /// confirmed: discovery is not fresh or did not come from the relay's own
  /// HTTPS origin, or [expected] is not this notifier's community.
  ///
  /// Each subject listed carries the exact head, or clean absence, the relay
  /// confirmed and when it did. A timeout, retry, truncated response or failed
  /// discovery adds nothing, which means no new information, never a
  /// withdrawal. The most recently tracked subjects come first, at most
  /// [limit]. A [limit] of zero reads only the signer, without visiting a
  /// subject, so it is cheap to ask on every revision.
  VerifiedProfileExport? confirmedExport(
    RelayConfig expected, {
    int limit = verifiedProfileExportLimit,
  }) => _scope == (expected.baseUrl, expected.nsec)
      ? _export(limit: limit)
      : null;

  /// [confirmedExport] for this notifier's own community.
  VerifiedProfileExport? _export({int limit = verifiedProfileExportLimit}) {
    final origin = _discoveryOrigin;
    final authorityConfirmedAt = _authorityConfirmedAt;
    if (!_discoveryFresh || origin == null || authorityConfirmedAt == null) {
      return null;
    }
    final authority = _enabled ? _authority : null;
    if (authority == null) {
      return VerifiedProfileExport.disabled(
        discoveryOrigin: origin,
        authorityConfirmedAt: authorityConfirmedAt,
      );
    }
    final confirmations = <VerifiedProfileConfirmation>[];
    if (limit > 0 && _facts.isNotEmpty) {
      // [track] sets a key's interest once, when it is inserted, so the
      // interest map is in interest order and walking it backwards lists the
      // most recently tracked subjects first, with no sort. One pass over at
      // most [_wantedLimit] keys.
      final wanted = _wanted.keys.toList(growable: false);
      for (
        var i = wanted.length - 1;
        i >= 0 && confirmations.length < limit;
        i--
      ) {
        final subject = wanted[i];
        if (_facts[subject] case final fact?) {
          confirmations.add(
            VerifiedProfileConfirmation(
              pubkey: subject,
              head: fact.head,
              confirmedAt: fact.observedAt,
            ),
          );
        }
      }
    }
    return VerifiedProfileExport(
      authority: authority.pubkey,
      discoveryOrigin: origin,
      authorityConfirmedAt: authorityConfirmedAt,
      confirmations: confirmations,
    );
  }

  /// Validates one head. Tests override this to count parses.
  @visibleForTesting
  VerifiedProfile? parseHead(
    NostrEvent event,
    VerifiedProfileAuthority authority, {
    required bool checked,
  }) => parseVerifiedProfile(event, authority, checked: checked);

  /// The last parse of each subject's head. Every publish rebuilds the whole
  /// map, so without it each batch re-validated every head already known.
  Map<String, _ParsedHead> _parsed = const {};

  Map<String, VerifiedProfile> _snapshot() {
    final authority = _authority;
    if (!_enabled || authority == null) {
      _parsed = const {};
      return const {};
    }
    final parsed = <String, _ParsedHead>{};
    final profiles = <String, VerifiedProfile>{};
    for (final MapEntry(:key, :value) in _heads.entries) {
      final checked = _discoveryFresh && _checked.contains(key);
      final previous = _parsed[key];
      final head =
          previous != null &&
              identical(previous.event, value) &&
              previous.authority == authority
          ? previous
          : _ParsedHead(
              value,
              authority,
              parseHead(value, authority, checked: checked),
            );
      parsed[key] = head;
      if (head.withChecked(checked) case final profile?) {
        profiles[key] = profile;
      }
    }
    _parsed = parsed;
    return profiles;
  }

  void _publish() {
    if (!ref.mounted) return;
    final next = _snapshot();
    if (!mapEquals(state, next)) state = next;
    // A confirmation can change the export without changing the map, as when
    // a subject that never had a record is confirmed absent.
    ref.read(verifiedProfileExportRevisionProvider.notifier).bump();
  }
}

/// The exact head, or clean absence (null), the relay confirmed for one
/// subject, and when, in Unix milliseconds.
class _ExportFact {
  _ExportFact(this.head, this.observedAt);

  final NostrEvent? head;
  final int observedAt;
}

/// One subject's verified-profile state as the relay last confirmed it.
@immutable
class VerifiedProfileConfirmation {
  const VerifiedProfileConfirmation({
    required this.pubkey,
    required this.head,
    required this.confirmedAt,
  });

  /// The subject's lowercase hex pubkey.
  final String pubkey;

  /// The proven head, active or withdrawn, or null when the relay confirmed
  /// it holds none.
  final NostrEvent? head;

  /// When the relay last confirmed [head], in Unix milliseconds.
  final int confirmedAt;
}

/// Verified-profile state the relay confirmed, from
/// [VerifiedProfilesNotifier.confirmedExport].
@immutable
class VerifiedProfileExport {
  const VerifiedProfileExport({
    required String this.authority,
    required this.discoveryOrigin,
    required this.authorityConfirmedAt,
    required this.confirmations,
  });

  /// Discovery from the relay's own origin confirmed it offers no verified
  /// profiles.
  const VerifiedProfileExport.disabled({
    required this.discoveryOrigin,
    required this.authorityConfirmedAt,
  }) : authority = null,
       confirmations = const [];

  /// The relay's verified-profile signer, or null when [disabled].
  final String? authority;

  /// The HTTPS origin the confirming discovery came from.
  final String discoveryOrigin;

  /// When that discovery confirmed [authority], or [disabled], in Unix
  /// milliseconds.
  final int authorityConfirmedAt;

  /// Most recently tracked subjects first.
  final List<VerifiedProfileConfirmation> confirmations;

  bool get disabled => authority == null;
}

/// A head's parse, kept while the head and authority stand. Only `checked`
/// varies between publishes, so it is applied without validating again.
class _ParsedHead {
  _ParsedHead(this.event, this.authority, this._profile);

  final NostrEvent event;
  final VerifiedProfileAuthority authority;
  VerifiedProfile? _profile;

  VerifiedProfile? withChecked(bool checked) {
    final profile = _profile;
    if (profile == null || profile.checked == checked) return profile;
    return _profile = VerifiedProfile(
      displayName: profile.displayName,
      username: profile.username,
      fullName: profile.fullName,
      issuerLabel: profile.issuerLabel,
      verifiedAt: profile.verifiedAt,
      checked: checked,
      multipleIssuers: profile.multipleIssuers,
    );
  }
}

final verifiedProfilesProvider =
    NotifierProvider<VerifiedProfilesNotifier, Map<String, VerifiedProfile>>(
      VerifiedProfilesNotifier.new,
    );

/// Bumped whenever [VerifiedProfilesNotifier.confirmedExport] may have
/// changed. Listeners read the export again; an unchanged one is cheap to
/// compare.
class VerifiedProfileExportRevision extends Notifier<int> {
  @override
  int build() => 0;

  void bump() => state++;
}

final verifiedProfileExportRevisionProvider =
    NotifierProvider<VerifiedProfileExportRevision, int>(
      VerifiedProfileExportRevision.new,
    );

/// Discovery can enable names before the first verified profile arrives.
final verifiedNamesEnabledProvider =
    NotifierProvider<VerifiedNamesEnabled, bool>(VerifiedNamesEnabled.new);

class VerifiedNamesEnabled extends Notifier<bool> {
  @override
  bool build() {
    ref.watch(
      relayConfigProvider.select((config) => (config.baseUrl, config.nsec)),
    );
    return false;
  }

  void _update(bool enabled) {
    if (state != enabled) state = enabled;
  }
}

/// Chats can be the first view opened, before any profile is tracked.
final chatNamePreferenceAvailableProvider = Provider.autoDispose<bool>((ref) {
  ref.watch(
    relayConfigProvider.select((config) => (config.baseUrl, config.nsec)),
  );
  final status = ref.watch(
    relaySessionProvider.select((session) => session.status),
  );
  if (status == SessionStatus.connected) {
    Future.microtask(() {
      if (ref.mounted) {
        ref.read(verifiedProfilesProvider.notifier)._ensureDiscovery();
      }
    });
  }
  return ref.watch(verifiedNamesEnabledProvider);
});
