/// Resolve NIP-10 markers using relay ingest validity and ordering rules.
///
/// The last valid 64-character ASCII-hex marker wins. IDs are lowercased for
/// client lookup. Root-only events remain top-level; a reply without a valid
/// root uses its parent as root.
///
/// Timeline and thread-summary code reads this many times per event, so the
/// result is kept per tag list. Event tags are never changed after an event is
/// built.
({String? parentId, String? rootId}) parseThreadReference(
  List<List<String>> tags,
) {
  // Most events carry no marker at all. Seeing that takes less than looking
  // the tag list up, so only events that have one are kept.
  for (final tag in tags) {
    if (tag.length >= 4 && tag[0] == 'e') {
      return _threadReferences[tags] ??= _parseThreadReference(tags);
    }
  }
  return const (parentId: null, rootId: null);
}

final _threadReferences = Expando<({String? parentId, String? rootId})>();

({String? parentId, String? rootId}) _parseThreadReference(
  List<List<String>> tags,
) {
  String? parentId;
  String? rootId;
  for (final tag in tags) {
    if (tag.length < 4 || tag[0] != 'e') continue;
    final id = tag[1];
    if (!_isEventId(id)) continue;
    if (tag[3] == 'reply') parentId = id.toLowerCase();
    if (tag[3] == 'root') rootId = id.toLowerCase();
  }
  if (parentId == null) return (parentId: null, rootId: null);
  return (parentId: parentId, rootId: rootId ?? parentId);
}

/// Whether [id] is 64 ASCII hex digits in either case. A catch-up parses the
/// markers of every reply it reads, and a pattern match on each costs several
/// times this loop.
bool _isEventId(String id) {
  if (id.length != 64) return false;
  for (var i = 0; i < 64; i++) {
    final unit = id.codeUnitAt(i);
    final isDigit = unit >= 0x30 && unit <= 0x39; // 0-9
    final isUpper = unit >= 0x41 && unit <= 0x46; // A-F
    final isLower = unit >= 0x61 && unit <= 0x66; // a-f
    if (!isDigit && !isUpper && !isLower) return false;
  }
  return true;
}

/// Broadcast replies surface at the channel top level — desktop's
/// `isBroadcastReply`.
bool isBroadcastReply(List<List<String>> tags) {
  return tags.any(
    (tag) => tag.length >= 2 && tag[0] == 'broadcast' && tag[1] == '1',
  );
}
