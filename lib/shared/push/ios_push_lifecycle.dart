import 'dart:convert';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:nostr/nostr.dart' as nostr;

import '../crypto/event_signing.dart';

import '../community/community.dart';
import '../storage/secure_storage.dart';
import '../storage/serial_queue.dart';
import 'push_lease_revocation_outbox.dart' show canonicalBuzzPushRelayOrigin;
import 'push_subscription.dart';

final _installationIdPattern = RegExp(r'^[0-9a-f]{32}$');

/// The native coordinator, not portable Dart storage, establishes continuity.
class IosPushLifecycleState {
  IosPushLifecycleState({
    required this.epoch,
    required this.adoptLegacy,
    Map<String, String> installationIds = const {},
  }) : installationIds = Map.unmodifiable(installationIds) {
    if (epoch.isEmpty ||
        installationIds.entries.any(
          (entry) =>
              canonicalBuzzPushRelayOrigin(entry.key) != entry.key ||
              !_installationIdPattern.hasMatch(entry.value),
        )) {
      throw const FormatException('Invalid native push lifecycle.');
    }
  }

  final String epoch;
  final bool adoptLegacy;
  final Map<String, String> installationIds;

  factory IosPushLifecycleState.fromJson(Map<Object?, Object?> json) {
    final epoch = json['epoch'];
    final adoptLegacy = json['adoptLegacy'];
    final ids = json['installationIds'];
    if (epoch is! String || adoptLegacy is! bool || ids is! Map) {
      throw const FormatException('Invalid native push lifecycle.');
    }
    return IosPushLifecycleState(
      epoch: epoch,
      adoptLegacy: adoptLegacy,
      installationIds: Map<String, String>.from(ids),
    );
  }
}

abstract interface class IosPushLifecycleCoordinator {
  Future<IosPushLifecycleState> resolve();
}

/// Deliberately independent of push_bridge: the native process owns the
/// continuity cache. Every Dart operation still crosses this gate.
class MethodChannelIosPushLifecycleCoordinator
    implements IosPushLifecycleCoordinator {
  const MethodChannelIosPushLifecycleCoordinator();

  static const _channel = MethodChannel('buzz/push');

  @override
  Future<IosPushLifecycleState> resolve() async {
    final raw = await _channel.invokeMapMethod<Object?, Object?>(
      'resolvePushLifecycle',
    );
    if (raw == null) {
      throw const FormatException('Missing native push lifecycle.');
    }
    return IosPushLifecycleState.fromJson(raw);
  }
}

abstract interface class IosPushLifecycleStore {
  Future<String?> read();
  Future<void> write(String value);
}

/// A single atomic document, never an iCloud-synchronizable credential.
class SecureIosPushLifecycleStore implements IosPushLifecycleStore {
  SecureIosPushLifecycleStore({FlutterSecureStorage? secure})
    : _secure = secure ?? _deviceStorage;

  static const storageKey = 'buzz_ios_push_lifecycle_v1';
  static const _options = IOSOptions(
    accessibility: KeychainAccessibility.first_unlock_this_device,
    synchronizable: false,
  );
  static const _deviceStorage = FlutterSecureStorage(
    iOptions: _options,
    aOptions: secureStorageAndroidOptions,
  );
  final FlutterSecureStorage _secure;

  @override
  Future<String?> read() => _secure.read(key: storageKey, iOptions: _options);

  @override
  Future<void> write(String value) =>
      _secure.write(key: storageKey, value: value, iOptions: _options);
}

class IosPushLifecycleException implements Exception {
  const IosPushLifecycleException(this.reason);
  final String reason;

  @override
  String toString() => 'IosPushLifecycleException: $reason';
}

/// Only this failure can be isolated to one membership during policy export.
class IosPushLifecycleQuarantined extends IosPushLifecycleException {
  const IosPushLifecycleQuarantined(super.reason);
}

/// Cleanup predating this format cannot prove which installation requested it.
/// Keep its complete state for reporting/manual recovery; never send it.
class IosPushLifecycleQuarantine {
  const IosPushLifecycleQuarantine({
    required this.recordKey,
    required this.reason,
    required this.state,
  });

  final String recordKey;
  final String reason;
  final BuzzPushLeaseSubscriptionState state;
}

/// Default shared by foreground callers. Tests inject both external boundaries.
final iosPushLifecycle = IosPushLifecycle();

/// Local authority overlay for portable community records.
///
/// Call [prepareAll] with *all* stored communities on first load, including
/// hidden/disabled communities: legacy adoption is allowed only in the first
/// atomic document. Thereafter a missing record always gets a fresh address.
/// Persist returned community state normally, but never serialize its runtime
/// pushLifecycleEpoch. Use [update] before exposing a newly reserved generation.
///
/// All pre-format pending tombstones (including migrated cursor-only cleanup)
/// are conservatively quarantined. [prepare] still returns the record for UI;
/// [authorizeCommunity], [authorizeAddress] and [update] throw for it. Inspect
/// [quarantined] to report uncertainty; do not silently delete or retry cleanup.
class IosPushLifecycle {
  IosPushLifecycle({
    IosPushLifecycleCoordinator? coordinator,
    IosPushLifecycleStore? store,
  }) : _coordinator =
           coordinator ?? const MethodChannelIosPushLifecycleCoordinator(),
       _store = store ?? SecureIosPushLifecycleStore();

  final IosPushLifecycleCoordinator _coordinator;
  final IosPushLifecycleStore _store;
  final _queue = SerialQueue();

  Future<IosPushLifecycleState> resolve() => _queue.run(_coordinator.resolve);

  Future<Community> prepare(Community community) async =>
      (await prepareAll([community])).single;

  Future<List<Community>> prepareAll(
    List<Community> communities, {
    void Function()? checkCurrent,
  }) => _queue.run(() async {
    checkCurrent?.call();
    final native = await _coordinator.resolve();
    checkCurrent?.call();
    final existing = await _read();
    checkCurrent?.call();
    final mayAdopt = existing == null && native.adoptLegacy;
    final sameEpoch = existing?.epoch == native.epoch;
    final document = sameEpoch
        ? existing!
        : _Document(
            epoch: native.epoch,
            records: {
              // Reset hidden records too, even when prepare() was called
              // for just one community. Preserve overlay-saved intent.
              for (final entry
                  in existing?.records.entries ??
                      const <MapEntry<String, _Record>>[])
                entry.key: _Record(
                  installationId: _newId(),
                  state: BuzzPushLeaseSubscriptionState.desired(
                    desired: entry.value.state.desired,
                  ),
                  provenance: 'fresh',
                ),
            },
          );
    var changed = !sameEpoch;
    for (final community in communities) {
      final key = _key(community);
      if (document.records.containsKey(key)) continue;
      final legacyId =
          community.pushLeaseInstallationId ??
          native.installationIds[canonicalBuzzPushRelayOrigin(
            community.relayUrl,
          )];
      final adopt = mayAdopt && legacyId != null;
      final oldState = community.pushSubscriptionState;
      // Older formats represented unfinished opt-out by cursor alone.
      final cleanup =
          oldState.pendingTombstoneGeneration != null ||
          (!community.pushNotificationsEnabled &&
              (oldState.generationCursor ?? 0) >
                  (oldState.acceptedGeneration ?? 0));
      document.records[key] = _Record(
        installationId: adopt ? legacyId : _newId(),
        state: adopt || (mayAdopt && cleanup)
            ? oldState
            : BuzzPushLeaseSubscriptionState.desired(desired: oldState.desired),
        provenance: adopt ? 'legacy-grandfathered' : 'fresh',
        quarantined: mayAdopt && cleanup
            ? 'Pre-overlay cleanup has no installation epoch.'
            : null,
      );
      changed = true;
    }
    if (changed) await _commit(document, checkCurrent: checkCurrent);
    checkCurrent?.call();
    return [
      for (final community in communities)
        _apply(community, document, document.records[_key(community)]!),
    ];
  });

  /// Recovers removal-only state lost by portable membership reloads.
  ///
  /// This reads only an existing overlay, outside the native-operation queue so
  /// a suspended continuity probe cannot delay local removal. It never adopts
  /// portable state, creates records, or establishes current native authority.
  /// The outbox must still verify continuity and the exact address before use.
  Future<Community> removalSnapshot(Community community) async {
    if (community.pushLifecycleEpoch != null) return community;
    final document = await _read();
    final record = document?.records[_key(community)];
    if (document == null ||
        record == null ||
        record.quarantined != null ||
        record.installationId != community.pushLeaseInstallationId) {
      return community;
    }
    return _apply(community, document, record);
  }

  /// Writes only if both the runtime epoch and exact lease address remain owned.
  /// A copied/restored Community, including one with no runtime epoch, fails.
  Future<Community> update(
    Community expected,
    BuzzPushLeaseSubscriptionState state, {
    void Function()? checkCurrent,
  }) => _queue.run(() async {
    checkCurrent?.call();
    final (document, record) = await _ownedCommunity(
      expected,
      checkCurrent: checkCurrent,
    );
    checkCurrent?.call();
    document.records[_key(expected)] = record.withState(state);
    await _commit(document, checkCurrent: checkCurrent);
    checkCurrent?.call();
    return _apply(expected, document, document.records[_key(expected)]!);
  });

  Future<void> authorizeCommunity(
    Community expected, {
    void Function()? checkCurrent,
  }) => _queue.run(() async {
    checkCurrent?.call();
    await _ownedCommunity(expected, checkCurrent: checkCurrent);
    checkCurrent?.call();
  });

  /// Outbox records must carry the epoch saved when they were created. Null
  /// legacy epochs are denied even if their portable address happens to match.
  /// Keep denied entries quarantined; lack of authority is not relay success.
  Future<void> authorizeAddress(
    String memberPubkey,
    String relayOrigin,
    String installationId, {
    required String? expectedEpoch,
  }) => _queue.run(() async {
    final document = await _ownedDocument(expectedEpoch);
    final origin = canonicalBuzzPushRelayOrigin(relayOrigin);
    for (final entry in document.records.entries) {
      final address = jsonDecode(entry.key) as List<dynamic>;
      if (address[1] == memberPubkey &&
          address[2] == origin &&
          entry.value.installationId == installationId) {
        _checkQuarantine(entry.value);
        return;
      }
    }
    throw const IosPushLifecycleException('Push address is not locally owned.');
  });

  Future<List<IosPushLifecycleQuarantine>> quarantined() =>
      _queue.run(() async {
        final native = await _coordinator.resolve();
        final document = await _read();
        if (document == null || document.epoch != native.epoch) return [];
        return [
          for (final entry in document.records.entries)
            if (entry.value.quarantined case final String reason)
              IosPushLifecycleQuarantine(
                recordKey: entry.key,
                reason: reason,
                state: entry.value.state,
              ),
        ];
      });

  Future<(_Document, _Record)> _ownedCommunity(
    Community expected, {
    void Function()? checkCurrent,
  }) async {
    final document = await _ownedDocument(
      expected.pushLifecycleEpoch,
      checkCurrent: checkCurrent,
    );
    checkCurrent?.call();
    final record = document.records[_key(expected)];
    if (record == null ||
        expected.pushLeaseInstallationId != record.installationId) {
      throw const IosPushLifecycleException(
        'Push community is not locally owned.',
      );
    }
    _checkQuarantine(record);
    return (document, record);
  }

  Future<_Document> _ownedDocument(
    String? expectedEpoch, {
    void Function()? checkCurrent,
  }) async {
    // Never use a cached Dart success after a native/storage failure.
    checkCurrent?.call();
    final native = await _coordinator.resolve();
    checkCurrent?.call();
    final document = await _read();
    checkCurrent?.call();
    if (expectedEpoch == null ||
        expectedEpoch != native.epoch ||
        document == null ||
        document.epoch != native.epoch) {
      throw const IosPushLifecycleException(
        'Push lifecycle epoch is not owned.',
      );
    }
    return document;
  }

  Future<_Document?> _read() async {
    final raw = await _store.read();
    return raw == null ? null : _Document.fromJson(jsonDecode(raw));
  }

  Future<void> _commit(
    _Document document, {
    void Function()? checkCurrent,
  }) async {
    checkCurrent?.call();
    final encoded = jsonEncode(document.toJson());
    // No in-memory authority is installed before write AND readback succeed.
    // A write that commits but throws is retried by rereading, retaining its ID.
    // A native write already issued cannot be recalled. Fence every later
    // effect, including readback and the caller's portable membership write.
    checkCurrent?.call();
    await _store.write(encoded);
    checkCurrent?.call();
    final saved = await _store.read();
    checkCurrent?.call();
    if (saved != encoded) {
      throw const IosPushLifecycleException(
        'Push overlay write was not durable.',
      );
    }
  }
}

String _key(Community community) => jsonEncode([
  community.id,
  _memberPubkey(community),
  canonicalBuzzPushRelayOrigin(community.relayUrl),
]);

String? _memberPubkey(Community community) {
  if (community.pubkey case final String pubkey) return pubkey;
  final nsec = community.nsec;
  if (nsec == null || nsec.isEmpty) return null;
  final decoded = nostr.Nip19.decode(payload: nsec);
  if (decoded.prefix != nostr.Nip19Prefix.nsec) {
    throw const FormatException(
      'Push lifecycle requires a member signing key.',
    );
  }
  return derivePublicKeyHex(decoded.data);
}

String _newId() {
  final random = Random.secure();
  return List.generate(
    16,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

void _checkQuarantine(_Record record) {
  if (record.quarantined case final String reason) {
    throw IosPushLifecycleQuarantined(reason);
  }
}

Community _apply(Community community, _Document document, _Record record) =>
    community.copyWith(
      pushLifecycleEpoch: document.epoch,
      pushLeaseInstallationId: record.installationId,
      pushSubscriptionState: record.state,
    );

class _Document {
  _Document({required this.epoch, required this.records});
  final String epoch;
  final Map<String, _Record> records;

  Map<String, dynamic> toJson() => {
    'version': 1,
    'epoch': epoch,
    'records': {
      for (final entry in records.entries) entry.key: entry.value.toJson(),
    },
  };

  factory _Document.fromJson(dynamic raw) {
    if (raw is! Map ||
        raw['version'] != 1 ||
        raw['epoch'] is! String ||
        (raw['epoch'] as String).isEmpty ||
        raw['records'] is! Map) {
      throw const FormatException('Invalid iOS push overlay document.');
    }
    final records = <String, _Record>{};
    for (final entry in (raw['records'] as Map).entries) {
      final key = jsonDecode(entry.key as String);
      if (key is! List ||
          key.length != 3 ||
          key[0] is! String ||
          (key[1] != null && key[1] is! String) ||
          key[2] is! String ||
          canonicalBuzzPushRelayOrigin(key[2] as String) != key[2]) {
        throw const FormatException('Invalid iOS push overlay address.');
      }
      records[entry.key as String] = _Record.fromJson(entry.value);
    }
    return _Document(epoch: raw['epoch'] as String, records: records);
  }
}

class _Record {
  const _Record({
    required this.installationId,
    required this.state,
    required this.provenance,
    this.quarantined,
  });

  final String installationId;
  final BuzzPushLeaseSubscriptionState state;
  final String provenance;
  final String? quarantined;

  _Record withState(BuzzPushLeaseSubscriptionState value) => _Record(
    installationId: installationId,
    state: value,
    provenance: provenance,
    quarantined: quarantined,
  );

  Map<String, dynamic> toJson() => {
    'installationId': installationId,
    'state': state.toJson(),
    'provenance': provenance,
    if (quarantined != null) 'quarantined': quarantined,
  };

  factory _Record.fromJson(dynamic raw) {
    if (raw is! Map ||
        raw['installationId'] is! String ||
        !_installationIdPattern.hasMatch(raw['installationId'] as String) ||
        !const {'fresh', 'legacy-grandfathered'}.contains(raw['provenance']) ||
        raw['state'] is! Map ||
        (raw['quarantined'] != null && raw['quarantined'] is! String)) {
      throw const FormatException('Invalid iOS push overlay record.');
    }
    return _Record(
      installationId: raw['installationId'] as String,
      state: BuzzPushLeaseSubscriptionState.fromJson(
        Map<String, dynamic>.from(raw['state'] as Map),
      ),
      provenance: raw['provenance'] as String,
      quarantined: raw['quarantined'] as String?,
    );
  }
}
