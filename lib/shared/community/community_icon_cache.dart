import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../theme/theme_provider.dart';

// v1 allowed unbounded rasters, v2 arbitrary SVG resources and v3 emoji SVG.
// Rebuild this derived cache through the validated artwork pipeline.
const _storageKey = 'buzz.community-icons.v4';
const _maximumEntries = 32;
const _maximumStoredCharacters = 3 * 1024 * 1024;

/// Last downloaded public icon artwork as PNG bytes, keyed by the relay
/// information URL. It intentionally survives active-community changes and
/// app restarts.
final communityIconCacheProvider =
    NotifierProvider<CommunityIconCache, Map<String, Uint8List>>(
      CommunityIconCache.new,
    );

/// A bounded, best-effort local cache; it never stores community credentials.
class CommunityIconCache extends Notifier<Map<String, Uint8List>> {
  SharedPreferences? _prefs;
  Future<void> _writes = Future.value();

  @override
  Map<String, Uint8List> build() {
    try {
      _prefs = ref.read(savedPrefsProvider);
      final raw = _prefs?.getString(_storageKey);
      if (raw == null || raw.length > _maximumStoredCharacters) return {};
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return {};
      return _bounded({
        for (final entry in decoded.entries)
          if (entry.value case final String png) entry.key: base64Decode(png),
      });
    } catch (_) {
      // Artwork caching is optional when preferences are unavailable/corrupt.
      return {};
    }
  }

  /// Stores complete artwork, or clears an explicitly removed relay icon.
  Future<void> remember(String relay, Uint8List? artwork) {
    final saved = state[relay];
    if (saved == artwork ||
        (saved != null && artwork != null && listEquals(saved, artwork))) {
      return _writes;
    }
    final next = {...state}..remove(relay);
    if (artwork != null) next[relay] = artwork;
    state = _bounded(next);
    final encoded = _encode(state);
    _writes = _writes.then((_) async {
      try {
        await _prefs?.setString(_storageKey, encoded);
      } catch (_) {
        // Retain the in-memory copy even if persistence is unavailable.
      }
    });
    return _writes;
  }

  Map<String, Uint8List> _bounded(Map<String, Uint8List> entries) {
    var size = _encode(entries).length;
    while (entries.length > _maximumEntries ||
        size > _maximumStoredCharacters) {
      entries.remove(entries.keys.first);
      size = _encode(entries).length;
    }
    return Map.unmodifiable(entries);
  }

  static String _encode(Map<String, Uint8List> entries) => jsonEncode({
    for (final entry in entries.entries) entry.key: base64Encode(entry.value),
  });
}
