import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:file/file.dart';

// Two compact references per conversation. This initial budget keeps a
// burst under 64 Ki characters. It is a cache tradeoff, not a relay limit.
const maxHighlightChannels = 128;
const maxHighlightLength = 64 * 1024;

/// Each save replaces a complete snapshot. While a write runs only the
/// newest pending value matters, up to the next read or removal.
class _Save {
  _Save(this.raw);
  String raw;
  late final Future<void> done;
}

/// Serialize file access within one account and relay. Switching communities
/// must not wait for an unrelated write or directory scan.
class UnreadFiles {
  UnreadFiles(this.directory);
  final Directory directory;
  final _tails = <String, Future<void>>{};
  final _pending = <String, _Save>{};
  final _sweeps = <Set<String>>{};

  Future<T> _enqueue<T>(String name, Future<T> Function() action) {
    _pending.remove(name);
    final result = (_tails[name] ?? Future<void>.value()).then((_) => action());
    late final Future<void> tail;
    void release() {
      if (identical(_tails[name], tail)) _tails.remove(name);
    }

    tail = result.then<void>(
      (_) => release(),
      onError: (Object _) => release(),
    );
    _tails[name] = tail;
    return result;
  }

  String _name(String key) => sha256.convert(utf8.encode(key)).toString();

  Future<String?> read(String key) {
    final name = _name(key);
    return _enqueue(name, () async {
      final file = directory.childFile(name);
      if (!await file.exists() ||
          await file.length() > 4 * maxHighlightLength) {
        return null;
      }
      return file.readAsString();
    });
  }

  Future<void> write(String key, String raw) {
    final name = _name(key);
    for (final retained in _sweeps) {
      retained.add(name);
    }
    final pending = _pending[name];
    if (pending != null) {
      pending.raw = raw;
      return pending.done;
    }
    final save = _Save(raw);
    save.done = _enqueue(name, () async {
      if (identical(_pending[name], save)) _pending.remove(name);
      await directory.create(recursive: true);
      final temp = directory.childFile('$name.tmp');
      await temp.writeAsString(save.raw);
      await temp.rename(directory.childFile(name).path);
    });
    _pending[name] = save;
    return save.done;
  }

  Future<void> remove(String key) => _remove(_name(key));

  Future<void> _remove(String name) => _enqueue(name, () async {
    for (final leaf in [name, '$name.tmp']) {
      final file = directory.childFile(leaf);
      if (await file.exists()) await file.delete();
    }
  });

  Future<void> removeOrphans(Set<String> keys) async {
    // A write admitted after this sweep began belongs to a newer snapshot.
    // Reserve its name even if it finishes before the scan reaches it.
    final retained = keys.map(_name).toSet();
    _sweeps.add(retained);
    try {
      if (!await directory.exists()) return;
      await for (final file in directory.list(followLinks: false)) {
        if (file is! File) continue;
        final name = file.basename.replaceFirst(RegExp(r'\.tmp$'), '');
        if (retained.add(name)) await _remove(name);
      }
    } finally {
      _sweeps.remove(retained);
    }
  }
}
