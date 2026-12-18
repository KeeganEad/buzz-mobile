import 'dart:convert';
import 'dart:isolate';

import 'package:buzz/shared/crypto/event_signing.dart';

import '../crypto/nip_oa.dart';
import '../relay/nostr_models.dart';
import 'user_profile.dart';

/// A verified profile together with its NIP-01 replacement order.
typedef ParsedProfileEvent = ({
  UserProfile profile,
  int createdAt,
  String eventId,
});

/// Parses and verifies profile history without blocking the UI isolate.
///
/// Capture only the event batch here, never a provider or its surrounding
/// context. NIP-OA verification performs synchronous elliptic-curve work.
Future<List<ParsedProfileEvent>> parseProfileEventBatch(
  List<NostrEvent> events,
) => Isolate.run(() => _parseBatch(events));

/// [parseProfileEventBatch] that leaves out a profile it can't parse
/// instead of failing the batch, in the same single isolate call.
Future<List<ParsedProfileEvent>> parseProfileEventBatchSkippingMalformed(
  List<NostrEvent> events,
) => Isolate.run(() => _parseBatch(events, skipMalformed: true));

/// [parseProfileEventBatchSkippingMalformed] for profiles another reader
/// fetched: it also leaves out an event whose id or signature fails, and
/// records an owner only when its whole attestation verifies
/// ([verifiedProfileOaOwnerPubkey]).
Future<List<ParsedProfileEvent>> parseVerifiedProfileEventBatch(
  List<NostrEvent> events,
) => Isolate.run(() => _parseBatch(events, skipMalformed: true, verify: true));

List<ParsedProfileEvent> _parseBatch(
  List<NostrEvent> events, {
  bool skipMalformed = false,
  bool verify = false,
}) {
  final latest = <String, NostrEvent>{};
  for (final event in events) {
    if (event.kind != 0 || (verify && !_signed(event))) continue;
    final pubkey = event.pubkey.toLowerCase();
    final current = latest[pubkey];
    if (current == null ||
        event.createdAt > current.createdAt ||
        (event.createdAt == current.createdAt &&
            event.id.compareTo(current.id) < 0)) {
      latest[pubkey] = event;
    }
  }
  if (!skipMalformed) {
    return [for (final event in latest.values) parseProfileEvent(event)];
  }
  final parsed = <ParsedProfileEvent>[];
  for (final event in latest.values) {
    try {
      parsed.add(parseProfileEvent(event, verified: verify));
    } catch (_) {}
  }
  return parsed;
}

bool _signed(NostrEvent event) {
  try {
    verifiedNostrEventFromJson(jsonEncode(event.toJson()));
    return true;
  } catch (_) {
    return false;
  }
}

/// Parses a single live profile, including its verified owner attribution:
/// with [verified], one whose signature and attestation conditions hold too.
ParsedProfileEvent parseProfileEvent(
  NostrEvent event, {
  bool verified = false,
}) {
  final data = ProfileData.fromEvent(event);
  return (
    profile: UserProfile(
      pubkey: data.pubkey.toLowerCase(),
      name: data.name,
      displayName: data.displayName,
      avatarUrl: data.avatarUrl,
      about: data.about,
      timeZone: data.timeZone,
      nip05Handle: data.nip05,
      ownerPubkey: verified
          ? verifiedProfileOaOwnerPubkey(event)
          : verifiedOaOwnerPubkey(event.tags, event.pubkey),
      ownerEvidence: carriesOwnerAttestation(event) ? event : null,
      declaresAgent: data.declaresAgent,
    ),
    createdAt: event.createdAt,
    eventId: event.id,
  );
}

/// Whether [event] has an `auth` tag, so it is kept as owner evidence.
bool carriesOwnerAttestation(NostrEvent event) =>
    event.kind == 0 &&
    event.tags.any((tag) => tag.isNotEmpty && tag[0] == 'auth');
