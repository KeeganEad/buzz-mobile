part of 'me_page.dart';

/// Starts a Solo chat whose first message is a forward, for the Forward
/// sheet's New Solo chat destination.
///
/// [channelId] stays the same across attempts, so a retry finishes the chat
/// the first try began and never makes a second one. A retry resends the
/// message the first try froze; asking for a different message is refused
/// rather than silently sending the old one.
///
/// The chat is named from [title], the forwarder's note, or "Forwarded
/// message" without one: the quoted copy is never the name.
Future<Channel> startSoloChatFromForward(
  WidgetRef ref, {
  required String channelId,
  required String assistant,
  required String title,
  required String content,
  required List<List<String>> tags,
}) {
  final sync = ref.read(meSyncProvider);
  final pending = MeChatCreation.pending(sync);
  if (pending != null && pending.id != channelId) {
    throw StateError(
      'Finish or discard your unfinished Solo chat before starting another.',
    );
  }
  final frozen = pending?.initialMessage;
  if (frozen != null) {
    final frozenTags = [
      for (final tag in frozen.tags)
        if (tag.isNotEmpty &&
            tag[0] != 'h' &&
            tag[0] != 'p' &&
            !ClientStamp.isStampTag(tag))
          tag,
    ];
    final same =
        frozen.content == content &&
        frozenTags.length == tags.length &&
        Iterable<int>.generate(
          tags.length,
        ).every((i) => listEquals(frozenTags[i], tags[i]));
    if (!same) {
      throw StateError(
        'The first try is still saved. Send it again as it was, or discard '
        'the unfinished chat in Solo.',
      );
    }
  }
  if (utf8.encode(content).length > 8192 ||
      utf8.encode(jsonEncode(tags)).length > 16384) {
    throw StateError(
      'This forward is too long for a new Solo chat. Shorten your note or '
      'forward it to an existing chat.',
    );
  }
  return _createMeChat(
    ref,
    sync,
    channelId,
    pending?.name ??
        startingMeChatTitle(title.trim().isEmpty ? 'Forwarded message' : title),
    assistant,
    null,
    initialContent: content,
    initialMediaTags: tags,
  );
}
