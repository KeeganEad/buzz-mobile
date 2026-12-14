/// The wire format of a forwarded message, byte-compatible with Buzz desktop.
///
/// A forward is one kind 9 event per destination. Its content is the
/// forwarder's note followed by a plain quoted copy of the source, so a client
/// that doesn't know about forwards shows ordinary text. A single
/// `["buzz:forward", "1", <snapshot JSON>]` tag carries the same copy as data;
/// a reader trusts the tag only when the content ends with exactly the quote
/// built from it, so [forwardQuote] must match desktop character for character.
///
/// This library is pure Dart with no widgets or providers, so an iOS share
/// extension's separate Flutter engine can use it too.
library;

import 'dart:convert';

import '../custom_emoji/custom_emoji.dart';
import '../mentions/mention_bindings.dart';

/// Name of the tag that carries the snapshot.
const forwardTagName = 'buzz:forward';

/// Largest forward tag value, in UTF-16 units.
const forwardMaxTagValueLength = 32768;

/// Largest signed forward event, in bytes, as desktop's outbox bounds it.
const forwardMaxEventBytes = 32 * 1024;

/// Allowance for the id, pubkey, signature and stamp tags desktop adds on top
/// of the content and tags it measures.
const forwardEventOverheadBytes = 160;

/// Longest note, in characters, as desktop's note field allows.
const forwardMaxNoteLength = 4096;

/// A reason a message cannot be forwarded, phrased for the person forwarding.
class ForwardProblem implements Exception {
  const ForwardProblem(this.message);

  final String message;

  @override
  String toString() => message;
}

/// How the forwarded copy names someone the message mentioned, for display
/// only. It never addresses anyone.
class ForwardMentionLabel {
  const ForwardMentionLabel({
    required this.id,
    required this.names,
    this.handle,
  });

  /// Lowercase 64-hex public key.
  final String id;

  /// The names the body shows for [id], without a key qualifier.
  final List<String> names;

  /// A verified handle that outranks a namesake, carried through re-forwards.
  final String? handle;

  Map<String, Object?> toJson() => {
    'id': id,
    'names': names,
    if (handle != null) 'handle': handle,
  };

  @override
  bool operator ==(Object other) =>
      other is ForwardMentionLabel &&
      other.id == id &&
      other.handle == handle &&
      _listEquals(other.names, names);

  @override
  int get hashCode => Object.hash(id, handle, Object.hashAll(names));
}

/// A frozen copy of the message being forwarded.
///
/// Authorship is display attribution supplied by the forwarder, not proof.
class ForwardSnapshot {
  const ForwardSnapshot({
    required this.id,
    required this.channelId,
    required this.authorId,
    required this.authorName,
    required this.createdAt,
    required this.content,
    this.workflow = false,
    this.attachmentUrls,
    this.mentionLabels,
    this.emoji,
  });

  /// Source event id.
  final String id;

  /// Source channel id.
  final String channelId;

  /// Source author's public key.
  final String authorId;

  /// Author's name as the forwarder saw it, at most 500 characters.
  final String authorName;

  /// Source `created_at`, in seconds.
  final int createdAt;

  /// The source's current raw Markdown, edits included.
  final String content;

  /// Whether a workflow owned by [authorId] sent the source.
  final bool workflow;

  final List<String>? attachmentUrls;
  final List<ForwardMentionLabel>? mentionLabels;
  final List<CustomEmoji>? emoji;

  /// Keys appear in the order desktop writes them.
  Map<String, Object?> toJson() => {
    'id': id,
    'channelId': channelId,
    'authorId': authorId,
    'authorName': authorName,
    'createdAt': createdAt,
    'content': content,
    'attachmentUrls': ?attachmentUrls,
    if (workflow) 'workflow': true,
    if (mentionLabels != null)
      'mentionLabels': [for (final label in mentionLabels!) label.toJson()],
    if (emoji != null)
      'emoji': [
        for (final e in emoji!) {'shortcode': e.shortcode, 'url': e.url},
      ],
  };

  /// The `["buzz:forward", "1", json]` tag.
  List<String> get tag => [forwardTagName, '1', jsonEncode(toJson())];

  /// The quoted copy that ends the event content.
  String get quote {
    final author = workflow ? 'Workflow · owned by $authorName' : authorName;
    final lines = content.split('\n').map((line) => '> $line').join('\n');
    return 'Forwarded message from ${forwardLiteral(author)} · '
        '${_iso(createdAt)}\n\n$lines';
  }

  /// The event content for [note], already escaped or written as Markdown.
  /// An empty note leaves just the quote.
  String body(String note) =>
      [note.trim(), quote].where((p) => p.isNotEmpty).join('\n\n');

  @override
  bool operator ==(Object other) =>
      other is ForwardSnapshot &&
      jsonEncode(other.toJson()) == jsonEncode(toJson());

  @override
  int get hashCode => jsonEncode(toJson()).hashCode;
}

String _iso(int seconds) => DateTime.fromMillisecondsSinceEpoch(
  seconds * 1000,
  isUtc: true,
).toIso8601String();

final _literalChars = RegExp(r'[\\`*_{}\[\]<>()#+\-.!|~]');

/// [text] with every Markdown punctuation character backslash-escaped, so it
/// reads as typed.
String forwardLiteral(String text) =>
    text.replaceAllMapped(_literalChars, (match) => '\\${match[0]}');

/// What a received forward holds.
typedef ReadForward = ({ForwardSnapshot snapshot, String note});

final _hex = RegExp(r'^[0-9a-f]{64}$');
final _handle = RegExp(r'^[a-z0-9._-]{1,64}$');
final _shortcode = RegExp(r'^[a-z0-9_-]{1,64}$', caseSensitive: false);
final _emojiUrl = RegExp(r'^(https?://|/media/)');

/// Reads the forward on a kind 9 event, or null when [tags] and [content]
/// don't make one: the tag must be single, well formed and valid, and the
/// content must end with the quote it implies.
ReadForward? readForward(List<List<String>> tags, String content) {
  final forwards = tags.where((t) => t.isNotEmpty && t[0] == forwardTagName);
  if (forwards.length != 1) return null;
  final tag = forwards.single;
  if (tag.length != 3 ||
      tag[1] != '1' ||
      tag[2].isEmpty ||
      tag[2].length > forwardMaxTagValueLength) {
    return null;
  }
  final Object? value;
  try {
    value = jsonDecode(tag[2]);
  } on FormatException {
    return null;
  }
  if (value is! Map) return null;
  final snapshot = _parseSnapshot(value);
  if (snapshot == null) return null;
  final quote = snapshot.quote;
  if (content == quote) return (snapshot: snapshot, note: '');
  if (content.endsWith('\n\n$quote')) {
    return (
      snapshot: snapshot,
      note: content.substring(0, content.length - quote.length - 2),
    );
  }
  return null;
}

ForwardSnapshot? _parseSnapshot(Map value) {
  final id = value['id'];
  final authorId = value['authorId'];
  final channelId = value['channelId'];
  final authorName = value['authorName'];
  final content = value['content'];
  final createdAt = value['createdAt'];
  final workflow = value['workflow'];
  if (id is! String ||
      !_hex.hasMatch(id) ||
      authorId is! String ||
      !_hex.hasMatch(authorId) ||
      channelId is! String ||
      channelId.isEmpty ||
      channelId.length > 256 ||
      authorName is! String ||
      authorName.trim().isEmpty ||
      authorName.length > 500 ||
      content is! String ||
      createdAt is! int ||
      createdAt < 0 ||
      createdAt > 8640000000000 ||
      (workflow != null && workflow is! bool)) {
    return null;
  }

  List<ForwardMentionLabel>? labels;
  final rawLabels = value['mentionLabels'];
  if (rawLabels != null) {
    if (rawLabels is! List || rawLabels.length > 256) return null;
    labels = [];
    for (final item in rawLabels) {
      if (item is! Map) return null;
      final labelId = item['id'];
      final names = item['names'];
      final handle = item['handle'];
      if (labelId is! String ||
          !_hex.hasMatch(labelId) ||
          (handle != null &&
              (handle is! String || !_handle.hasMatch(handle))) ||
          names is! List ||
          names.length > 16 ||
          !names.every(
            (n) =>
                n is String &&
                n.length <= 500 &&
                !n.contains(RegExp(r'[\r\n]')),
          )) {
        return null;
      }
      labels.add(
        ForwardMentionLabel(
          id: labelId,
          names: [for (final n in names) n as String],
          // A copy's names are the ones that bound it; it can't claim
          // verification beyond the handle it carries.
          handle: handle as String?,
        ),
      );
    }
  }

  List<CustomEmoji>? emoji;
  final rawEmoji = value['emoji'];
  if (rawEmoji != null) {
    if (rawEmoji is! List || rawEmoji.length > 256) return null;
    emoji = [];
    for (final item in rawEmoji) {
      if (item is! Map) return null;
      final shortcode = item['shortcode'];
      final url = item['url'];
      if (shortcode is! String ||
          !_shortcode.hasMatch(shortcode) ||
          url is! String ||
          url.length > 4096 ||
          !_emojiUrl.hasMatch(url)) {
        return null;
      }
      emoji.add(CustomEmoji(shortcode: shortcode, url: url));
    }
  }

  List<String>? urls;
  final rawUrls = value['attachmentUrls'];
  if (rawUrls != null) {
    if (rawUrls is! List ||
        rawUrls.length > 256 ||
        !rawUrls.every((u) => u is String && u.length <= 4096)) {
      return null;
    }
    urls = [for (final u in rawUrls) u as String];
  }

  return ForwardSnapshot(
    id: id,
    channelId: channelId,
    authorId: authorId,
    authorName: authorName,
    createdAt: createdAt,
    content: content,
    workflow: workflow == true,
    attachmentUrls: urls,
    mentionLabels: labels,
    emoji: emoji,
  );
}

/// What a forward of one message sends besides the forwarder's note.
class ForwardPayload {
  const ForwardPayload({required this.snapshot, required this.tags});

  final ForwardSnapshot snapshot;

  /// The `buzz:forward` tag, then the copied `imeta` tags, then one `emoji`
  /// tag per snapshot emoji.
  final List<List<String>> tags;
}

/// Why [payload] with [content] is too big for one event, or null.
String? forwardSizeProblem(ForwardPayload payload, String content) {
  final bytes = utf8
      .encode(jsonEncode({'content': content, 'tags': payload.tags}))
      .length;
  return bytes + forwardEventOverheadBytes > forwardMaxEventBytes ||
          payload.tags.first[2].length > forwardMaxTagValueLength
      ? 'This message is too long to forward. Copy its link instead.'
      : null;
}

/// Freezes a message for forwarding.
///
/// [tags] are the tags of the event that holds the message's current
/// attachments and emoji: the latest edit, or the message itself.
/// [mentionNames] maps the keys the message tags to the name the forwarder
/// sees for each. A forward of a forward flattens to the original's snapshot,
/// so the new copy names the original author.
///
/// Throws [ForwardProblem] when the message can't be forwarded as is.
/// [workflow] says [authorPubkey] owns a workflow that sent the message (see
/// [workflowOwner]).
ForwardPayload snapshotForForward({
  required String id,
  required String channelId,
  required String authorPubkey,
  required String authorName,
  required int createdAt,
  required String content,
  required List<List<String>> tags,
  Map<String, String> mentionNames = const {},
  bool workflow = false,
}) {
  final imeta = <List<String>>[];
  final imetaUrls = <String>[];
  for (final tag in tags) {
    if (tag.isEmpty || tag[0] != 'imeta') continue;
    final url = _imetaUrl(tag);
    if (url == null) continue;
    imeta.add(tag);
    imetaUrls.add(url);
  }

  final forwarded = readForward(tags, content);
  final ForwardSnapshot snapshot;
  final List<List<String>> copiedImeta;
  if (forwarded != null) {
    final original = forwarded.snapshot;
    final urls = original.attachmentUrls ?? const <String>[];
    final emoji = original.emoji ?? const <CustomEmoji>[];
    copiedImeta = [
      for (var i = 0; i < imeta.length; i++)
        if (urls.contains(imetaUrls[i]) ||
            emoji.any((e) => e.url == imetaUrls[i]))
          imeta[i],
    ];
    snapshot = ForwardSnapshot(
      id: original.id,
      channelId: original.channelId,
      authorId: original.authorId,
      authorName: original.authorName,
      createdAt: original.createdAt,
      content: original.content,
      workflow: original.workflow,
      attachmentUrls: original.attachmentUrls,
      mentionLabels: displayedMentionLabels(
        original.content,
        {
          for (final label
              in original.mentionLabels ?? const <ForwardMentionLabel>[])
            label.id: label.names,
        },
        handles: {
          for (final label
              in original.mentionLabels ?? const <ForwardMentionLabel>[])
            if (label.handle != null) label.id: label.handle!,
        },
      ),
      emoji: original.emoji,
    );
  } else {
    final emoji = customEmojiFromTags(tags);
    _requireForwardableMedia(content, imetaUrls);
    for (final e in emoji) {
      if (!_shortcode.hasMatch(e.shortcode) ||
          e.url.length > 4096 ||
          !_emojiUrl.hasMatch(e.url)) {
        throw const ForwardProblem(
          'This message uses an emoji that can’t be forwarded. '
          'Copy its link instead.',
        );
      }
    }
    copiedImeta = imeta;
    snapshot = ForwardSnapshot(
      id: id,
      channelId: channelId,
      authorId: authorPubkey,
      authorName: authorName.length > 500
          ? authorName.substring(0, 500)
          : authorName,
      createdAt: createdAt,
      content: content,
      workflow: workflow,
      attachmentUrls: _attachmentUrls(content, imetaUrls),
      mentionLabels: displayedMentionLabels(content, {
        for (final entry in mentionNames.entries) entry.key: [entry.value],
      }),
      emoji: emoji,
    );
  }

  final payload = ForwardPayload(
    snapshot: snapshot,
    tags: [
      snapshot.tag,
      ...copiedImeta,
      for (final e in snapshot.emoji ?? const <CustomEmoji>[])
        ['emoji', e.shortcode, e.url],
    ],
  );
  final problem = forwardSizeProblem(payload, snapshot.body(''));
  if (problem != null) throw ForwardProblem(problem);
  return payload;
}

/// The kind 9 event a forward sends: its [content] and every tag but the
/// destination's `h`, `p` and `e`.
typedef ForwardEvent = ({String content, List<List<String>> tags});

/// Builds the event for [payload] and the forwarder's [note].
///
/// [note] is what the composer wrote and [noteTags] the tags it produced for
/// it: `mention` references for people outside the destination and `emoji`
/// for custom emoji. A note with mentions is written as Markdown so they
/// render; a plain note is escaped so it reads as typed, as desktop does.
/// Throws [ForwardProblem] when the note makes the event too big.
ForwardEvent composeForward(
  ForwardPayload payload,
  String note, {
  List<List<String>> noteTags = const [],
  bool hasMentions = false,
}) {
  final trimmed = note.trim();
  if (trimmed.length > forwardMaxNoteLength) {
    throw const ForwardProblem(
      'This note is too long. Shorten your note and try again.',
    );
  }
  final emoji = {
    for (final e in payload.snapshot.emoji ?? const <CustomEmoji>[])
      e.shortcode,
  };
  final tags = [
    ...payload.tags,
    for (final tag in noteTags)
      if (tag.isNotEmpty &&
          tag[0] != 'imeta' &&
          tag[0] != forwardTagName &&
          !(tag[0] == 'emoji' && tag.length > 1 && emoji.contains(tag[1])))
        tag,
  ];
  final content = payload.snapshot.body(
    hasMentions ? trimmed : forwardLiteral(trimmed),
  );
  final problem = forwardSizeProblem(
    ForwardPayload(snapshot: payload.snapshot, tags: tags),
    content,
  );
  if (problem != null) {
    throw const ForwardProblem(
      'This forward is too long. Shorten your note and try again.',
    );
  }
  return (content: content, tags: tags);
}

String? _imetaUrl(List<String> tag) {
  for (final part in tag.skip(1)) {
    if (part.startsWith('url ') && part.length > 4) return part.substring(4);
  }
  return null;
}

final _embed = RegExp(r'!?\[[^\]]*\]\((https?://[^)\s]+)\)');
final _localMedia = RegExp(r'^(?:https?://[^/]+)?(/media/[0-9a-f]{64})');

/// The URLs of what the message shows as attachments: its `imeta` entries and
/// its Markdown images.
List<String> _attachmentUrls(String content, List<String> imetaUrls) {
  final urls = <String>[...imetaUrls];
  for (final match in _embed.allMatches(content)) {
    if (!match[0]!.startsWith('!')) continue;
    final url = match.group(1)!;
    if (!urls.contains(url)) urls.add(url);
  }
  return urls;
}

/// Refuses a Markdown link to the relay's own media that no `imeta` admits:
/// the copy could not show it, and the destination can't read the upload.
void _requireForwardableMedia(String content, List<String> imetaUrls) {
  final admitted = {
    for (final url in imetaUrls) _localMedia.firstMatch(url)?.group(1),
  };
  for (final match in _embed.allMatches(content)) {
    final local = _localMedia.firstMatch(match.group(1)!)?.group(1);
    if (local != null && !admitted.contains(local)) {
      throw const ForwardProblem(
        'This message contains an attachment that can’t be forwarded. '
        'Copy its link instead.',
      );
    }
  }
}

/// Names the body actually shows, never implicit recipients.
///
/// [names] maps a key to every name the key may be shown under. A name is
/// kept only where it renders in the body: not in code, a link, a comment or a
/// bare URL, and not when two keys share the name. [handles] ride along when
/// one of the kept names matches them.
List<ForwardMentionLabel> displayedMentionLabels(
  String content,
  Map<String, List<String>> names, {
  Map<String, String> handles = const {},
}) {
  if (names.isEmpty) return const [];
  final byLabel = <String, Set<String>>{};
  void bind(String label, String key) =>
      (byLabel[foldMentionLabel(label)] ??= {}).add(key);
  for (final entry in names.entries) {
    for (final name in entry.value) {
      if (name.isEmpty) continue;
      bind(name, entry.key);
      final first = name.split(RegExp(r'\s+')).first;
      if (first.isNotEmpty) bind(first, entry.key);
    }
  }
  final rendered = _maskUnrendered(content);
  // A key-qualified label names exactly its key, even beside a namesake.
  final qualified = RegExp(r'@([^@\r\n]+?) \(([0-9a-f]{64})\)');
  final labels = <String>{
    ...{
      for (final entry in names.entries)
        for (final name in entry.value) ...[
          name,
          name.split(RegExp(r'\s+')).first,
        ],
    }.where((label) => label.isNotEmpty),
  };
  for (final match in qualified.allMatches(rendered)) {
    final key = match.group(2)!;
    if (!names.containsKey(key)) continue;
    final label = '${match.group(1)} (${match.group(2)})';
    byLabel[foldMentionLabel(label)] = {key};
    labels.add(label);
  }

  final shown = <String, List<String>>{};
  for (final occurrence in mentionOccurrences(rendered, labels)) {
    final keys = byLabel[foldMentionLabel(occurrence.label)];
    if (keys == null) continue;
    final text = content
        .substring(occurrence.start + 1, occurrence.end)
        .replaceFirst(RegExp(r' \([0-9a-fA-F]{64}\)$'), '');
    // A verified handle outranks a namesake it shares the name with.
    final key = keys.length == 1
        ? keys.single
        : keys
              .where((k) => handles[k]?.toLowerCase() == text.toLowerCase())
              .singleOrNull;
    if (key == null) continue;
    final list = shown[key] ??= [];
    if (!list.contains(text)) list.add(text);
  }
  return [
    for (final entry in shown.entries)
      ForwardMentionLabel(
        id: entry.key,
        names: entry.value.take(16).toList(),
        handle:
            handles[entry.key] != null &&
                entry.value.any(
                  (n) => n.toLowerCase() == handles[entry.key]!.toLowerCase(),
                )
            ? handles[entry.key]
            : null,
      ),
  ];
}

/// [content] with everything Markdown doesn't render as prose blanked to
/// spaces: code, comments, link destinations and labels, bare URLs.
String _maskUnrendered(String content) {
  var text = content;
  String blank(Match m) => m[0]!.replaceAll(RegExp(r'[^\n]'), ' ');
  // Fenced code runs to its closing fence, or to the end when unclosed.
  final fenced = StringBuffer();
  String? fence;
  for (final line in text.split('\n')) {
    final marker = RegExp(r'^\s{0,3}(`{3,}|~{3,})').firstMatch(line)?.group(1);
    final inside = fence != null;
    if (marker != null && !inside) {
      fence = marker;
    } else if (inside &&
        marker != null &&
        marker[0] == fence[0] &&
        marker.length >= fence.length) {
      fence = null;
    }
    fenced
      ..write(inside || marker != null ? ' ' * line.length : line)
      ..write('\n');
  }
  text = fenced.toString().substring(0, fenced.length - 1);
  for (final pattern in [
    RegExp(r'<!--[\s\S]*?-->'),
    RegExp(r'(`+)[\s\S]*?\1'),
    RegExp(r'^ {0,3}\[[^\]\n]+\]:.*$', multiLine: true),
    RegExp(r'!?\[[^\]\n]*\]\([^)\n]*\)'),
    RegExp(r'!?\[[^\]\n]*\]\[[^\]\n]*\]'),
    RegExp(r'<?https?://[^\s<>]+>?'),
  ]) {
    text = text.replaceAllMapped(pattern, blank);
  }
  return text;
}

bool _listEquals(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// The owner of the workflow that sent a message with [tags], or null when a
/// person sent it. A workflow message is signed by the relay and names its
/// owner with `["p", <owner>, "", "owner"]` beside `["buzz:workflow", "true"]`;
/// a forward attributes it to that owner, as desktop does.
String? workflowOwner(List<List<String>> tags) {
  final workflow = tags.any(
    (tag) => tag.length == 2 && tag[0] == 'buzz:workflow' && tag[1] == 'true',
  );
  if (!workflow) return null;
  for (final tag in tags) {
    if (tag.length >= 4 &&
        tag[0] == 'p' &&
        tag[3] == 'owner' &&
        _hex.hasMatch(tag[1].toLowerCase())) {
      return tag[1].toLowerCase();
    }
  }
  return null;
}
