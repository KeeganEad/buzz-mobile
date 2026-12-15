import 'package:hooks_riverpod/hooks_riverpod.dart';

import 'nostr_models.dart';
import 'relay_author_provider.dart';
import 'relay_provider.dart';

/// The active relay did not say which key signs its own events.
class RelaySignerUnavailable implements Exception {
  const RelaySignerUnavailable();

  @override
  String toString() => 'The relay did not advertise its signing key';
}

/// The key the active relay signs its own events with: NIP-11 `self`, read
/// once per relay. Read it with [readRelaySigner], which forgets a failure so
/// the next read asks the relay again.
final relaySignerProvider = FutureProvider<String>(
  (ref) async {
    final relay = ref.watch(relayConfigProvider.select((c) => c.baseUrl));
    final key = await ref.watch(relayAuthorProvider(relay).future);
    if (key == null) throw const RelaySignerUnavailable();
    return key;
  },
  // A failure is reported at once and retried by the next read, not held
  // in a retry loop that leaves every member list read waiting.
  retry: (_, _) => null,
);

/// NIP-11 `supported_extensions` entry for NIP-MA (membership authority).
const membershipAuthorityExtension = 'buzz-membership-authority';

/// Whether the active relay lists [membershipAuthorityExtension] in NIP-11:
/// whether a channel's kind:39002 may be signed by that channel's membership
/// authority instead of the relay.
///
/// Read from the same NIP-11 document as [relaySignerProvider], and only once
/// that has a signer, so it fails wherever the signer does. Answering "no" for
/// a relay whose document can't be read would hide every authority channel and
/// let a membership read purge them. Read it with [readRosterTrust].
final relayMembershipAuthoritySupportProvider = FutureProvider<bool>((
  ref,
) async {
  final relay = ref.watch(relayConfigProvider.select((c) => c.baseUrl));
  await ref.watch(relaySignerProvider.future);
  final info = await ref.watch(relayInformationProvider(relay).future);
  if (info == null) throw const RelaySignerUnavailable();
  final extensions = info['supported_extensions'];
  return extensions is List &&
      extensions.contains(membershipAuthorityExtension);
}, retry: (_, _) => null);

/// The active relay's signing key. A read that can't learn it fails rather
/// than trusting an event from an unknown signer, and the failure isn't
/// kept: the next read asks the relay again, whoever saw the failure.
Future<String> readRelaySigner(Ref ref) =>
    readForgettingFailure(ref, relaySignerProvider);

/// Reads [provider], which depends on the active relay's NIP-11 document, and
/// forgets that document if the read fails, so the next read asks the relay
/// again, whoever saw the failure.
Future<T> readForgettingFailure<T>(Ref ref, FutureProvider<T> provider) async {
  // Listening, not just reading, keeps the NIP-11 read active while it
  // retries a dropped connection; an unlistened provider is paused.
  var reading = ref.listen(provider, (_, _) {});
  final earlier = reading.read();
  if (earlier is AsyncError && !earlier.isLoading) {
    // An earlier failure whose reader was disposed before it could clear
    // it. The caller is surely mounted here, so clear it now.
    reading.close();
    forgetRelayInformation(ref);
    reading = ref.listen(provider, (_, _) {});
  }
  var failed = false;
  try {
    return await ref.read(provider.future);
  } catch (_) {
    failed = true;
    rethrow;
  } finally {
    // Stop listening first, so forgetting the failure doesn't start a new
    // read nobody asked for.
    reading.close();
    if (failed && ref.mounted) forgetRelayInformation(ref);
  }
}

/// Drops a failed signer, the NIP-11 reply it was built on (which is cached
/// as a value even when it was refused or had no key) and what was derived
/// from that reply.
void forgetRelayInformation(Ref ref) {
  final relay = ref.read(relayConfigProvider).baseUrl;
  ref
    ..invalidate(relayInformationProvider(relay))
    ..invalidate(relayAuthorProvider(relay))
    ..invalidate(relaySignerProvider)
    ..invalidate(relayMembershipAuthoritySupportProvider);
}

/// Whether [event] is a kind:39002 member list signed by [signer]: the relay,
/// or, in a channel with a membership authority, that channel's authority.
///
/// A list signed by any other key says nothing about who is in a channel.
bool isMemberListSignedBy(NostrEvent event, String signer) =>
    event.kind == 39002 && event.pubkey == signer;
