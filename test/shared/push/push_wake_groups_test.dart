import 'dart:convert';

import 'package:buzz/shared/push/push_subscription.dart';
import 'package:buzz/shared/push/push_wake_groups.dart';
import 'package:buzz/shared/relay/nostr_models.dart';
import 'package:flutter_test/flutter_test.dart';

String _key(int n) => n.toRadixString(16).padLeft(64, '0');

/// Whether a group-only mention notifies the viewer: through a group whose
/// newest roster lists it, with its reach counted as the relay counts it
/// against a lease's `p_tags_max` (block/buzz `push_runtime.rs`, `Recipients`).
void main() {
  final me = _key(1);
  final sender = _key(2);
  final owner = _key(3);
  final lease = BuzzPushSubscription(
    filter: BuzzPushFilter(kinds: const [9], pTags: [me]),
    notificationClass: 'default',
    suppress: const BuzzPushSuppression(pTagsMax: 20),
  );
  List<String> others(int count) => [
    for (var i = 0; i < count; i++) _key(100 + i),
  ];
  NostrEvent mention({List<String> p = const [], bool workflowOwner = false}) =>
      NostrEvent.fromJson({
        'id': _key(9),
        'pubkey': sender,
        'created_at': 2000,
        'kind': 9,
        'tags': [
          ['g', 'eng'],
          for (final key in p) ['p', key],
          if (workflowOwner) ...[
            ['p', owner, '', 'owner'],
            ['buzz:workflow', 'true'],
          ],
        ],
        'content': '@eng',
        'sig': '',
      });
  PushWakeGroupReach eng(List<String> members, {bool mentionable = true}) => (
    described: {'eng'},
    mentionable: {if (mentionable) 'eng'},
    members: {'eng': members.toSet()},
  );
  // The viewer joined eng before the message.
  const joined = PushWakeGroups(joined: {'eng': 1000}, mentionable: {'eng'});

  for (final (name, event, reach, verdict) in [
    // Me and 19 others, with the sender in the group: 20 people besides the
    // sender, at the limit.
    (
      'sender in the group, at the limit',
      mention(),
      eng([me, sender, ...others(19)]),
      PushWakeGroupVerdict.notify,
    ),
    (
      'sender in the group, one past the limit',
      mention(),
      eng([me, sender, ...others(20)]),
      PushWakeGroupVerdict.quiet,
    ),
    // A member tagged as well counts once.
    (
      'a tagged member counts once',
      mention(p: [_key(100)]),
      eng([me, ...others(19)]),
      PushWakeGroupVerdict.notify,
    ),
    // A tag for someone outside the group counts beside its members.
    (
      'a tag outside the group counts',
      mention(p: [_key(50)]),
      eng([me, ...others(19)]),
      PushWakeGroupVerdict.quiet,
    ),
    // The viewer must be in the group's newest roster, and the group still
    // mentionable: a member who left since isn't notified.
    (
      'the newest roster no longer lists the viewer',
      mention(),
      eng([sender, ...others(3)]),
      PushWakeGroupVerdict.quiet,
    ),
    (
      'the group is no longer mentionable',
      mention(),
      eng([me, ...others(3)], mentionable: false),
      PushWakeGroupVerdict.quiet,
    ),
    // A roster that wasn't read can't say.
    (
      'the roster is unread',
      mention(),
      (
        described: {'eng'},
        mentionable: {'eng'},
        members: <String, Set<String>>{},
      ),
      PushWakeGroupVerdict.unknown,
    ),
    // A workflow message's owner attribution isn't a mention.
    (
      'workflow owner attribution does not count',
      mention(workflowOwner: true),
      eng([me, ...others(19)]),
      PushWakeGroupVerdict.notify,
    ),
  ]) {
    test(name, () {
      expect(
        pushWakeGroupVerdict(lease, event, joined, reach, mine: me),
        verdict,
      );
    });
  }

  test('group memory belongs to one viewer and one relay key', () {
    final written = PushWakeGroupMemory(
      viewer: me,
      key: owner,
      asOf: 1000,
      joined: const {'eng': 900},
    ).toJson(1000);
    final same = PushWakeGroupMemory.read(
      written,
      viewer: me,
      key: owner,
      now: 1000,
    );
    expect(same.joined, {'eng': 900});
    expect(same.asOf, 1000);
    // Another viewer on the same relay, or another key, inherits nothing.
    for (final other in [
      PushWakeGroupMemory.read(written, viewer: sender, key: owner, now: 1000),
      PushWakeGroupMemory.read(written, viewer: me, key: sender, now: 1000),
      // Written while the clock ran fast.
      PushWakeGroupMemory.read(written, viewer: me, key: owner, now: 999),
    ]) {
      expect(other.joined, isEmpty);
      expect(other.asOf, isNull);
    }
  });

  test('group memory is bounded on write and on read', () {
    final many = {for (var i = 0; i < 600; i++) 'g$i': i};
    final written = PushWakeGroupMemory(
      viewer: me,
      key: owner,
      asOf: 1000,
      joined: many,
      quiet: {for (var i = 0; i < 600; i++) 'q$i': 2000 + i},
    ).toJson(1000);
    final read = PushWakeGroupMemory.read(
      written,
      viewer: me,
      key: owner,
      now: 1000,
    );
    // The newest joins and the longest-lived judgements.
    expect(read.joined, hasLength(pushWakeGroupMemoryMaxEntries));
    expect(read.joined.containsKey('g599'), isTrue);
    expect(read.joined.containsKey('g0'), isFalse);
    expect(read.quiet, hasLength(pushWakeGroupMemoryMaxEntries));
    // A record past its byte bound is ignored.
    final huge = jsonEncode({
      'viewer': me,
      'key': owner,
      'asOf': 1000,
      'pad': 'x' * pushWakeGroupMemoryMaxBytes,
    });
    expect(
      PushWakeGroupMemory.read(huge, viewer: me, key: owner, now: 1000).asOf,
      isNull,
    );
  });
}
