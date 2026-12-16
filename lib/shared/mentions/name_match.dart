/// The one rule for matching a typed name to a person or agent name: the
/// portable mention rules, section 3 (buzz-app
/// `src/bundled/mentions/README.md`). Mentions, Space selection, query
/// admission and the recipient pickers all use it, so the same text finds
/// the same people, and `jose` finds `José`. People search adds the section's
/// tier 4, a name's words in any order, by asking for it; mention choosers
/// must not.
///
/// Normalization per code point: Unicode NFKD, the combining accents of the
/// "Combining Diacritical Marks" blocks removed, lowercase, and `ς` as `σ`.
/// Other marks stay, since in many scripts a mark makes a different letter
/// (`राम` is not `रम`, `ジョン` is not `ション`), and letters without a
/// decomposition do not fold (`ø`, `ł`, `æ`, `ß` and `ı` stay themselves).
/// This is deliberately narrower than platform diacritic-insensitive or full
/// case-folding comparisons, which the contract forbids.
library;

import 'package:unorm_dart/unorm_dart.dart' as unorm;

bool _isAccent(int rune) =>
    (rune >= 0x0300 && rune <= 0x036F) ||
    (rune >= 0x1AB0 && rune <= 0x1AFF) ||
    (rune >= 0x1DC0 && rune <= 0x1DFF) ||
    (rune >= 0x20D0 && rune <= 0x20FF) ||
    (rune >= 0xFE20 && rune <= 0xFE2F);

/// Folds one non-ASCII code point.
String _foldPoint(String char) {
  final buffer = StringBuffer();
  for (final rune in unorm.nfkd(char).runes) {
    if (!_isAccent(rune)) buffer.writeCharCode(rune);
  }
  return buffer.toString().toLowerCase().replaceAll('ς', 'σ');
}

/// Folding is the cost of matching, and the same names meet a new query on
/// every keystroke, so folded names stay folded. Long names are not kept.
final _folded = <String, String>{};
const _foldedLimit = 4096;
const _foldedLength = 128;

/// [text] without accents and case, as section 3 says. Keeps the spaces at
/// its ends, which query admission needs.
String foldName(String text) {
  final cached = _folded[text];
  if (cached != null) return cached;
  final buffer = StringBuffer();
  for (final rune in text.runes) {
    if (rune < 0x80) {
      // ASCII has no accents, decompositions or final sigma.
      buffer.writeCharCode(rune >= 0x41 && rune <= 0x5A ? rune + 0x20 : rune);
    } else {
      buffer.write(_foldPoint(String.fromCharCode(rune)));
    }
  }
  final folded = buffer.toString();
  if (text.length <= _foldedLength) {
    if (_folded.length >= _foldedLimit) _folded.clear();
    _folded[text] = folded;
  }
  return folded;
}

/// The form for comparing and ordering names: [foldName], trimmed.
String normalizeName(String text) => foldName(text).trim();

final _wordCharacter = RegExp(r'^[\p{L}\p{M}\p{N}]$', unicode: true);
final _whitespace = RegExp(r'\s', unicode: true);

/// A word is a run of letters, marks and digits; every other code point
/// separates words, so `jane` finds `Mary-Jane` and `brien` finds `O'Brien`.
bool isNameWordCharacter(int rune) {
  if (rune < 0x80) {
    return (rune >= 0x30 && rune <= 0x39) ||
        (rune >= 0x41 && rune <= 0x5A) ||
        (rune >= 0x61 && rune <= 0x7A);
  }
  return _wordCharacter.hasMatch(String.fromCharCode(rune));
}

bool _startsAt(List<int> chars, List<int> needle, int from) {
  if (from + needle.length > chars.length) return false;
  for (var i = 0; i < needle.length; i++) {
    if (chars[from + i] != needle[i]) return false;
  }
  return true;
}

/// Where the words of [chars] start and stop, in turn: the first word is
/// `chars[bounds[0]]` up to `chars[bounds[1]]`, the next starts at
/// `bounds[2]`. One pass, and no word is copied.
List<int> _wordBounds(List<int> chars) {
  final bounds = <int>[];
  var inWord = false;
  for (var at = 0; at < chars.length; at++) {
    final word = isNameWordCharacter(chars[at]);
    if (word != inWord) bounds.add(at);
    inWord = word;
  }
  if (inWord) bounds.add(chars.length);
  return bounds;
}

/// The first index at or after [from] where [chars] is, or with [word] off
/// is not, a word character; the length of [chars] when there is none.
int _next(List<int> chars, int from, {required bool word}) {
  var at = from;
  while (at < chars.length && isNameWordCharacter(chars[at]) != word) {
    at++;
  }
  return at;
}

/// Section 3 tier 4, for people search: [needle] splits into words as the
/// name does, each of its words but the last equals a different word of
/// [chars], and the last starts another. Ported from buzz-app
/// `src/features/search/person-match.ts` (`wordsInAnyOrder`).
///
/// One pass over the name finds its words. The query's words are then read
/// one at a time, each looking once at the name's free words, and the first
/// that finds none ends the match: a long query costs a name it does not
/// match no more than its first words.
bool _wordsInAnyOrder(List<int> chars, List<int> needle) {
  final words = _wordBounds(chars);
  // Two query words need two name words.
  if (words.length < 4) return false;
  final taken = List.filled(words.length ~/ 2, false);
  // Takes the first free name word that equals the query word from [from] to
  // [stop], or with [whole] off starts with it. Equal name words are alike,
  // so which copy is taken cannot matter.
  bool take(int from, int stop, {required bool whole}) {
    final length = stop - from;
    for (var word = 0; word < taken.length; word++) {
      if (taken[word]) continue;
      final start = words[word * 2];
      final size = words[word * 2 + 1] - start;
      if (whole ? size != length : size < length) continue;
      var same = true;
      for (var i = 0; same && i < length; i++) {
        same = chars[start + i] == needle[from + i];
      }
      if (!same) continue;
      return taken[word] = true;
    }
    return false;
  }

  var from = _next(needle, 0, word: true);
  for (var first = true; from < needle.length; first = false) {
    final stop = _next(needle, from, word: false);
    final next = _next(needle, stop, word: true);
    final last = next == needle.length;
    // One word is tiers 0 to 3, not this rule.
    if (first && last) return false;
    if (!take(from, stop, whole: !last)) return false;
    if (last) return true;
    from = next;
  }
  return false;
}

/// Whether a query's [needle] holds whitespace, which decides how it matches
/// past the start of a name. Reads the needle up to its first whitespace: a
/// caller matching many names against one query asks once, and passes the
/// answer to [foldedNameMatchTier] as `spaced`.
bool nameNeedleIsSpaced(List<int> needle) =>
    needle.any((rune) => _whitespace.hasMatch(String.fromCharCode(rune)));

/// Section 3 tier of [name] for a query whose [normalizeName] runes are
/// [needle], or null for no match. An empty query matches at tier 0.
///
/// [anyOrder] adds tier 4 for a query of several words, the name's words in
/// any order. It is for people search only: the mention rules forbid it in
/// mention choosers, which keep a multi-word query open only while it starts
/// a known name.
///
/// [spaced] is [nameNeedleIsSpaced] of [needle], for a caller that has
/// already asked. Without it the needle is read here, once for this name.
/// Given it, a name costs its own length whatever the needle's: a needle
/// longer than the name is never read.
int? foldedNameMatchTier(
  String name,
  List<int> needle, {
  bool anyOrder = false,
  bool? spaced,
}) {
  if (needle.isEmpty) return 0;
  final chars = normalizeName(name).runes.toList();
  if (chars.length == needle.length && _startsAt(chars, needle, 0)) return 0;
  if (chars.length > needle.length && _startsAt(chars, needle, 0)) return 1;
  // Text longer than the name can match only as the name's words in any
  // order, with more between them than the name has.
  final longer = needle.length > chars.length;
  if (longer && !anyOrder) return null;
  // A later word: the match starts where a word starts, and is that whole
  // word (tier 2) when it also ends where the word ends. A query with a
  // space matches only from the start of the name, or, for people search,
  // in any order.
  if (spaced ?? nameNeedleIsSpaced(needle)) {
    return anyOrder && _wordsInAnyOrder(chars, needle) ? 4 : null;
  }
  if (longer) return null;
  var prefix = false;
  for (var from = 1; from < chars.length; from++) {
    if (!isNameWordCharacter(chars[from]) ||
        isNameWordCharacter(chars[from - 1]) ||
        !_startsAt(chars, needle, from)) {
      continue;
    }
    final stop = from + needle.length;
    if (stop >= chars.length || !isNameWordCharacter(chars[stop])) return 2;
    prefix = true;
  }
  return prefix ? 3 : null;
}

/// Section 3 tier of [name] for [query], or null for no match. [anyOrder] is
/// as for [foldedNameMatchTier].
int? nameMatchTier(String name, String query, {bool anyOrder = false}) =>
    foldedNameMatchTier(
      name,
      normalizeName(query).runes.toList(),
      anyOrder: anyOrder,
    );

/// Whether [name] is longer than the normalized query [needle] and continues
/// it with a new word, as `Jose Luis` and `Jose-Luis` continue `jose` but
/// `Josefa` does not. Such a name keeps Space from selecting a shorter exact
/// name (section 5).
bool nameContinues(String name, String needle) {
  if (needle.isEmpty) return false;
  final whole = normalizeName(name).runes.toList();
  final query = needle.runes.toList();
  return whole.length > query.length &&
      _startsAt(whole, query, 0) &&
      !isNameWordCharacter(whole[query.length]);
}
