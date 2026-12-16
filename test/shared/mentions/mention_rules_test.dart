import 'dart:convert';
import 'dart:io';

import 'package:buzz/shared/mentions/mention_rules.dart';
import 'package:buzz/shared/mentions/mention_tags.dart';
import 'package:buzz/shared/mentions/name_match.dart';
import 'package:flutter_test/flutter_test.dart';

// Portable fixtures, copied unchanged from buzz-app
// src/bundled/mentions/mention-rules.fixtures.json (mention rules v4).
// Every case runs; none is skipped.
final Map<String, dynamic> _fixtures =
    jsonDecode(
          File(
            'test/shared/mentions/mention-rules.fixtures.json',
          ).readAsStringSync(),
        )
        as Map<String, dynamic>;

// The people search cases of mention rules v6, copied unchanged from the
// `peopleSearch` section of the same buzz-app file. They have their own file:
// v6 also changes `ranking` cases, which the v4 file above does not follow.
final Map<String, dynamic> _peopleSearch =
    jsonDecode(
          File(
            'test/shared/mentions/people-search.fixtures.json',
          ).readAsStringSync(),
        )
        as Map<String, dynamic>;

List<Map<String, dynamic>> _cases(String section) => [
  for (final item in _fixtures[section] as List) item as Map<String, dynamic>,
];

List<Map<String, dynamic>> _tagCases(String section) => [
  for (final item in (_fixtures['tags'] as Map)[section] as List)
    item as Map<String, dynamic>,
];

MentionChoice _choice(Map<String, dynamic> json) {
  final name = json['name'] as String;
  return MentionChoice(
    pubkey: json['pubkey'] as String,
    name: name,
    label: json['label'] as String? ?? name,
    aliases: [
      for (final alias in json['aliases'] as List? ?? [name]) alias as String,
    ],
    member: json['member'] as bool,
    agent: json['agent'] as bool? ?? false,
    owned: json['owned'] as bool? ?? false,
    managed: json['managed'] as bool? ?? false,
    elsewhere: json['elsewhere'] as String?,
  );
}

List<MentionChoice> _choices(Map<String, dynamic> fixture) => [
  for (final choice in fixture['choices'] as List)
    _choice(choice as Map<String, dynamic>),
];

void main() {
  test('reads mention fixtures version 4', () {
    expect(_fixtures['version'], 4);
    final sections = ['matching', 'ranking', 'space', 'query', 'admission'];
    for (final section in sections) {
      expect(_cases(section), isNotEmpty, reason: section);
    }
    expect(_tagCases('write'), isNotEmpty);
    expect(_tagCases('read'), isNotEmpty);
    // Every fixture section above has a group below that runs each case.
    expect(_fixtures.keys.where((key) => !key.startsWith(r'$')).toSet(), {
      ...sections,
      'version',
      'tags',
    });
  });

  group('matching fixtures', () {
    for (final fixture in _cases('matching')) {
      test(fixture['name'], () {
        expect(
          nameMatchTier(fixture['label'] as String, fixture['query'] as String),
          fixture['expected'],
        );
      });
    }
  });

  group('people search fixtures', () {
    final cases = [
      for (final item in _peopleSearch['peopleSearch'] as List)
        item as Map<String, dynamic>,
    ];

    test('reads the people search cases of version 6', () {
      expect(_peopleSearch['version'], 6);
      expect(cases, hasLength(14));
      expect(cases.where((fixture) => fixture['expected'] == 4), hasLength(7));
    });

    for (final fixture in cases) {
      test(fixture['name'], () {
        final label = fixture['label'] as String;
        final query = fixture['query'] as String;
        final expected = fixture['expected'] as int?;
        expect(nameMatchTier(label, query, anyOrder: true), expected);
        // Mention choosers never match in any order: only tiers 0 to 3 are
        // theirs, so a tier 4 case finds nobody in one.
        final mention = expected == 4 ? null : expected;
        expect(nameMatchTier(label, query), mention);
        final choice = MentionChoice(
          pubkey: 'a' * 64,
          name: label,
          label: label,
          aliases: [label],
          member: true,
        );
        expect(mentionMatch(choice, query), mention);
        expect(
          rankMentions([choice], query),
          mention == null ? isEmpty : [choice],
        );
      });
    }
  });

  group('tag writer fixtures', () {
    for (final fixture in _tagCases('write')) {
      test(fixture['name'], () {
        List<String> keys(String field) => [
          for (final key in fixture[field] as List) key as String,
        ];
        final expected = fixture['expected'] as Map;
        // The sender is a member in addition to `members`.
        final members = {...keys('members'), 'f' * 64};
        Object? written() {
          try {
            return {
              'tags': writeMentionTags(
                recipients: keys('recipients'),
                references: keys('references'),
                members: members,
              ),
            };
          } on MentionTagException catch (error) {
            return {
              'error': switch (error.error) {
                MentionTagError.notMember => 'not_member',
                MentionTagError.invalid => 'invalid',
                MentionTagError.tooMany => 'too_many',
              },
            };
          }
        }

        expect(written(), expected);
      });
    }
  });

  group('tag reader fixtures', () {
    for (final fixture in _tagCases('read')) {
      test(fixture['name'], () {
        final read = readMentionTags([
          for (final tag in fixture['tags'] as List)
            [for (final field in tag as List) field as String],
        ]);
        expect({
          'mentions': read.mentions,
          'references': read.references,
        }, fixture['expected']);
      });
    }
  });

  group('ranking fixtures', () {
    for (final fixture in _cases('ranking')) {
      test(fixture['name'], () {
        final history = {
          for (final entry in (fixture['history'] as Map? ?? const {}).entries)
            entry.key as String: entry.value as int,
        };
        final presence = fixture['presence'] as Map? ?? const {};
        final ranked = rankMentions(
          _choices(fixture),
          fixture['query'] as String,
          history: history,
          presence: (key) => presence[key] as String? ?? 'unknown',
        );
        expect([for (final c in ranked) c.pubkey], fixture['expected']);
      });
    }
  });

  group('Space fixtures', () {
    for (final fixture in _cases('space')) {
      test(fixture['name'], () {
        expect(
          exactMention(_choices(fixture), fixture['query'] as String),
          fixture['expected'],
        );
      });
    }
  });

  group('query syntax fixtures', () {
    for (final fixture in _cases('query')) {
      test(fixture['name'], () {
        final query = findMentionQuery(
          fixture['text'] as String,
          fixture['caret'] as int,
        );
        final expected = fixture['expected'] as Map?;
        expect(
          query == null
              ? null
              : {'start': query.start, 'end': query.end, 'query': query.query},
          expected,
        );
      });
    }
  });

  group('multi-word admission fixtures', () {
    for (final fixture in _cases('admission')) {
      test(fixture['name'], () {
        expect(
          matchesMentionQuery(fixture['query'] as String, [
            for (final name in fixture['names'] as List) name as String,
          ]),
          fixture['expected'],
        );
      });
    }
  });

  test('a workflow owner attribution does not address its owner', () {
    final me = 'a' * 64;
    for (final (tags, addressed) in [
      (
        [
          ['p', me],
        ],
        true,
      ),
      (
        [
          ['p', me.toUpperCase()],
        ],
        true,
      ),
      (
        [
          ['p', me, '', 'owner'],
          ['buzz:workflow', 'true'],
        ],
        false,
      ),
      (
        [
          ['p', me, '', 'owner'],
          ['buzz:workflow', 'true'],
          ['p', me],
        ],
        true,
      ),
      // Without the workflow marker the fourth field means something else,
      // such as a NIP-29 roster role.
      (
        [
          ['p', me, '', 'owner'],
        ],
        true,
      ),
      (
        [
          ['p', 'b' * 64],
        ],
        false,
      ),
      // The marker counts wherever it sits, and for a key in either case.
      (
        [
          ['buzz:workflow', 'true'],
          ['p', me.toUpperCase(), '', 'owner'],
        ],
        false,
      ),
      (
        [
          ['p', me],
          ['buzz:workflow', 'true'],
          ['p', me, '', 'owner'],
        ],
        true,
      ),
      // Someone else addressed beside the owner's attribution.
      (
        [
          ['p', 'b' * 64],
          ['p', me, '', 'owner'],
          ['buzz:workflow', 'true'],
        ],
        false,
      ),
      // Only a fourth field of `owner` is an attribution.
      (
        [
          ['p', me, '', 'member'],
          ['buzz:workflow', 'true'],
        ],
        true,
      ),
      (
        [
          ['p', me, 'wss://relay.example.org'],
          ['buzz:workflow', 'true'],
        ],
        true,
      ),
      // Only the exact two-field marker makes a workflow message.
      for (final marker in [
        ['buzz:workflow', 'false'],
        ['buzz:workflow', 'true', 'extra'],
        ['buzz:workflow'],
      ])
        (
          [
            ['p', me, '', 'owner'],
            marker,
          ],
          true,
        ),
      (
        [
          ['p'],
          <String>[],
          ['buzz:workflow', 'true'],
        ],
        false,
      ),
      (<List<String>>[], false),
    ]) {
      expect(tagsAddress(tags, me), addressed, reason: '$tags');
    }
  });

  test('order does not depend on input order', () {
    // Review case: owned Zed, unowned Alpha, human Mary.
    const zed = MentionChoice(
      pubkey: 'a',
      name: 'Zed',
      label: 'Zed',
      aliases: ['Zed'],
      member: true,
      agent: true,
      owned: true,
    );
    const alpha = MentionChoice(
      pubkey: 'b',
      name: 'Alpha',
      label: 'Alpha',
      aliases: ['Alpha'],
      member: true,
      agent: true,
    );
    const mary = MentionChoice(
      pubkey: 'c',
      name: 'Mary',
      label: 'Mary',
      aliases: ['Mary'],
      member: true,
    );
    for (final rows in [
      [zed, alpha, mary],
      [zed, mary, alpha],
      [alpha, zed, mary],
      [alpha, mary, zed],
      [mary, zed, alpha],
      [mary, alpha, zed],
    ]) {
      expect(rankMentions(rows, ''), [zed, alpha, mary]);
    }
  });
}
