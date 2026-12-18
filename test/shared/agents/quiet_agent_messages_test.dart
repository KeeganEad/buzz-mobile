import 'dart:async';

import 'package:buzz/shared/agents/quiet_agent_messages.dart';
import 'package:buzz/shared/extensions/quiet_agent_scopes.dart';
import 'package:buzz/shared/mentions/agent_identity_provider.dart';
import 'package:buzz/shared/profile/user_cache_provider.dart';
import 'package:buzz/shared/profile/user_profile.dart';
import 'package:buzz/shared/profile/verified_profile_owner.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz_extension_api/buzz_extension_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;

const _channel = '11111111-1111-4111-8111-111111111111';
final _agent = 'a' * 64;
final _owner = 'b' * 64;

void main() {
  late ProviderContainer container;
  late List<List<NostrEvent>> batches;
  late Completer<List<String?>> checked;
  late NostrEvent evidence;
  late Map<String, String> directoryOwners;

  setUp(() {
    batches = [];
    directoryOwners = {};
    checked = Completer();
    evidence = NostrEvent(
      id: 'c' * 64,
      pubkey: _agent,
      createdAt: 1,
      kind: 0,
      tags: [
        ['auth', _owner, '', 'd' * 128],
      ],
      content: '{}',
      sig: 'e' * 128,
    );
    container = ProviderContainer(
      overrides: [
        relayConfigProvider.overrideWith(_Config.new),
        quietAgentScopesProvider.overrideWith(_Scopes.new),
        knownAgentPubkeysProvider.overrideWithValue(const {}),
        agentOwnersProvider.overrideWith((ref) async => directoryOwners),
        userCacheProvider.overrideWith(
          () => _Cache({
            _agent: UserProfile(pubkey: _agent, ownerEvidence: evidence),
          }),
        ),
        ownerEvidenceVerifierProvider.overrideWithValue((batch) {
          batches.add(batch);
          return checked.future;
        }),
      ],
    );
    addTearDown(container.dispose);
  });

  bool isQuiet(NostrEvent event) => container
      .read(quietAgentMessagesProvider)
      .isQuiet(event, channelType: 'stream');

  void name(List<QuietAgentConversation> conversations) =>
      (container.read(quietAgentScopesProvider.notifier) as _Scopes).set(
        QuietAgentScopes.of(conversations),
      );

  test('owner attestations are checked off the UI isolate, once, and the '
      'sender counts as a person until the check finishes', () async {
    final sub = container.listen(quietAgentMessagesProvider, (_, _) {});
    addTearDown(sub.close);
    final checksBefore = verifiedOwnerChecks;
    name(const [QuietAgentConversation.channel(_channel)]);

    expect(isQuiet(_message(1)), isFalse);
    expect(verifiedOwnerChecks, checksBefore, reason: 'nothing checked here');
    expect(batches, [
      [same(evidence)],
    ]);

    checked.complete([_owner]);
    await pumpEventQueue();
    expect(isQuiet(_message(2)), isTrue);
    expect(batches, hasLength(1), reason: 'each signed profile once');
    expect(verifiedEvidenceOwner(evidence, _agent), _owner);
    expect(verifiedOwnerChecks, checksBefore);
  });

  test('a relayed message is the agent\'s only when the agent\'s checked '
      'profile names the signer, not on the directory\'s word', () async {
    final helper = '9' * 64;
    directoryOwners[helper] = _owner;
    final sub = container.listen(quietAgentMessagesProvider, (_, _) {});
    addTearDown(sub.close);
    name(const [QuietAgentConversation.channel(_channel)]);
    await container.read(agentOwnersProvider.future);

    final relayed = _relayed(1, signer: _owner, agent: helper);
    expect(isQuiet(relayed), isFalse, reason: 'helper\'s profile not checked');
    expect(
      container
          .read(quietAgentMessagesProvider)
          .unknownSenders(relayed, channelType: 'stream'),
      [_owner, helper],
      reason: 'both profiles are worth loading, once',
    );
    expect(
      container
          .read(quietAgentMessagesProvider)
          .unknownSenders(relayed, channelType: 'stream'),
      isEmpty,
    );

    checked.complete([_owner]);
    await pumpEventQueue();
    final fromAgent = _relayed(2, signer: _owner, agent: _agent);
    expect(
      isQuiet(fromAgent),
      isTrue,
      reason: '_agent\'s profile names _owner',
    );
    expect(isQuiet(_relayed(3, signer: helper, agent: _agent)), isFalse);
  });

  test('a relayed message whose agent\'s checked profile names the signer '
      'asks for no sender profile', () async {
    final sub = container.listen(quietAgentMessagesProvider, (_, _) {});
    addTearDown(sub.close);
    checked.complete([_owner]);
    name(const [QuietAgentConversation.channel(_channel)]);
    // Loads and checks _agent's profile, which names _owner.
    container
        .read(quietAgentMessagesProvider)
        .isQuiet(_message(1), channelType: 'stream');
    await pumpEventQueue();

    final relayed = _relayed(2, signer: _owner, agent: _agent);
    expect(isQuiet(relayed), isTrue);
    expect(
      container
          .read(quietAgentMessagesProvider)
          .unknownSenders(relayed, channelType: 'stream'),
      isEmpty,
      reason: 'the agent\'s profile already proves the relay',
    );
  });

  test('a message found quiet stays quiet after switching identity and '
      'back, though no conversation is named any more', () async {
    final sub = container.listen(quietAgentMessagesProvider, (_, _) {});
    addTearDown(sub.close);
    checked.complete([_owner]);
    name(const [QuietAgentConversation.channel(_channel)]);
    await pumpEventQueue();
    final message = _message(1);
    expect(isQuiet(message), isTrue);

    name(const []);
    final config = container.read(relayConfigProvider.notifier) as _Config;
    final first = config.state;
    config.state = RelayConfig(
      baseUrl: first.baseUrl,
      nsec: nostr.Keys.generate().nsec,
    );
    expect(isQuiet(message), isFalse, reason: 'another identity');
    config.state = first;
    expect(isQuiet(message), isTrue);
  });
}

NostrEvent _relayed(int n, {required String signer, required String agent}) =>
    NostrEvent(
      id: n.toRadixString(16).padLeft(64, '0'),
      pubkey: signer,
      createdAt: n,
      kind: EventKind.streamMessage,
      tags: [
        const ['h', _channel],
        ['relayed-from', agent],
      ],
      content: 'step done',
      sig: 'f' * 128,
    );

NostrEvent _message(int n) => NostrEvent(
  id: n.toRadixString(16).padLeft(64, '0'),
  pubkey: _agent,
  createdAt: n,
  kind: EventKind.streamMessage,
  tags: const [
    ['h', _channel],
  ],
  content: 'build finished',
  sig: 'f' * 128,
);

class _Config extends RelayConfigNotifier {
  @override
  RelayConfig build() => RelayConfig(
    baseUrl: 'https://relay.example',
    nsec: nostr.Keys.generate().nsec,
  );
}

class _Scopes extends QuietAgentScopesNotifier {
  @override
  QuietAgentScopes build() => QuietAgentScopes.none;

  void set(QuietAgentScopes scopes) => state = scopes;
}

class _Cache extends UserCacheNotifier {
  _Cache(this._profiles);

  final Map<String, UserProfile> _profiles;

  @override
  Map<String, UserProfile> build() => _profiles;
}
