import 'package:flutter/foundation.dart';
import '../utils/string_utils.dart';
import '../relay/nostr_models.dart';
import '../crypto/nip_oa.dart';
import '../verified_profiles/verified_profile.dart';

@immutable
class DirectoryUser {
  final String pubkey;
  final String? displayName;
  final String? avatarUrl;
  final String? nip05Handle;
  final bool isAgent;

  const DirectoryUser({
    required this.pubkey,
    this.displayName,
    this.avatarUrl,
    this.nip05Handle,
    this.isAgent = false,
  });

  String get label {
    final display = displayName?.trim();
    if (display != null && display.isNotEmpty) {
      return display;
    }
    final nip05 = nip05Handle?.trim();
    if (nip05 != null && nip05.isNotEmpty) {
      return nip05;
    }
    return shortPubkey(pubkey);
  }

  String get secondaryLabel {
    final nip05 = nip05Handle?.trim();
    if (nip05 != null && nip05.isNotEmpty && nip05 != label) {
      return nip05;
    }
    // The primary label is already the compact key when no name or NIP-05
    // exists; a second key-shaped line would only duplicate it.
    final display = displayName?.trim();
    return display != null && display.isNotEmpty ? shortPubkey(pubkey) : '';
  }

  /// Avatar initial — name-derived when available, otherwise keyed to the
  /// hex public key so unnamed identities keep distinct initials (a compact
  /// npub would render `N` for everyone).
  String get initial {
    final display = displayName?.trim();
    if (display != null && display.isNotEmpty) return display[0].toUpperCase();
    final nip05 = nip05Handle?.trim();
    if (nip05 != null && nip05.isNotEmpty) return nip05[0].toUpperCase();
    return pubkey.isNotEmpty ? pubkey[0].toUpperCase() : '?';
  }
}

/// Converts the people a profile search found into a directory.
///
/// The directory listing is alphabetized. Search results pass
/// [alphabetize] false to keep the relay's order, which ranks the best name
/// match first.
List<DirectoryUser> directoryUsersFromSearch(
  List<SearchedPerson> people, {
  bool alphabetize = true,
}) {
  DirectoryUser fromProfile(String pubkey, NostrEvent event) {
    final profile = ProfileData.fromEvent(event);
    return DirectoryUser(
      pubkey: pubkey,
      displayName: profile.displayName,
      avatarUrl: profile.avatarUrl,
      nip05Handle: profile.nip05,
      isAgent: verifiedOaOwnerPubkey(event.tags, event.pubkey) != null,
    );
  }

  final users = [
    for (final person in people)
      if (person.profile case final event?)
        fromProfile(person.pubkey, event)
      else
        DirectoryUser(
          pubkey: person.pubkey,
          displayName: person.verified?.displayName,
        ),
  ];
  if (alphabetize) {
    users.sort((a, b) {
      final labelComparison = a.label.toLowerCase().compareTo(
        b.label.toLowerCase(),
      );
      return labelComparison != 0
          ? labelComparison
          : a.pubkey.compareTo(b.pubkey);
    });
  }
  return users;
}
