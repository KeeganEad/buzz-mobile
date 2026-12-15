import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:uuid/uuid.dart';

import '../community/community.dart';

import '../storage/secure_storage.dart';
import '../storage/serial_queue.dart';
import 'builderlab_account.dart';
import 'known_community_address.dart';

/// Retained account for a local add or removal only.
extension LocalEditSubject on BuilderlabAccountClient {
  /// An unreadable session record makes a local add or removal behave as
  /// signed out: no owner stamp and no tombstone, so the device edit still
  /// succeeds as it did before account sync. Account sync itself stays strict:
  /// it requires a verified session and never reads this fallback.
  Future<String?> localEditSubject() async {
    try {
      return await retainedSubject();
    } on AccountFailure catch (failure) {
      if (failure == AccountFailure.storage) return null;
      rethrow;
    }
  }
}

/// Durable account-list edits. Community credentials and relay membership never
/// enter this queue. Each account keeps its own snapshot and latest URL intents.
class KnownCommunitySync extends ChangeNotifier {
  /// Reconciles committed, explicitly owned additions and queued removals.
  KnownCommunitySync({
    required this.account,
    required this.localCommunities,
    this.acknowledgeRemoval,
    this.claimUnowned,
    FlutterSecureStorage? storage,
    this.retryDelay = const Duration(seconds: 2),
  }) : _storage = storage ?? accountSecureStorage {
    account.subjectChanges.addListener(_sessionChanged);
    account.sessionChanges.addListener(_sessionChanged);
  }

  /// Account API whose verified session authorizes each destination edit.
  final BuilderlabAccountClient account;

  /// Durable device records, including their explicit account ownership.
  final Future<List<Community>> Function() localCommunities;

  /// Removes a credential-free local tombstone only after server acknowledgment.
  final Future<void> Function(String revision)? acknowledgeRemoval;

  /// Stamps device records that have no account stamp with the given owner, so
  /// this pass uploads their addresses. Null leaves them on the device only.
  final Future<void> Function(String owner)? claimUnowned;
  final FlutterSecureStorage _storage;

  /// Initial transient retry delay; subsequent failures back off up to 32x.
  final Duration retryDelay;

  /// Latest failure for the current account; pending work remains durable.
  Object? get failure => _failure;
  Object? _failure;
  final _queue = SerialQueue();
  Timer? _retry;
  bool _disposed = false;
  bool _active = true;
  Future<void>? _work;
  bool _again = false;
  String? _blockedSubject;
  int _failures = 0;

  /// Edits the service refused for the current account, as address and
  /// direction. Each waits by itself while the rest of the queue goes out. It
  /// is sent again after the next sign-in or an explicit retry, or once it is
  /// withdrawn and made again. Its durable intent is never dropped.
  final _refused = <(String, bool)>{};

  String _key(String subject) =>
      'buzz_known_communities_v1_${base64Url.encode(utf8.encode('${account.accountOrigin.origin}\n$subject'))}';

  Future<_SyncState> _read(String subject) async {
    final raw = await _storage.read(key: _key(subject));
    return raw == null ? _SyncState() : _SyncState.decode(raw);
  }

  Future<void> _write(String subject, _SyncState state) =>
      _storage.write(key: _key(subject), value: state.encode());

  bool _current(String subject) =>
      !_disposed && account.account?.subject == subject;

  void _sessionChanged() {
    _failure = null;
    _blockedSubject = null;
    _refused.clear();
    _failures = 0;
    _retry?.cancel();
    notifyListeners();
    trigger();
  }

  /// Stop retries immediately when the app leaves the foreground.
  void setActive(bool active) {
    _active = active;
    _retry?.cancel();
    if (active) trigger();
  }

  /// Persist removal before deleting the local record. The drain sends it only
  /// once the local record is absent, so failed local deletion cannot forget it
  /// remotely. Signed-out edits never borrow another account's credentials.
  Future<void> remove(String relay, {String? expectedSubject}) async {
    final subject = expectedSubject ?? await account.localEditSubject();
    if (await account.localEditSubject() != subject) {
      throw AccountFailure.differentAccount;
    }
    final url = knownCommunityAddress(relay);
    if (subject == null || url == null) return;
    await _queue.run(() async {
      final state = await _read(subject);
      if (!_current(subject)) throw AccountFailure.differentAccount;
      final local = await localCommunities();
      if (!_current(subject)) throw AccountFailure.differentAccount;
      for (final item in local) {
        if (knownCommunityAddress(item.relayUrl) == url &&
            item.accountSyncOwner == _owner(subject) &&
            item.accountSyncRevision != null) {
          state.observed[url] = item.accountSyncRevision!;
        }
      }
      state.pending[url] = true;
      await _write(subject, state);
    });
    if (!_disposed) notifyListeners();
  }

  String _owner(String subject) => '${account.accountOrigin.origin}\n$subject';

  /// Stamp only explicit additions. Saving this returned record atomically with
  /// credentials is the durable add intent; a later journal failure cannot turn
  /// a completed join into an authentication failure. Another account's
  /// retained records are never uploaded. A record with no stamp is uploaded
  /// only once [claimUnowned] has stamped it for a verified account.
  Future<Community> prepareAddition(Community community) async {
    final subject = await account.localEditSubject();
    if (subject == null &&
        community.accountSyncOwner == null &&
        community.accountSyncRevision == null) {
      return community;
    }
    return community.copyWith(
      accountSyncRemoved: false,
      accountSyncOwner: subject == null ? null : _owner(subject),
      accountSyncRevision: subject == null ? null : const Uuid().v4(),
    );
  }

  /// An explicit retry clears a refused request without dropping its intent.
  void retry() {
    _blockedSubject = null;
    _refused.clear();
    _failure = null;
    _failures = 0;
    notifyListeners();
    trigger();
  }

  /// Pending removals for visible status, including across app restarts.
  Future<Set<String>> pendingRemovals(String subject) => _queue.run(() async {
    final records = await localCommunities();
    final removed = records
        .where(
          (c) => c.accountSyncRemoved && c.accountSyncOwner == _owner(subject),
        )
        .map((c) => c.relayUrl)
        .toSet();
    try {
      final state = await _read(subject);
      removed.addAll(
        state.pending.entries.where((e) => e.value).map((e) => e.key),
      );
    } catch (_) {
      // A separate journal failure must not conceal a committed local removal.
      if (removed.isEmpty) rethrow;
    }
    return removed;
  });

  /// Run after startup, a saved-community change, sign-in, or app resume.
  void trigger() => unawaited(synchronize());

  /// Coalesce concurrent refreshes and complete after their queued work drains.
  Future<void> synchronize() {
    if (_disposed || !_active) return Future.value();
    _retry?.cancel();
    final work = _work;
    if (work != null) {
      _again = true;
      return work;
    }
    return _work = _drain().whenComplete(() => _work = null);
  }

  Future<void> _drain() async {
    do {
      _again = false;
      await _run();
    } while (_again && !_disposed && _active);
  }

  Future<void> _run() async {
    String? attemptSubject;
    try {
      final session = account.account ?? await account.restore();
      if (session == null || !_current(session.subject) || !_active) return;
      final subject = session.subject;
      attemptSubject = subject;
      if (_blockedSubject == subject) return;
      // A record saved with no account goes to the first verified one. Only
      // its address is ever sent, by the reconcile below.
      await claimUnowned?.call(_owner(subject));
      // An early exit only: each send and each journal write below checks the
      // account for itself.
      if (!_current(subject)) return;
      // Local deletion and this intent share a single storage commit. Drain it
      // independently of the older account-only journal, even if that is broken.
      final committed = await localCommunities();
      for (final item in committed.where(
        (c) => c.accountSyncRemoved && c.accountSyncOwner == _owner(subject),
      )) {
        if (!_current(subject)) return;
        if (_refused.contains((item.relayUrl, true))) continue;
        if (!await _send(subject, item.relayUrl, removed: true)) continue;
        if (!_current(subject)) return;
        await acknowledgeRemoval?.call(item.accountSyncRevision!);
        if (!_disposed) notifyListeners();
      }
      var local = <String>{};
      await _queue.run(() async {
        final stored = await localCommunities();
        final records = stored.where((c) => !c.accountSyncRemoved).toList();
        local = records
            .where((c) => c.accountSyncOwner == _owner(subject))
            .map((c) => knownCommunityAddress(c.relayUrl))
            .whereType<String>()
            .toSet();
        final state = await _read(subject);
        if (!_current(subject)) return;
        final owned = records
            .where(
              (item) =>
                  item.accountSyncOwner == _owner(subject) &&
                  item.accountSyncRevision != null,
            )
            .map((item) => knownCommunityAddress(item.relayUrl))
            .whereType<String>()
            .toSet();
        // Older preview journals had no ownership evidence for inferred adds.
        state.pending.removeWhere(
          (url, removed) => !removed && !owned.contains(url),
        );
        final revisions = <String, List<String>>{};
        for (final item in records) {
          final url = knownCommunityAddress(item.relayUrl);
          final revision = item.accountSyncRevision;
          if (url == null ||
              revision == null ||
              item.accountSyncOwner != _owner(subject)) {
            continue;
          }
          (revisions[url] ??= []).add(revision);
        }
        for (final entry in revisions.entries) {
          final url = entry.key;
          final revision = (entry.value..sort()).join(',');
          if (state.observed[url] != revision) {
            // A committed re-add wins over an older removal, even if the app
            // stopped before it could update this separate retry journal.
            state.pending[url] = false;
            state.observed[url] = revision;
          }
        }
        await _write(subject, state);
        // A refused edit that was withdrawn or replaced no longer waits, so
        // the same edit made again later is sent.
        _refused.removeWhere((edit) {
          final (url, removed) = edit;
          if (state.pending[url] == removed) return false;
          return !removed ||
              !stored.any(
                (c) =>
                    c.accountSyncRemoved &&
                    c.accountSyncOwner == _owner(subject) &&
                    c.relayUrl == url,
              );
        });
      });
      // One pass sends each edit at most once, so this loop ends after one
      // round of the queue whatever [_refused] holds by then. An edit that is
      // made again, or retried, during the pass goes out in the next one,
      // which the retry or the edit itself starts.
      final attempted = <(String, bool)>{};
      while (_current(subject) && _active) {
        final pending = await _queue.run(() => _read(subject));
        final entries = pending.pending.entries.where(
          (entry) =>
              (!entry.value || !local.contains(entry.key)) &&
              !_refused.contains((entry.key, entry.value)) &&
              !attempted.contains((entry.key, entry.value)),
        );
        if (entries.isEmpty) break;
        final op = entries.first;
        attempted.add((op.key, op.value));
        if (!_current(subject)) return;
        if (!await _send(subject, op.key, removed: op.value)) continue;
        if (!_current(subject)) return;
        await _queue.run(() async {
          final latest = await _read(subject);
          // An edit made while the request was in flight wins over its ack.
          if (latest.pending[op.key] == op.value) {
            latest.pending.remove(op.key);
            await _write(subject, latest);
          }
        });
        if (!_disposed) notifyListeners();
      }
      _failures = 0;
      // A refused edit keeps the status failed for as long as it waits.
      final failure = _refused.isEmpty ? null : AccountFailure.rejected;
      if (_failure != failure) {
        _failure = failure;
        notifyListeners();
      }
    } catch (error) {
      if (_disposed || (attemptSubject != null && !_current(attemptSubject))) {
        return;
      }
      _failure = error;
      notifyListeners();
      if (error == AccountFailure.denied ||
          error == AccountFailure.rejected ||
          error == AccountFailure.invalidResponse ||
          error == AccountFailure.accountSetupRequired) {
        // Preserve intent but do not hammer a refused API until a new sign-in.
        _blockedSubject = account.account?.subject;
      } else if (_active && error != AccountFailure.signedOut) {
        final multiplier = 1 << (_failures++).clamp(0, 5);
        _retry = Timer(retryDelay * multiplier, trigger);
      }
      debugPrint('Account community sync deferred: $error');
    }
  }

  /// Sends one edit. False when the service refused it: that edit then waits
  /// in [_refused] and the pass carries on with the next one.
  Future<bool> _send(
    String subject,
    String url, {
    required bool removed,
  }) async {
    try {
      await account.updateKnownCommunity(
        url,
        removed: removed,
        expectedSubject: subject,
      );
      return true;
    } on AccountFailure catch (failure) {
      if (failure != AccountFailure.rejected || !_current(subject)) rethrow;
      _refused.add((url, removed));
      // The count only: an address never goes to the log.
      debugPrint(
        'Account community sync: ${_refused.length} refused edit(s) waiting',
      );
      return false;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _retry?.cancel();
    account.subjectChanges.removeListener(_sessionChanged);
    account.sessionChanges.removeListener(_sessionChanged);
    super.dispose();
  }
}

class _SyncState {
  _SyncState({Map<String, String>? observed, Map<String, bool>? pending})
    : observed = observed ?? {},
      pending = pending ?? {};
  final Map<String, String> observed;
  final Map<String, bool> pending;

  factory _SyncState.decode(String raw) {
    final value = jsonDecode(raw) as Map<String, dynamic>;
    return _SyncState(
      observed: (value['observed'] as Map?)?.cast<String, String>() ?? {},
      pending: (value['pending'] as Map).cast<String, bool>(),
    );
  }

  String encode() => jsonEncode({'observed': observed, 'pending': pending});
}
