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
