/// Channel name matching for search.
///
/// Ported from buzz-app `src/features/search/match.ts` (`matchName`), so a
/// query finds the same channels, in the same order, as desktop search.
library;

import 'package:flutter/foundation.dart';

/// How well a name matches typed text, best first. Ranks are whole numbers,
/// so callers can order them and add fractional tie-breaks.
abstract final class MatchRank {
  static const exact = 0;
  static const prefix = 1;

  /// The text starts a later word.
  static const wordStart = 2;
  static const substring = 3;

  /// Each letter continues a run that began at a word start (`tlp` in
  /// `team-launch-planning`).
  static const wordRuns = 4;

  /// The letters appear in order.
  static const inOrder = 5;
}

final _wordChar = RegExp(r'[\p{L}\p{N}]', unicode: true);
final _spaces = RegExp(r'\s+');

bool _isWordChar(String? char) => char != null && _wordChar.hasMatch(char);

List<String> _codePoints(String value) =>
    value.runes.map(String.fromCharCode).toList();

/// Typed text as [matchNeedleRank] reads it. Built once per query, so each
/// name costs its own length to match, however long the text is.
class MatchNeedle {
  /// [text] must already be lowercased.
  MatchNeedle(String text) : this._(text, text.replaceAll(_spaces, ''));

  MatchNeedle._(this.text, this.joined) : letters = _codePoints(joined);

  /// A needle whose [letters] the caller supplies, so a test can count the
  /// reads of them.
  @visibleForTesting
  MatchNeedle.of(this.text, this.letters)
    : joined = text.replaceAll(_spaces, '');

  /// The typed text, lowercased.
  final String text;

  /// [text] without its whitespace: spaces in typed text only separate
  /// words; they need not match.
  final String joined;

  /// The code points of [joined].
  final List<String> letters;
}

/// How many names [matchNeedleRank] has split into code points, so a test can
/// pin that a name which cannot match is not split.
@visibleForTesting
int debugMatchNamesSplit = 0;

/// Returns how well [label] matches [needle] as a [MatchRank], or null for no
/// match. [needle] must already be lowercased.
int? matchRank(String label, String needle) =>
    matchNeedleRank(label, MatchNeedle(needle));

/// [matchRank] for a needle prepared once and matched against many names.
int? matchNeedleRank(String label, MatchNeedle needle) {
  final text = label.toLowerCase();
  // Every rank needs the typed letters in the name, in order. Decided on
  // UTF-16 units, before the name is split into code points and without
  // reading the letters: a name that cannot match allocates nothing more,
  // and a long paste costs each name nothing. Code points in order are
  // units in order, so no match is lost.
  final joined = needle.joined;
  if (joined.length > text.length) return null;
  var held = 0;
  for (var at = 0; held < joined.length && at < text.length; at++) {
    if (text.codeUnitAt(at) == joined.codeUnitAt(held)) held++;
  }
  if (held < joined.length) return null;
  final letters = needle.letters;
  final typed = needle.text;
  if (text == typed) return MatchRank.exact;

  var substring = false;
  for (
    var at = text.indexOf(typed);
    at >= 0;
    at = text.indexOf(typed, at + 1)
  ) {
    if (at == 0) return MatchRank.prefix;
    if (!_isWordChar(text[at - 1])) return MatchRank.wordStart;
    substring = true;
  }
  if (substring) return MatchRank.substring;

  if (letters.isEmpty) return null;
  debugMatchNamesSplit++;
  final chars = _codePoints(text);

  // Letters in order, the loosest rank, this time by code point: units in
  // order can be halves of two different characters. Without them nothing
  // below matches, so a name that misses skips the word-run search.
  var found = 0;
  for (final char in chars) {
    if (found < letters.length && char == letters[found]) found++;
  }
  if (found < letters.length) return null;

  // Can letters[i..] match chars[j..] with every run starting at a word start?
  // `inRun` means the previous letter matched chars[j - 1].
  final memo = <int, bool>{};
  late final bool Function(int, int, bool) wordRuns;
  bool takes(int i, int j, bool inRun) =>
      chars[j] == letters[i] &&
      (inRun || !_isWordChar(j > 0 ? chars[j - 1] : null)) &&
      wordRuns(i + 1, j + 1, true);
  wordRuns = (i, j, inRun) {
    if (i == letters.length) return true;
    if (j == chars.length) return false;
    final key = (i * (chars.length + 1) + j) * 2 + (inRun ? 1 : 0);
    final known = memo[key];
    if (known != null) return known;
    final result = takes(i, j, inRun) || wordRuns(i, j + 1, false);
    memo[key] = result;
    return result;
  };
  if (wordRuns(0, 0, false)) return MatchRank.wordRuns;
  return MatchRank.inOrder;
}
