import 'dart:async';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../crypto/nip_oa.dart';
import '../relay/nostr_models.dart';
import 'user_cache_provider.dart';

/// Verification results by signed profile. The user cache keeps one event
/// object per winning profile, so a repaint or a reopened thread reuses the
/// result, and a newer profile is a new object that is checked again.
final _verifiedOwners = Expando<({String? owner})>();

/// How many signed profiles [verifiedEvidenceOwner] has checked, for tests
/// that bound when the check runs.
@visibleForTesting
int verifiedOwnerChecks = 0;

/// The owner that [evidence] attests for [pubkey]: the profile must be
/// [pubkey]'s own, with a valid id and signature and a valid owner
/// attestation (see [verifiedProfileOaOwnerPubkey]). Null otherwise.
String? verifiedEvidenceOwner(NostrEvent evidence, String pubkey) {
  if (evidence.pubkey.toLowerCase() != pubkey.toLowerCase()) return null;
  return (_verifiedOwners[evidence] ??= () {
    verifiedOwnerChecks++;
    return (owner: verifiedProfileOaOwnerPubkey(evidence));
  }()).owner;
}

/// The result [verifiedEvidenceOwner] already has for [evidence], without
/// checking it: null when it hasn't been checked yet.
({String? owner})? checkedEvidenceOwner(NostrEvent evidence, String pubkey) {
  if (evidence.pubkey.toLowerCase() != pubkey.toLowerCase()) {
    return (owner: null);
  }
  return _verifiedOwners[evidence];
}

/// Checks signed profiles' owner attestations, returning each one's owner
/// (or null) in order.
typedef OwnerEvidenceVerifier =
    Future<List<String?>> Function(List<NostrEvent> evidence);

/// Checks [evidence] off the UI isolate: each check is elliptic-curve work.
Future<List<String?>> verifyOwnerEvidenceBatch(List<NostrEvent> evidence) =>
    Isolate.run(() => [for (final event in evidence) _owner(event)]);

String? _owner(NostrEvent event) => verifiedProfileOaOwnerPubkey(event);

/// How [VerifiedOwnersNotifier] checks a batch; tests replace it, since fake
/// async can't run an isolate.
final ownerEvidenceVerifierProvider = Provider<OwnerEvidenceVerifier>(
  (ref) => verifyOwnerEvidenceBatch,
);

/// Checks signed profiles in batches off the UI isolate and stores each
/// result where [verifiedEvidenceOwner] and [checkedEvidenceOwner] find it.
/// Its state counts finished batches, so a reader of
/// [checkedEvidenceOwner] can rebuild when results arrive.
///
/// Each signed profile is checked once: the user cache keeps one event
/// object per winning profile, so a batch holds at most one event per cached
/// profile with an owner attestation.
class VerifiedOwnersNotifier extends Notifier<int> {
  final _queued = Expando<bool>();

  @override
  int build() => 0;

  /// Starts checking each of [evidence] not already checked or queued. The
  /// state changes only once a batch finishes, never during this call, so a
  /// provider may call it while it builds.
  void verify(Iterable<NostrEvent> evidence) {
    final batch = [
      for (final event in evidence)
        if (_verifiedOwners[event] == null && _queued[event] == null) event,
    ];
    if (batch.isEmpty) return;
    for (final event in batch) {
      _queued[event] = true;
    }
    unawaited(_check(batch));
  }

  /// A failed batch stays unchecked without a rebuild, so it is tried again
  /// when the user cache next changes rather than in a loop.
  Future<void> _check(List<NostrEvent> batch) async {
    try {
      final owners = await ref.read(ownerEvidenceVerifierProvider)(batch);
      for (final (index, event) in batch.indexed) {
        _verifiedOwners[event] ??= (owner: owners[index]);
      }
      if (ref.mounted) state++;
    } catch (error) {
      debugPrint('[VerifiedOwners] check failed: $error');
    } finally {
      for (final event in batch) {
        _queued[event] = null;
      }
    }
  }
}

final verifiedOwnersProvider = NotifierProvider<VerifiedOwnersNotifier, int>(
  VerifiedOwnersNotifier.new,
);

/// The verified owner of [pubkey], from the signed profile the user cache
/// holds for it. Null when it has no attestation, or its signed profile has
/// not been fetched yet (such as an entry restored from an older snapshot).
///
/// A newer profile replaces the evidence, so one that drops the attestation
/// clears the owner at once. Profiles are not requested here; callers ask
/// the user cache for the identities they show.
final verifiedProfileOwnerProvider = Provider.autoDispose
    .family<String?, String>((ref, pubkey) {
      final key = pubkey.toLowerCase();
      final evidence = ref.watch(
        userCacheProvider.select((cache) => cache[key]?.ownerEvidence),
      );
      return evidence == null ? null : verifiedEvidenceOwner(evidence, key);
    });
