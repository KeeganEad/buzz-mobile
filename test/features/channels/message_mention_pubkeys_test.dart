import 'package:buzz/features/channels/message_mention_pubkeys.dart';
import 'package:buzz/shared/profile/user_profile.dart';
import 'package:flutter_test/flutter_test.dart';

const _self = 'self';
const _agent = 'agent';
const _declared = 'declared';
const _human = 'human';

final _profiles = {
  _agent: const UserProfile(pubkey: _agent, ownerPubkey: _human),
  _declared: const UserProfile(pubkey: _declared, declaresAgent: true),
  _human: const UserProfile(pubkey: _human),
};

void main() {
  test('a 1:1 DM implicitly addresses an agent partner', () {
    expect(
      messageMentionPubkeys(
        senderPubkey: _self,
        explicitMentions: const [],
        dmPartners: const [_self, _agent],
        profiles: () => _profiles,
      ),
      [_agent],
    );
    // An agent known from the directory without a cached profile.
    expect(
      messageMentionPubkeys(
        senderPubkey: _self,
        explicitMentions: const [],
        dmPartners: const [_human],
        knownAgentPubkeys: () => const {_human},
        profiles: () => {_human: _profiles[_human]!},
      ),
      [_human],
    );
  });

  test('a 1:1 DM partner whose profile declares is_agent without an owner is '
      'tagged', () {
    expect(
      messageMentionPubkeys(
        senderPubkey: _self,
        explicitMentions: const [],
        dmPartners: const [_declared],
        profiles: () => _profiles,
      ),
      [_declared],
    );
  });

  test('a 1:1 DM partner the app holds nothing about is tagged', () {
    expect(
      messageMentionPubkeys(
        senderPubkey: _self,
        explicitMentions: const [],
        dmPartners: const ['stranger'],
        profiles: () => _profiles,
      ),
      ['stranger'],
    );
  });

  test('keeps explicit mentions first and deduplicates DM partners', () {
    expect(
      messageMentionPubkeys(
        senderPubkey: _self,
        explicitMentions: const [_human, _agent],
        dmPartners: const [_agent],
        profiles: () => _profiles,
      ),
      [_human, _agent],
    );
  });

  test('a known human DM partner is tagged only by a typed mention', () {
    expect(
      messageMentionPubkeys(
        senderPubkey: _self,
        explicitMentions: const [],
        dmPartners: const [_human],
        profiles: () => _profiles,
      ),
      isEmpty,
    );
    expect(
      messageMentionPubkeys(
        senderPubkey: _self,
        explicitMentions: const [_human],
        dmPartners: const [_human],
        profiles: () => _profiles,
      ),
      [_human],
    );
  });

  test('a group DM of agents, humans and unknowns gets no implicit tags, '
      'only typed mentions', () {
    expect(
      messageMentionPubkeys(
        senderPubkey: _self,
        explicitMentions: const [],
        dmPartners: const [_human, _agent, _declared, 'stranger'],
        knownAgentPubkeys: () => const {_agent},
        profiles: () => _profiles,
      ),
      isEmpty,
    );
    expect(
      messageMentionPubkeys(
        senderPubkey: _self,
        explicitMentions: const [_agent],
        dmPartners: const [_human, _agent, 'stranger'],
        profiles: () => _profiles,
      ),
      [_agent],
    );
  });

  test('the directory is read only for an unmentioned 1:1 partner the cache '
      "doesn't already settle", () {
    var reads = 0;
    Set<String> directory() {
      reads++;
      return const {};
    }

    messageMentionPubkeys(
      senderPubkey: _self,
      explicitMentions: const [],
      knownAgentPubkeys: directory,
    );
    messageMentionPubkeys(
      senderPubkey: _self,
      explicitMentions: const [],
      dmPartners: const [_human, _agent],
      knownAgentPubkeys: directory,
      profiles: () => _profiles,
    );
    messageMentionPubkeys(
      senderPubkey: _self,
      explicitMentions: const [_human],
      dmPartners: const [_human],
      knownAgentPubkeys: directory,
      profiles: () => _profiles,
    );
    messageMentionPubkeys(
      senderPubkey: _self,
      explicitMentions: const [],
      dmPartners: const [_agent],
      knownAgentPubkeys: directory,
      profiles: () => _profiles,
    );
    expect(reads, 0);
  });

  test('outside a DM, addresses only explicit mentions', () {
    expect(
      messageMentionPubkeys(
        senderPubkey: _self,
        explicitMentions: const [],
        profiles: () => const {},
      ),
      isEmpty,
    );
  });
}
