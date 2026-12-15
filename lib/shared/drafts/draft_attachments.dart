import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../outbox/text_outbox_store.dart';

enum DraftAttachmentKind { image, video, voiceNote, file, gif }

/// Only the opaque leaf is a path component. Neither the picker path nor the
/// application container's absolute path survives an install over this one.
class DraftAttachment {
  const DraftAttachment({
    required this.kind,
    required this.name,
    this.leaf,
    this.reservedLeaf,
    this.id,
    this.temporary,
    this.copyFile,
    this.ownsTemporary = false,
    this.mime,
    this.duration,
    this.waveform = const [],
    this.url,
    this.preview,
  });

  // Keep a future or malformed record removable and round-trip it on edits.
  // Its serialized path can never be used to open a file.
  factory DraftAttachment.unreadable(Object? raw) => _UnreadableAttachment(raw);

  final DraftAttachmentKind kind;
  final String name;
  final String? leaf;
  // A picker source stays readable while its private file is staged. Save
  // the final name immediately. Until the rename, reopen fails closed.
  final String? reservedLeaf;
  // A pick has an identity before it has a private file. Moving the draft,
  // editing its caption and completing the copy all preserve that identity.
  final String? id;

  final XFile? copyFile;

  DraftAttachment copied(String file, XFile copy) => DraftAttachment(
    id: id,
    leaf: file,
    copyFile: copy,
    kind: kind,
    name: name,
    mime: mime,
    duration: duration,
    waveform: waveform,
  );
  // A failed copy can still be sent from this process. Never serialize a
  // picker path. A restart must show the missing item and block partial send.
  final XFile? temporary;
  final bool ownsTemporary;
  final String? mime;
  final Duration? duration;
  final List<double> waveform;
  final String? url;
  final String? preview;

  bool get unreadable => this is _UnreadableAttachment;

  Map<String, dynamic> toJson() => {
    'kind': kind.name,
    if (id != null) 'id': id,
    'name': name,
    if (leaf ?? reservedLeaf case final file?)
      'file': file
    else if (kind != DraftAttachmentKind.gif)
      'unavailable': true,
    if (mime != null) 'mime': mime,
    if (duration != null) 'ms': duration!.inMilliseconds,
    if (waveform.isNotEmpty) 'waveform': waveform,
    if (url != null) 'url': url,
    if (preview != null) 'preview': preview,
  };

  static final _leaf = RegExp(r'^[0-9a-f]{32}(\.[A-Za-z0-9]{1,10})?$');
  static DraftAttachment? fromJson(Object? raw) {
    if (raw is! Map || raw['name'] is! String) return null;
    final kind = DraftAttachmentKind.values
        .where((k) => k.name == raw['kind'])
        .firstOrNull;
    if (kind == null) return null;
    final name = raw['name'] as String;
    if (kind == DraftAttachmentKind.gif) {
      final url = raw['url'];
      final preview = raw['preview'];
      if (url is! String ||
          Uri.tryParse(url)?.scheme != 'https' ||
          preview is! String ||
          Uri.tryParse(preview)?.scheme != 'https') {
        return null;
      }
      return DraftAttachment(
        kind: kind,
        name: name,
        url: url,
        preview: preview,
      );
    }
    final leaf = raw['file'];
    if (leaf == null
        ? raw['unavailable'] != true
        : leaf is! String || !_leaf.hasMatch(leaf)) {
      return null;
    }
    return DraftAttachment(
      kind: kind,
      name: name,
      id: raw['id'] is String ? raw['id'] as String : null,
      leaf: leaf as String?,
      mime: raw['mime'] is String ? raw['mime'] as String : null,
      duration: raw['ms'] is int
          ? Duration(milliseconds: raw['ms'] as int)
          : null,
      waveform: [
        if (raw['waveform'] case final List values)
          for (final value in values.whereType<num>()) value.toDouble(),
      ],
    );
  }
}

class _UnreadableAttachment extends DraftAttachment {
  _UnreadableAttachment(this.raw)
    : super(kind: DraftAttachmentKind.file, name: '');
  final Object? raw;
  @override
  Map<String, dynamic> toJson() => raw is Map<String, dynamic>
      ? raw as Map<String, dynamic>
      : {'unreadable': raw};
}

// XFile on mobile ignores its name argument. Keep the document's name for
// preview and upload without letting that name choose the destination path.
class _DraftFile extends XFile {
  _DraftFile(super.path, this.name, {super.mimeType});
  @override
  final String name;
}

final draftFilesProvider = Provider<DraftFiles>(
  (ref) => DraftFiles(() => ref.read(textOutboxDirectoryProvider.future)),
);

/// The outbox directory already excludes its children from device backups.
/// Files are immutable, with one owner, and never live in the media cache.
class DraftFiles {
  DraftFiles(this._root);
  final Future<Directory?> Function() _root;
  final _sweeps = <String, Future<void>>{};

  Future<Directory?> _directory(String scope) async {
    final root = await _root();
    if (root == null) return null;
    final id = sha256.convert(utf8.encode(scope)).toString();
    return Directory(p.join(root.path, 'drafts', id));
  }

  /// Recover from death between a file operation and the prefs commit.
  /// New writes wait for this one scan of their own account.
  void reconcile(String scope, Set<String> live) {
    _sweeps.putIfAbsent(scope, () async {
      try {
        final dir = await _directory(scope);
        if (dir == null || !await dir.exists()) return;
        await for (final entry in dir.list(followLinks: false)) {
          final leaf = p.basename(entry.path);
          if (entry is File &&
              DraftAttachment._leaf.hasMatch(leaf) &&
              !live.contains(leaf)) {
            await entry.delete();
          }
        }
      } catch (_) {
        // Best effort. Another launch retries leftovers.
      }
    });
  }

  // Only a file returned by retainTemporaryImages belongs to the composer.
  // Rename that copy before exposing its path to any preview or upload.
  Future<XFile> adopt(String scope, XFile retained) async {
    try {
      return await _store(scope, retained, move: true) ?? retained;
    } on FileSystemException {
      // Cross-volume move. The retained file can still be copied in background.
      return retained;
    } on StateError {
      return retained;
    }
  }

  String? adoptedLeaf(XFile source) =>
      source is _DraftFile ? p.basename(source.path) : null;

  String newLeaf(XFile source) {
    final ext = p.extension(source.path);
    final id = const Uuid().v4().replaceAll('-', '');
    return DraftAttachment._leaf.hasMatch('$id$ext') ? '$id$ext' : id;
  }

  Future<XFile?> copy(String scope, XFile source, {String? reservedLeaf}) =>
      _store(scope, source, move: false, reservedLeaf: reservedLeaf);

  Future<XFile?> _store(
    String scope,
    XFile source, {
    required bool move,
    String? reservedLeaf,
  }) async {
    await _sweeps[scope];
    final dir = await _directory(scope);
    if (dir == null) return null;
    if (await source.length() > 100 * 1024 * 1024) {
      throw StateError('Draft attachment too large');
    }
    await dir.create(recursive: true);
    final leaf = reservedLeaf ?? newLeaf(source);
    if (!DraftAttachment._leaf.hasMatch(leaf)) {
      throw StateError('Invalid draft file');
    }
    // A partial file must never be mistaken for a finished pick after a
    // crash. The ordinary orphan sweep can collect an interrupted staging file.
    final staging = reservedLeaf == null ? leaf : newLeaf(source);
    final path = p.join(dir.path, leaf);
    try {
      if (move) {
        await File(source.path).rename(path);
      } else {
        final temporary = p.join(dir.path, staging);
        await source.saveTo(temporary);
        if (staging != leaf) await File(temporary).rename(path);
      }
      return _DraftFile(path, source.name, mimeType: source.mimeType);
    } catch (_) {
      await remove(scope, [staging]);
      rethrow;
    }
  }

  Future<XFile> open(String scope, DraftAttachment item) async {
    if (item.temporary case final source?) return source;
    final dir = await _directory(scope);
    if (dir == null) throw StateError('Draft storage unavailable');
    if (!DraftAttachment._leaf.hasMatch(item.leaf ?? '')) {
      throw StateError('Invalid draft file');
    }
    final path = p.join(dir.path, item.leaf!);
    if (await FileSystemEntity.type(path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw StateError('Draft file unavailable');
    }
    return _DraftFile(path, item.name, mimeType: item.mime);
  }

  Future<void> release(DraftAttachment item) async {
    if (!item.ownsTemporary || item.temporary == null) return;
    try {
      await File(item.temporary!.path).delete();
    } on FileSystemException {
      // The OS may already have reclaimed this temporary capture.
    }
  }

  Future<void> remove(String scope, Iterable<String> leaves) async {
    try {
      final dir = await _directory(scope);
      if (dir == null) return;
      for (final leaf in leaves) {
        if (!DraftAttachment._leaf.hasMatch(leaf)) continue;
        try {
          await File(p.join(dir.path, leaf)).delete();
        } on FileSystemException {
          // Already gone or retried at startup.
        }
      }
    } catch (_) {
      // Storage unavailable. Reconcile on the next launch.
    }
  }
}
