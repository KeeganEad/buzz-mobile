import 'dart:collection';

import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/search/name_match.dart';
import 'package:buzz/features/search/search_provider.dart';
import 'package:flutter_test/flutter_test.dart';

/// A query's letters, counting each read of one.
class _CountedLetters extends ListBase<String> {
  _CountedLetters(this._letters);

  final List<String> _letters;
  var reads = 0;

  @override
  int get length => _letters.length;

  @override
  set length(int length) => throw UnsupportedError('fixed length');

  @override
  String operator [](int index) {
    reads++;
    return _letters[index];
  }

  @override
  void operator []=(int index, String value) => throw UnsupportedError('fixed');
}

// Channel rows rank like buzz-app search: match rank, archived half a step
// behind, joined channels first on a tie, open channels by name, top eight.
void main() {
  test('search ranks channels like desktop', () {
    final cases = <(String, List<Channel>, String, List<String>)>[
      (
        'joined wins a tie with an open channel listed and named first',
        [_channel('ops-a', isMember: false), _channel('ops-b', isMember: true)],
        'ops',
        ['ops-b', 'ops-a'],
      ),
      (
        'open channels tie by name, joined ones keep list order',
        [
          _channel('ops-z', isMember: true),
          _channel('ops-y', isMember: false),
          _channel('ops-a', isMember: true),
          _channel('ops-b', isMember: false),
        ],
        'ops',
        ['ops-z', 'ops-a', 'ops-b', 'ops-y'],
      ),
      (
        'archived ranks half a step behind and only for members',
        [
          _channel('ops-old', isMember: true, archived: true),
          _channel('ops-live', isMember: true),
          _channel('ops-gone', isMember: false, archived: true),
        ],
        'ops',
        ['ops-live', 'ops-old'],
      ),
      (
        'archived exact still leads a worse live match',
        [
          _channel('team-ops', isMember: true),
          _channel('ops', isMember: true, archived: true),
        ],
        'ops',
        ['ops', 'team-ops'],
      ),
      (
        'private channels need membership, DMs never show',
        [
          _channel('ops-private', isMember: false, visibility: 'private'),
          _channel('ops-mine', isMember: true, visibility: 'private'),
          _channel('ops-dm', isMember: true, channelType: 'dm'),
        ],
        'ops',
        ['ops-mine'],
      ),
      (
        'a leading # is ignored',
        [_channel('general', isMember: true)],
        '#gen',
        ['general'],
      ),
      (
        'a bare # lists joined channels only',
        [_channel('a', isMember: false), _channel('b', isMember: true)],
        '#',
        ['b'],
      ),
      (
        'the exact name leads past eight weaker matches, cut to eight',
        [
          for (var i = 1; i <= 9; i++) _channel('team-ops-$i', isMember: true),
          _channel('ops', isMember: false),
        ],
        'ops',
        ['ops', for (var i = 1; i <= 7; i++) 'team-ops-$i'],
      ),
    ];
    for (final (reason, channels, query, names) in cases) {
      expect(
        rankSearchChannels(channels, query).map((channel) => channel.name),
        names,
        reason: reason,
      );
    }
  });

  // Channels are ranked at every keystroke, on the UI isolate. No clock: the
  // cost is counted in reads of the query's letters.
  test('a long query costs each channel no more than a short one', () {
    final channels = [
      for (var i = 0; i < 2000; i++)
        _channel('Team-Launch-Planning-$i', isMember: i.isEven),
    ];
    List<String> ranked(String text, List<String> letters) => [
      for (final channel in rankChannelsByNeedle(
        channels,
        MatchNeedle.of(text, letters),
      ))
        channel.name,
    ];

    // A paste with no space, longer than any name: no name can match it, and
    // none reads a letter of it to find that out.
    final paste = _CountedLetters(List.filled(4000, 's'));
    expect(ranked('s' * 4000, paste), isEmpty);
    expect(paste.reads, 0);

    // A paste of words. Without their spaces the letters are still longer
    // than any name, so they are not read either.
    final text = ('team launch planning ' * 200).trim();
    final words = _CountedLetters(text.replaceAll(' ', '').split(''));
    expect(words.length, greaterThan(3000));
    expect(ranked(text, words), isEmpty);
    expect(words.reads, 0);
    // The typed text gives the same rows as the prepared one.
    expect(rankSearchChannels(channels, text), isEmpty);
    expect(rankSearchChannels(channels, 'S' * 4000), isEmpty);

    // Letters that fit a name are read, and rank as before: the count is of
    // real reads. Each name reads them in proportion to its own length.
    final fits = _CountedLetters('tlp'.split(''));
    final names = [
      for (final i in [0, 2, 4, 6, 8, 10, 12, 14]) 'Team-Launch-Planning-$i',
    ];
    expect(ranked('tlp', fits), names);
    expect(rankSearchChannels(channels, 'TLP').map((c) => c.name), names);
    expect(fits.reads, greaterThan(channels.length));
    expect(fits.reads, lessThan(channels.length * 200));
  });

  // What a keystroke's ranking costs a long channel list, counted: no clock.
  test('a keystroke matches and orders no more channels than it must', () {
    List<String> names(Iterable<Channel> channels) => [
      for (final channel in channels) channel.name,
    ];
    int counted(int Function() count, void Function() run) {
      final before = count();
      run();
      return count() - before;
    }

    // A name that does not hold the typed letters in order is not split into
    // code points, and reads none of the letters: "tlq" finds its "t" and
    // "l" in every name and its "q" in none.
    final planning = [
      for (var i = 0; i < 2000; i++)
        _channel('Team-Launch-Planning-$i', isMember: true),
    ];
    final misses = _CountedLetters('tlq'.split(''));
    expect(
      counted(
        () => debugMatchNamesSplit,
        () => expect(
          rankChannelsByNeedle(planning, MatchNeedle.of('tlq', misses)),
          isEmpty,
        ),
      ),
      0,
    );
    expect(misses.reads, 0);
    // The count is of real splits: each name that holds "tlp" is split.
    expect(
      counted(
        () => debugMatchNamesSplit,
        () => rankSearchChannels(planning, 'tlp'),
      ),
      planning.length,
    );

    // The rows are the best eight, kept as the pass goes; the matches are
    // not sorted. 5,000 matches already in rank order cost one comparison
    // each, where sorting them costs tens of thousands.
    final inOrder = [
      for (var i = 0; i < 5000; i++) _channel('ops-$i', isMember: true),
    ];
    expect(
      counted(
        () => debugSearchChannelComparisons,
        () => expect(
          names(rankSearchChannels(inOrder, 'ops')),
          names(inOrder.take(8)),
        ),
      ),
      lessThan(inOrder.length),
    );
    // At worst each match is better than every row so far, and is compared
    // with each of the eight.
    final bestLast = [
      for (var i = 0; i < 5000; i++)
        _channel('ops-${9999 - i}', isMember: false),
    ];
    expect(
      counted(
        () => debugSearchChannelComparisons,
        () => expect(
          names(rankSearchChannels(bestLast, 'ops')),
          names(bestLast.reversed.take(8)),
        ),
      ),
      lessThanOrEqualTo(bestLast.length * searchChannelResultLimit),
    );

    // Once the eight rows all hold the text as a part of their names, a name
    // that holds only its letters cannot be a row: it would rank behind
    // every one of them. It is matched without the word-run search, and so
    // is not split. Until then each such name is split and searched.
    final loose = [
      for (var i = 0; i < 2000; i++)
        _channel('tools-events-$i', isMember: false),
    ];
    final parts = [
      for (var i = 0; i < 8; i++) _channel('team-$i', isMember: false),
    ];
    final bound = <(String, List<Channel>, int, List<String>)>[
      (
        'eight names hold the text: only the three before them are split',

        [...loose.take(3), ...parts, ...loose.skip(3)],

        3,

        names(parts),
      ),
      (
        'the worst row holds the text mid-word and is archived',

        [
          ...parts.take(7),
          _channel('notes-old', isMember: true, archived: true),
          ...loose,
        ],

        0,

        [...names(parts.take(7)), 'notes-old'],
      ),
      (
        'seven names hold the text, so a later name can still be the eighth',

        [
          ...parts.take(7),
          ...loose,
          _channel('tools-events-joined', isMember: true),
        ],

        loose.length + 1,

        [...names(parts.take(7)), 'tools-events-joined'],
      ),
    ];
    for (final (reason, list, split, rows) in bound) {
      late RankedChannels te;
      expect(
        counted(
          () => debugMatchNamesSplit,
          () => te = RankedChannels.of(list, MatchNeedle('te')),
        ),
        split,
        reason: reason,
      );
      expect(names(te.rows), rows, reason: reason);
      // A name matched without the search is still a match, which the next
      // key narrows from: "tee" finds only such names.
      expect(te.matched.length, list.length, reason: reason);
      final tee = RankedChannels.of(list, MatchNeedle('tee'), narrowing: te);
      expect(tee.rows.length, searchChannelResultLimit, reason: reason);
      expect(
        names(tee.rows),
        everyElement(startsWith('tools-events-')),
        reason: reason,
      );
      expect(
        names(tee.rows),
        names(RankedChannels.of(list, MatchNeedle('tee')).rows),
        reason: reason,
      );
    }
    // Text with an astral character is matched by character with or without
    // the search: a name that holds halves of two other characters where
    // the text has one is no match, though it holds the text's UTF-16 units
    // in order.
    final faces = [
      for (var i = 0; i < 8; i++) _channel('x😀-$i', isMember: true),
      _channel('x\u{1F601}\u{1FA00}', isMember: true),
    ];
    final face = RankedChannels.of(faces, MatchNeedle('x😀'));
    expect(names(face.rows), names(faces.take(8)));
    expect(face.matched.length, 8);

    // Text typed on to the last text matches only the names that text
    // matched: a name that matches the longer text matched the shorter.
    final mixed = [
      for (var i = 0; i < 1000; i++) ...[
        _channel('team-$i', isMember: i.isEven),
        _channel('ops-$i', isMember: true),
        _channel('tools-$i', isMember: false),
        _channel('atlas-$i', isMember: true, archived: i.isOdd),
      ],
    ];
    RankedChannels rank(
      String text, {
      RankedChannels? after,
      List<Channel>? of,
    }) => RankedChannels.of(of ?? mixed, MatchNeedle(text), narrowing: after);
    int matched(void Function() run) =>
        counted(() => debugSearchChannelNamesMatched, run);

    late RankedChannels t;
    expect(matched(() => t = rank('t')), mixed.length);
    expect(t.matched.length, 3000);
    late RankedChannels te;
    expect(matched(() => te = rank('te', after: t)), 3000);
    expect(te.matched.length, 1000);
    expect(names(te.rows), names(rank('te').rows));
    expect(names(te.rows), [for (var i = 0; i < 16; i += 2) 'team-$i']);
    late RankedChannels team1;
    expect(matched(() => team1 = rank('team-1', after: te)), 1000);
    expect(names(team1.rows), names(rank('team-1').rows));
    expect(names(team1.matched), names(rank('team-1').matched));
    // Every team channel with a 1 in its number.
    expect(team1.matched.length, 271);
    // Rows that tie on rank keep the list's order among the narrowed
    // channels, and an archived one still follows the live ones.
    final at = rank('at', after: rank('a'));
    expect(names(at.rows), names(rank('at').rows));
    expect(names(at.rows), [for (var i = 0; i < 16; i += 2) 'atlas-$i']);

    // Anything else is matched against the whole list: text that does not
    // start with the last text (a deletion, a paste), the same text over
    // another list object, and text after a bare "#", which matched every
    // name and listed joined channels only.
    expect(matched(() => rank('t', after: te)), mixed.length);
    expect(matched(() => rank('ops', after: te)), mixed.length);
    final reloaded = [...mixed];
    expect(matched(() => rank('tea', after: te, of: reloaded)), mixed.length);
    final bare = rank('');
    expect(bare.matched.length, 2500);
    expect(matched(() => rank('to', after: bare)), mixed.length);
    expect(names(rank('to', after: bare).rows).first, 'tools-0');
    // So is text that completes half a character the last text ended with:
    // the half was a letter of that text and is none of this one.
    final emoji = [_channel('a-😀', isMember: true)];
    final half = rank('a\uD83D', of: emoji);
    expect(half.matched, isEmpty);
    expect(names(rank('a😀', after: half, of: emoji).rows), ['a-😀']);
  });
}

Channel _channel(
  String name, {
  required bool isMember,
  bool archived = false,
  String visibility = 'open',
  String channelType = 'stream',
}) => Channel(
  id: '$name-id',
  name: name,
  channelType: channelType,
  visibility: visibility,
  description: '',
  memberCount: 3,
  createdBy: 'test',
  createdAt: DateTime(2025),
  isMember: isMember,
  archivedAt: archived ? DateTime(2025) : null,
);
