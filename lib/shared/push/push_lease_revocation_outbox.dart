import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:buzz/shared/crypto/event_signing.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;

import '../storage/secure_storage.dart';

import '../diagnostics/diagnostic_reporter.dart';
import '../community/community.dart';
import '../hosted/hosted_relay_auth.dart';
import '../relay/relay_provider.dart';
import '../relay/signed_event_relay.dart';
import 'dev_push_lease.dart';
import 'ios_push_lifecycle.dart';
import 'push_bridge.dart';

const _maxSafeJsonInteger = 9007199254740991;
const _baseRetryDelay = Duration(seconds: 30);
const _maximumRetryDelay = Duration(hours: 6);
const _lowercaseHex64Pattern = r'^[0-9a-f]{64}$';
const _installationIdPattern = r'^[0-9a-f]{32}$';

typedef BuzzPushLeaseRevocationPublisher =
    Future<void> Function(BuzzPushLeaseRevocationRecord record);
typedef BuzzPushLeaseRevocationClock = DateTime Function();
typedef BuzzPushLeaseRevocationJitter = double Function();
typedef BuzzPushLeaseRevocationErrorReporter =
    void Function(Object error, StackTrace stackTrace);
typedef BuzzPushLeaseRevocationWakeScheduler =
    void Function() Function(Duration delay, void Function() wake);

/// Durable state for retracting one precise NIP-PL lease address.
///
/// The signing key is intentionally retained in secure storage only until the
/// relay accepts the tombstone or the old endpoint grant is known to expire.
@immutable
class BuzzPushLeaseRevocationRecord {
  final String relayUrl;
  final String relayOrigin;
  final String memberPubkey;
  final String nsec;
  final String installationId;

  /// Native iOS lifecycle that authorized this exact address; absent in legacy
  /// records and on Android. A queue entry never establishes ownership.
  final String? pushLifecycleEpoch;

  /// Generation reserved for the next relay attempt.
  final int generation;

  /// Null when the grant is unavailable and its expiry cannot be established.
  final int? expiresAt;
  final int attemptCount;
  final int nextAttemptAt;

  BuzzPushLeaseRevocationRecord({
    required this.relayUrl,
    required this.relayOrigin,
    required this.memberPubkey,
    required this.nsec,
    required this.installationId,
    this.pushLifecycleEpoch,
    required this.generation,
    required this.expiresAt,
    required this.attemptCount,
    required this.nextAttemptAt,
  }) {
    if (canonicalBuzzPushRelayOrigin(relayUrl) != relayOrigin) {
      throw const FormatException(
        'Push revocation relay URL and origin do not match.',
      );
    }
    if (!RegExp(_lowercaseHex64Pattern).hasMatch(memberPubkey)) {
      throw const FormatException(
        'Push revocation member pubkey must be exact lowercase hex.',
      );
    }
    final decoded = nostr.Nip19.decode(payload: nsec);
    if (decoded.prefix != nostr.Nip19Prefix.nsec ||
        decoded.data.length != 64 ||
        derivePublicKeyHex(decoded.data) != memberPubkey) {
      throw const FormatException(
        'Push revocation signing key does not match its member pubkey.',
      );
    }
    if (!RegExp(_installationIdPattern).hasMatch(installationId)) {
      throw const FormatException(
        'Push revocation installation id must be exact lowercase hex.',
      );
    }
    if (pushLifecycleEpoch != null && pushLifecycleEpoch!.isEmpty) {
      throw const FormatException(
        'Push revocation lifecycle epoch is invalid.',
      );
    }
    if (generation <= 0 || generation > _maxSafeJsonInteger) {
      throw const FormatException('Push revocation generation is invalid.');
    }
    if ((expiresAt != null && expiresAt! <= 0) ||
        attemptCount < 0 ||
        nextAttemptAt < 0) {
      throw const FormatException('Push revocation retry state is invalid.');
    }
  }

  String get leaseAddress => '$memberPubkey|$relayOrigin|$installationId';

  BuzzPushLeaseRevocationRecord copyWith({
    int? generation,
    int? expiresAt,
    int? attemptCount,
    int? nextAttemptAt,
  }) => BuzzPushLeaseRevocationRecord(
    relayUrl: relayUrl,
    relayOrigin: relayOrigin,
    memberPubkey: memberPubkey,
    nsec: nsec,
    installationId: installationId,
    pushLifecycleEpoch: pushLifecycleEpoch,
    generation: generation ?? this.generation,
    expiresAt: expiresAt ?? this.expiresAt,
    attemptCount: attemptCount ?? this.attemptCount,
    nextAttemptAt: nextAttemptAt ?? this.nextAttemptAt,
  );

  Map<String, dynamic> toJson() => {
    'version': 1,
    'relayUrl': relayUrl,
    'relayOrigin': relayOrigin,
    'memberPubkey': memberPubkey,
    'nsec': nsec,
    'installationId': installationId,
    if (pushLifecycleEpoch != null) 'pushLifecycleEpoch': pushLifecycleEpoch,
    'generation': generation,
    'expiresAt': expiresAt,
    'attemptCount': attemptCount,
    'nextAttemptAt': nextAttemptAt,
  };

  factory BuzzPushLeaseRevocationRecord.fromJson(Map<String, dynamic> json) {
    const keys = {
      'version',
      'relayUrl',
      'relayOrigin',
      'memberPubkey',
      'nsec',
      'installationId',
      'generation',
      'expiresAt',
      'attemptCount',
      'nextAttemptAt',
    };
    final allowedKeys = {...keys, 'pushLifecycleEpoch'};
    if (json.keys.toSet().difference(allowedKeys).isNotEmpty ||
        keys.difference(json.keys.toSet()).isNotEmpty ||
        json['version'] != 1 ||
        json['relayUrl'] is! String ||
        json['relayOrigin'] is! String ||
        json['memberPubkey'] is! String ||
        json['nsec'] is! String ||
        json['installationId'] is! String ||
        (json.containsKey('pushLifecycleEpoch') &&
            json['pushLifecycleEpoch'] is! String) ||
        json['generation'] is! int ||
        (json['expiresAt'] != null && json['expiresAt'] is! int) ||
        json['attemptCount'] is! int ||
        json['nextAttemptAt'] is! int) {
      throw const FormatException('Invalid push revocation record.');
    }
    return BuzzPushLeaseRevocationRecord(
      relayUrl: json['relayUrl'] as String,
      relayOrigin: json['relayOrigin'] as String,
      memberPubkey: json['memberPubkey'] as String,
      nsec: json['nsec'] as String,
      installationId: json['installationId'] as String,
      pushLifecycleEpoch: json['pushLifecycleEpoch'] as String?,
      generation: json['generation'] as int,
      expiresAt: json['expiresAt'] as int?,
      attemptCount: json['attemptCount'] as int,
      nextAttemptAt: json['nextAttemptAt'] as int,
    );
  }
}

/// iOS writes use a separate device-only document. The portable v1 queue is
/// still read in full, including legacy null-expiry records, and moved only
/// after a replacement has been durably read back. Epoch checks, not the queue
/// (nor its storage accessibility), decide authority. Denied entries remain as
/// local evidence; they are never silently expired or adopted by this store.
class BuzzPushLeaseRevocationStorage {
  static const _key = 'buzz_push_lease_revocations_v1';
  static const _iosKey = 'buzz_ios_push_lease_revocations_v1';
  static const _iosOptions = IOSOptions(
    accessibility: KeychainAccessibility.first_unlock_this_device,
    synchronizable: false,
  );

  final FlutterSecureStorage _secure;

  BuzzPushLeaseRevocationStorage({FlutterSecureStorage? secure})
    : _secure = secure ?? communitySecureStorage;

  Future<List<BuzzPushLeaseRevocationRecord>> loadAll() async {
    final legacy = _decode(await _secure.read(key: _key));
    if (!_isIos) return legacy;
    final local = _decode(
      await _secure.read(key: _iosKey, iOptions: _iosOptions),
    );
    // Validate both documents before merging. A crash between writing the
    // device-only snapshot and deleting v1 must retain the newer reservation,
    // without losing unrelated legacy evidence. No publication occurs until
    // that reservation (including the v1 deletion) has completed successfully.
    final merged = {for (final record in legacy) _recordKey(record): record};
    for (final record in local) {
      merged[_recordKey(record)] = record;
    }
    return merged.values.toList();
  }

  List<BuzzPushLeaseRevocationRecord> _decode(String? raw) {
    if (raw == null) return <BuzzPushLeaseRevocationRecord>[];
    final decoded = jsonDecode(raw);
    if (decoded is! List<dynamic>) {
      throw const FormatException('Push revocation outbox must be a list.');
    }
    final records = [
      for (final value in decoded)
        BuzzPushLeaseRevocationRecord.fromJson(
          Map<String, dynamic>.from(value as Map),
        ),
    ];
    _validateUnique(records);
    return records;
  }

  void _validateUnique(List<BuzzPushLeaseRevocationRecord> records) {
    if (records.map(_recordKey).toSet().length != records.length) {
      throw const FormatException(
        'Push revocation outbox contains duplicate lease addresses.',
      );
    }
  }

  Future<void> replaceAll(
    Iterable<BuzzPushLeaseRevocationRecord> records,
  ) async {
    final values = records.toList();
    _validateUnique(values);
    if (_isIos) {
      // Even an empty list must replace v1 atomically before deleting it.
      final encoded = jsonEncode([
        for (final record in values) record.toJson(),
      ]);
      await _secure.write(key: _iosKey, value: encoded, iOptions: _iosOptions);
      if (await _secure.read(key: _iosKey, iOptions: _iosOptions) != encoded) {
        throw StateError('Push revocation queue write was not durable.');
      }
      await _secure.delete(key: _key);
      return;
    }
    if (values.isEmpty) {
      await _secure.delete(key: _key);
      return;
    }
    await _secure.write(
      key: _key,
      value: jsonEncode([for (final record in values) record.toJson()]),
    );
  }
}

bool get _isIos => defaultTargetPlatform == TargetPlatform.iOS;

String _recordKey(BuzzPushLeaseRevocationRecord record) => _isIos
    ? jsonEncode([record.leaseAddress, record.pushLifecycleEpoch])
    : record.leaseAddress;

Future<void> _authorizeRecord(
  BuzzPushLeaseRevocationRecord record,
  IosPushLifecycle lifecycle,
) async {
  if (!_isIos) return;
  await lifecycle.authorizeAddress(
    record.memberPubkey,
    record.relayOrigin,
    record.installationId,
    expectedEpoch: record.pushLifecycleEpoch,
  );
}

/// A durable, single-flight retry coordinator for removed-community leases.
///
/// Every attempt reserves its successor generation and retry time before
/// network I/O. A process death during an ambiguous publication therefore
/// cannot cause an immediate replay or reuse a generation the relay may have
/// accepted.
class BuzzPushLeaseRevocationOutbox {
  BuzzPushLeaseRevocationOutbox({
    required this.storage,
    required this.publisher,
    this.now = DateTime.now,
    BuzzPushLeaseRevocationJitter? jitter,
    this.reportError = reportPushLeaseCleanupError,
    BuzzPushLeaseRevocationWakeScheduler? scheduleWake,
    IosPushLifecycle? lifecycle,
  }) : lifecycle = lifecycle ?? iosPushLifecycle,
       jitter = jitter ?? Random.secure().nextDouble,
       scheduleWake = scheduleWake ?? _scheduleTimer;

  final IosPushLifecycle lifecycle;
  final BuzzPushLeaseRevocationStorage storage;
  final BuzzPushLeaseRevocationPublisher publisher;
  final BuzzPushLeaseRevocationClock now;
  final BuzzPushLeaseRevocationJitter jitter;
  final BuzzPushLeaseRevocationErrorReporter reportError;
  final BuzzPushLeaseRevocationWakeScheduler scheduleWake;

  final Set<String> _quarantined = {};

  Future<void> _storageTail = Future.value();
  Future<void>? _drain;
  int _wakeGeneration = 0;
  void Function()? _cancelWake;
  bool _started = false;
  bool _disposed = false;

  Future<T> _serialize<T>(Future<T> Function() operation) {
    final result = _storageTail.then((_) => operation());
    _storageTail = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  Future<void> enqueue(BuzzPushLeaseRevocationRecord record) async {
    await _serialize(() async {
      final records = await storage.loadAll();
      final index = records.indexWhere(
        (candidate) => _recordKey(candidate) == _recordKey(record),
      );
      if (index >= 0) {
        if (record.generation <= records[index].generation) return;
        records[index] = record;
      } else {
        records.add(record);
      }
      await storage.replaceAll(records);
    });
    if (_started) _scheduleNextWake();
  }

  Future<bool> enqueueCommunity(
    Community community, {
    Future<List<BuzzPushEndpointGrant>> Function()? readGrants,
  }) async {
    // Membership JSON omits the runtime epoch. Recover removal-only state from
    // an existing exact overlay binding, never by preparing/adopting portable
    // authority or waiting behind native continuity work. The worker still
    // checks the saved epoch AND address before reserving or publishing cleanup.
    if (_isIos) community = await lifecycle.removalSnapshot(community);
    final state = community.pushSubscriptionState;
    final highestGeneration =
        state.generationCursor ?? state.acceptedGeneration;
    if (highestGeneration == null) return false;
    if (_isIos && community.pushLeaseInstallationId == null) {
      reportError(
        StateError(
          'Push cleanup is uncertain: no saved installation address; '
          'notifications may continue.',
        ),
        StackTrace.current,
      );
      return false;
    }
    if (!community.pushNotificationsEnabled &&
        state.pendingTombstoneGeneration == null) {
      return false;
    }
    final nsec = community.nsec;
    if (nsec == null || nsec.isEmpty) {
      throw StateError(
        'Push lease revocation requires a community signing key.',
      );
    }
    final decoded = nostr.Nip19.decode(payload: nsec);
    final memberPubkey = community.pubkey ?? derivePublicKeyHex(decoded.data);
    final relayUrl = canonicalBuzzPushRelayHttpUrl(community.relayUrl);
    final relayOrigin = canonicalBuzzPushRelayOrigin(relayUrl);
    // Native grants are neither necessary nor safe to discover during iOS
    // removal. Unknown expiry is retained conservatively, including on restart.
    final grants = _isIos
        ? const <BuzzPushEndpointGrant>[]
        : await (readGrants ?? readBuzzPushEndpointGrants)();
    final matching = grants
        .where((grant) => grant.relayOrigin == relayOrigin)
        .toList();
    if (matching.length > 1 ||
        (matching.isEmpty && community.pushLeaseInstallationId == null)) {
      throw StateError(
        'Expected exactly one endpoint grant for push lease revocation.',
      );
    }
    final currentSeconds = now().millisecondsSinceEpoch ~/ 1000;
    final grant = matching.singleOrNull;
    if (grant != null && grant.expiresAt <= currentSeconds) return false;
    if (highestGeneration + 2 > _maxSafeJsonInteger) {
      throw StateError('Push lease generation is exhausted.');
    }
    await enqueue(
      BuzzPushLeaseRevocationRecord(
        relayUrl: relayUrl,
        relayOrigin: relayOrigin,
        memberPubkey: memberPubkey,
        nsec: nsec,
        installationId:
            community.pushLeaseInstallationId ?? grant!.installationId,
        pushLifecycleEpoch: community.pushLifecycleEpoch,
        generation: highestGeneration + 2,
        expiresAt: grant?.expiresAt,
        attemptCount: 0,
        nextAttemptAt: currentSeconds,
      ),
    );
    return true;
  }

  Future<void> start() async {
    if (_disposed) throw StateError('Push revocation outbox is disposed.');
    if (_started) return trigger();
    _started = true;
    await trigger();
  }

  Future<void> trigger() => _trigger(retryQuarantined: true);

  Future<void> _trigger({required bool retryQuarantined}) {
    if (_disposed) return Future.value();
    final active = _drain;
    if (active != null) return active;
    // Invalidate pending scheduler reads before clearing quarantine. Otherwise
    // a previous drain's read can install a zero-delay wake while this drain
    // is still resolving authority.
    _wakeGeneration++;
    _cancelWake?.call();
    _cancelWake = null;
    if (retryQuarantined) _quarantined.clear();
    final drain = _drainDue();
    _drain = drain;
    void finish() {
      if (identical(_drain, drain)) _drain = null;
      if (!_disposed) _scheduleNextWake();
    }

    drain.then<void>((_) => finish(), onError: (_, _) => finish());
    return drain;
  }

  Future<void> _drainDue() async {
    while (!_disposed) {
      final record = await _reserveNextDueAttempt();
      if (record == null) return;
      try {
        await _authorizeRecord(record, lifecycle);
        await publisher(record);
        await _removeAccepted(record);
        if (_quarantined.isEmpty) pushLeaseCleanupError.value = null;
      } catch (error, stackTrace) {
        if (_isIos && error is IosPushLifecycleException) {
          _quarantined.add(_recordKey(record));
        }
        reportError(error, stackTrace);
      }
    }
  }

  Future<BuzzPushLeaseRevocationRecord?> _reserveNextDueAttempt() async {
    final currentSeconds = now().millisecondsSinceEpoch ~/ 1000;
    final snapshot = await _serialize(storage.loadAll);
    // Native authority may suspend indefinitely. It must never own the local
    // journal lock: community removal still needs to append durable evidence.
    final (retained, active) = await _partition(snapshot, currentSeconds);
    return _serialize(() async {
      final records = await storage.loadAll();
      final current = _mergePartition(records, snapshot, retained);
      final currentByKey = {
        for (final record in current) _recordKey(record): record,
      };
      final due =
          active
              .where(
                (record) =>
                    record.nextAttemptAt <= currentSeconds &&
                    currentByKey[_recordKey(record)] != null &&
                    _sameRecord(currentByKey[_recordKey(record)]!, record),
              )
              .toList()
            ..sort((left, right) {
              final schedule = left.nextAttemptAt.compareTo(
                right.nextAttemptAt,
              );
              return schedule != 0
                  ? schedule
                  : left.leaseAddress.compareTo(right.leaseAddress);
            });
      if (due.isEmpty) {
        if (current.length != records.length) {
          await storage.replaceAll(current);
        }
        return null;
      }
      final record = due.first;
      if (record.generation >= _maxSafeJsonInteger) {
        throw StateError('Push lease generation is exhausted.');
      }
      final reserved = record.copyWith(
        generation: record.generation + 1,
        attemptCount: record.attemptCount + 1,
        nextAttemptAt: currentSeconds + _retryDelaySeconds(record.attemptCount),
      );
      final index = current.indexWhere(
        (candidate) => _recordKey(candidate) == _recordKey(record),
      );
      if (index < 0) {
        throw StateError('Reserved push revocation record disappeared.');
      }
      current[index] = reserved;
      await storage.replaceAll(current);
      return record;
    });
  }

  bool _sameRecord(
    BuzzPushLeaseRevocationRecord left,
    BuzzPushLeaseRevocationRecord right,
  ) => jsonEncode(left.toJson()) == jsonEncode(right.toJson());

  // Apply expiry only to unchanged snapshot entries, preserving appends and
  // newer reservations made while authority was being checked.
  List<BuzzPushLeaseRevocationRecord> _mergePartition(
    List<BuzzPushLeaseRevocationRecord> current,
    List<BuzzPushLeaseRevocationRecord> snapshot,
    List<BuzzPushLeaseRevocationRecord> retained,
  ) {
    final retainedKeys = retained.map(_recordKey).toSet();
    final expired = {
      for (final record in snapshot)
        if (!retainedKeys.contains(_recordKey(record)))
          _recordKey(record): record,
    };
    return [
      for (final record in current)
        if (expired[_recordKey(record)] == null ||
            !_sameRecord(record, expired[_recordKey(record)]!))
          record,
    ];
  }

  /// Unauthorized records are evidence, not runnable work (even if expired).
  /// Retry authority on the next explicit trigger/restart, never in a timer
  /// loop. A transient native/storage failure is also fail-closed for this run.
  Future<
    (List<BuzzPushLeaseRevocationRecord>, List<BuzzPushLeaseRevocationRecord>)
  >
  _partition(List<BuzzPushLeaseRevocationRecord> records, int seconds) async {
    final retained = <BuzzPushLeaseRevocationRecord>[];
    final active = <BuzzPushLeaseRevocationRecord>[];
    for (final record in records) {
      final key = _recordKey(record);
      if (!_quarantined.contains(key)) {
        try {
          await _authorizeRecord(record, lifecycle);
        } catch (error, stackTrace) {
          _quarantined.add(key);
          reportError(error, stackTrace);
        }
      }
      if (_quarantined.contains(key)) {
        retained.add(record);
      } else if (record.expiresAt == null || record.expiresAt! > seconds) {
        retained.add(record);
        active.add(record);
      }
    }
    return (retained, active);
  }

  int _retryDelaySeconds(int priorAttempts) {
    final exponent = min(priorAttempts, 20);
    final factor = 1 << exponent;
    final maximumSeconds = min(
      _maximumRetryDelay.inSeconds,
      _baseRetryDelay.inSeconds * factor,
    );
    final half = maximumSeconds ~/ 2;
    return half + (jitter() * (maximumSeconds - half)).floor();
  }

  Future<void> _removeAccepted(BuzzPushLeaseRevocationRecord attempted) =>
      _serialize(() async {
        final records = await storage.loadAll();
        records.removeWhere(
          (record) =>
              _recordKey(record) == _recordKey(attempted) &&
              record.generation == attempted.generation + 1,
        );
        await storage.replaceAll(records);
      });

  void _scheduleNextWake() {
    // Enqueue is local and must not schedule an unresolved snapshot while a
    // drain is checking it. The drain schedules its merged result on completion.
    if (!_started || _disposed || _drain != null) return;
    final generation = ++_wakeGeneration;
    _cancelWake?.call();
    _cancelWake = null;
    unawaited(
      (() async {
        final currentSeconds = now().millisecondsSinceEpoch ~/ 1000;
        final records = await _serialize(storage.loadAll);
        // Scheduling is local too. Only an executing drain may resolve native
        // authority or expire entries; enqueue must never start that work.
        final active = records
            .where((record) => !_quarantined.contains(_recordKey(record)))
            .toList();
        if (active.isEmpty || generation != _wakeGeneration || _disposed) {
          return;
        }
        final wakeAt = active
            .map(
              (record) => min(
                record.nextAttemptAt,
                record.expiresAt ?? record.nextAttemptAt,
              ),
            )
            .reduce(min);
        final delay = Duration(seconds: max(0, wakeAt - currentSeconds));
        _cancelWake = scheduleWake(delay, () {
          if (generation != _wakeGeneration || _disposed) return;
          _cancelWake = null;
          // New local records get one authority check, but an automatic retry
          // must not reopen evidence quarantined by an earlier drain.
          unawaited(_trigger(retryQuarantined: false));
        });
      })().catchError((Object error, StackTrace stackTrace) {
        reportError(error, stackTrace);
      }),
    );
  }

  void dispose() {
    _disposed = true;
    _wakeGeneration += 1;
    _cancelWake?.call();
    _cancelWake = null;
  }
}

void Function() _scheduleTimer(Duration delay, void Function() wake) {
  final timer = Timer(delay, wake);
  return timer.cancel;
}

/// The relay's push origin, as `wss://host[:port]` or `ws://host[:port]`,
/// with the scheme's default port dropped: a relay advertises its origin
/// without one, and a join link may carry it.
String canonicalBuzzPushRelayOrigin(String relayUrl) {
  final uri = _buzzPushRelayUri(relayUrl);
  final (scheme, httpScheme) = switch (uri.scheme) {
    'https' || 'wss' => ('wss', 'https'),
    'http' || 'ws' => ('ws', 'http'),
    _ => throw StateError('Validated relay URL has an unsupported scheme.'),
  };
  // Dart drops a default port from an http(s) URI, but keeps it on ws(s).
  return '$scheme://${uri.replace(scheme: httpScheme).authority}';
}

String canonicalBuzzPushRelayHttpUrl(String relayUrl) {
  final uri = _buzzPushRelayUri(relayUrl);
  final scheme = switch (uri.scheme) {
    'https' || 'wss' => 'https',
    'http' || 'ws' => 'http',
    _ => throw StateError('Validated relay URL has an unsupported scheme.'),
  };
  return uri.replace(scheme: scheme, path: '/').toString();
}

Uri _buzzPushRelayUri(String relayUrl) {
  final uri = Uri.tryParse(relayUrl);
  if (uri == null ||
      !const {'http', 'https', 'ws', 'wss'}.contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      (uri.path.isNotEmpty && uri.path != '/') ||
      uri.hasQuery ||
      uri.hasFragment) {
    throw FormatException('Invalid relay URL for push revocation: $relayUrl');
  }
  return uri;
}

Future<void> publishBuzzPushLeaseRevocation(
  BuzzPushLeaseRevocationRecord record, {
  required HostedRelayAuth relayAuth,
  DiagnosticReporter diagnostics = const NoopDiagnosticReporter(),
  IosPushLifecycle? lifecycle,
}) async {
  final authority = lifecycle ?? iosPushLifecycle;
  await _authorizeRecord(record, authority);
  final descriptor = await fetchBuzzPushLeaseDescriptor(record.relayUrl);
  if (descriptor.origin != record.relayOrigin) {
    throw StateError('Relay push origin changed while revocation was pending.');
  }
  final uri = Uri.parse(record.relayUrl);
  final wsUrl = uri
      .replace(scheme: uri.scheme == 'https' ? 'wss' : 'ws')
      .toString();
  await publishBuzzPushLeaseTombstone(
    descriptor: descriptor,
    installationId: record.installationId,
    generation: record.generation,
    nsec: record.nsec,
    memberPubkey: record.memberPubkey,
    submit: ({required kind, required content, required tags, createdAt}) async {
      // Both discovery and hosted authentication can suspend while native
      // continuity changes. Check the exact epoch/address after those awaits,
      // immediately before the network publication.
      final headers = await relayAuth.headers(
        RelayConfig(baseUrl: record.relayUrl, nsec: record.nsec),
        background: true,
        fresh: true,
      );
      await _authorizeRecord(record, authority);
      return submitSignedEventOnce(
        wsUrl: wsUrl,
        headers: headers,
        nsec: record.nsec,
        kind: kind,
        content: content,
        tags: tags,
        createdAt: createdAt,
        diagnostics: diagnostics,
      );
    },
  );
}

final buzzPushLeaseRevocationStorageProvider =
    Provider<BuzzPushLeaseRevocationStorage>(
      (ref) => BuzzPushLeaseRevocationStorage(),
    );

final buzzPushLeaseRevocationOutboxProvider =
    Provider<BuzzPushLeaseRevocationOutbox>((ref) {
      final outbox = BuzzPushLeaseRevocationOutbox(
        storage: ref.read(buzzPushLeaseRevocationStorageProvider),
        publisher: (record) => publishBuzzPushLeaseRevocation(
          record,
          relayAuth: ref.read(hostedRelayAuthProvider),
          diagnostics: ref.read(diagnosticReporterProvider),
        ),
      );
      ref.onDispose(outbox.dispose);
      return outbox;
    });
