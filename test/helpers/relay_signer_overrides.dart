import 'package:buzz/shared/relay/relay.dart';
import 'package:hooks_riverpod/misc.dart';

/// Makes [signer] the key the relay signs with, and the relay an ordinary
/// one unless [membershipAuthority] says it supports NIP-MA, so no test
/// reaches for the relay's NIP-11 over the network.
List<Override> relaySignedBy(
  String signer, {
  bool membershipAuthority = false,
}) => [
  relaySignerProvider.overrideWith((ref) async => signer),
  relayMembershipAuthoritySupportProvider.overrideWith(
    (ref) async => membershipAuthority,
  ),
];
