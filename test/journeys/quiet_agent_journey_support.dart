import 'dart:convert';

import 'package:buzz/shared/crypto/event_signing.dart';
import 'package:buzz/shared/crypto/nip_oa.dart';
import 'package:buzz/shared/extensions/extension_registry.dart';
import 'package:buzz/shared/profile/profile_event_parser.dart';
import 'package:buzz/shared/profile/user_cache_provider.dart';
import 'package:buzz/shared/profile/verified_profile_owner.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz_extension_api/buzz_extension_api.dart';
import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/misc.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:pointycastle/digests/sha256.dart';

import 'app_journey.dart';

/// Shared by the quiet agent journeys and the live work budget journey.
List<Override> quietAgentOverrides(BuzzExtension extension) => [
  buzzExtensionsProvider.overrideWithValue([extension]),
  // Keep profile parsing and owner checks real, but off the isolate fake
  // async can't run.
  profileEventBatchParserProvider.overrideWithValue(
    (events) async => events.map(parseProfileEvent).toList(),
  ),
  // Profiles admitted from a directory keep their id, signature and owner
  // checks too, so a lookup never waits behind one fake async can't parse.
  admittedProfileParserProvider.overrideWithValue(
    (events) async => [
      for (final event in events)
        if (event.kind == 0 && _signed(event)) ?_parsedOrNull(event),
    ],
  ),
  ownerEvidenceVerifierProvider.overrideWithValue(
    (evidence) async => evidence.map(verifiedProfileOaOwnerPubkey).toList(),
  ),
];

bool _signed(NostrEvent event) {
  try {
    verifiedNostrEventFromJson(jsonEncode(event.toJson()));
    return true;
  } catch (_) {
    return false;
  }
}

ParsedProfileEvent? _parsedOrNull(NostrEvent event) {
  try {
    return parseProfileEvent(event, verified: true);
  } catch (_) {
    return null;
  }
}

/// An extension that names quiet agent conversations when the test says so.
final class QuietTestExtension extends BuzzExtension {
  ExtensionHost? host;
  final scopes = ValueNotifier<QuietAgentConversations?>(null);

  @override
  String get id => 'test.quiet';

  @override
  List<ExtensionDestination> destinations(ExtensionHost host) => const [];

  @override
  ValueListenable<QuietAgentConversations?> quietAgentConversations(
    ExtensionHost host,
  ) {
    this.host = host;
    return scopes;
  }

  void name(List<QuietAgentConversation> conversations) {
    scopes.value = QuietAgentConversations(
      identity: host!.identity!,
      conversations: conversations,
    );
  }
}

/// Messages from people and agents other than the app user, live.
class AgentPosts {
  AgentPosts(this.app);

  final AppJourney app;
  var _clock = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 1000;

  NostrEvent by(
    nostr.Keys author,
    String channel,
    String text, {
    NostrEvent? replyTo,
    bool mentionsMe = false,
    String? relayedFrom,
  }) {
    final event = app.relay.sign(
      kind: EventKind.streamMessage,
      content: text,
      createdAt: ++_clock,
      author: author,
      tags: [
        ['h', channel],
        if (mentionsMe) ['p', app.relay.pubkey],
        if (replyTo != null) ...[
          ['e', replyTo.id, '', 'root'],
          ['e', replyTo.id, '', 'reply'],
        ],
        if (relayedFrom != null) ['relayed-from', relayedFrom],
      ],
    );
    app.relay.deliver(event);
    return event;
  }
}

NostrEvent agentDirectoryEntry(AppJourney app, nostr.Keys agent) =>
    app.relay.sign(
      kind: 10100,
      content: jsonEncode({'name': 'Agent ${agent.public.substring(0, 6)}'}),
      author: agent,
      tags: const [],
    );

NostrEvent agentProfile(
  AppJourney app,
  nostr.Keys agent,
  String name, {
  required nostr.Keys owner,
}) => app.relay.sign(
  kind: 0,
  content: jsonEncode({'name': name}),
  author: agent,
  tags: [agentAuthTag(owner, agent.public)],
);

/// A NIP-OA owner attestation: [owner] vouches for [agentPubkey].
List<String> agentAuthTag(nostr.Keys owner, String agentPubkey) {
  final digest = SHA256Digest().process(
    Uint8List.fromList(
      utf8.encode('nostr:agent-auth:${agentPubkey.toLowerCase()}:'),
    ),
  );
  final message = digest
      .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
      .join();
  final signature = nostr.Schnorr.sign(
    secretKey: owner.secret,
    message: message,
  );
  return ['auth', owner.public, '', signature];
}
