import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../relay/relay_provider.dart' show RelayConfig;
import '../theme/community_theme_preference.dart';
import '../theme/theme_provider.dart';

const _keyPrefix = 'buzz.channel-list.v1';

/// The viewer's group ids live in their own store, keyed by the same scope as
/// the list: a group change then rewrites a few ids, never the whole list, and
/// a list from another scope is never saved by a group install.
const _groupsKeyPrefix = 'buzz.channel-groups.v1';
const _version = 1;

/// Snapshots beyond these bounds are not stored; the list loads from the relay.
const maxChannelListSnapshotChannels = 2000;
const maxChannelListSnapshotBytes = 2 * 1024 * 1024;

/// A disposable, relay-derived channel list for one relay and identity.
class ChannelListSnapshot {
  const ChannelListSnapshot({
    required this.channels,
    required this.hiddenDmIds,
    this.verifiedHuddleIds = const {},
  });

  /// Member channel JSON in the shape of `Channel.toJson`.
  final List<Map<String, dynamic>> channels;
  final Set<String> hiddenDmIds;
  final Set<String> verifiedHuddleIds;
}

/// Permission to write one scope's snapshot, captured before a network fetch.
///
/// [ChannelListSnapshotStorage.remove] retires every token captured before
/// it, so a fetch in flight during removal cannot recreate the snapshot.
class ChannelListSnapshotToken {
  const ChannelListSnapshotToken._(this._key, this._epoch);

  final String _key;
  final int _epoch;
}

/// Stores the last authoritative channel list per relay and identity.
///
/// The data is a cache derived from relay events: unreadable, unsupported or
/// oversized data is discarded rather than migrated.
class ChannelListSnapshotStorage {
  ChannelListSnapshotStorage(this._prefs);

  final SharedPreferences _prefs;

  /// Retirement epochs shared by every storage over the same preferences.
  static final _epochsByPrefs = Expando<Map<String, int>>();
  static final _savedValuesByPrefs = Expando<Map<String, String>>();

  Map<String, String> get _savedValues => _savedValuesByPrefs[_prefs] ??= {};

  Map<String, int> get _epochs => _epochsByPrefs[_prefs] ??= {};

  /// The scope key. `wss://`/`ws://` origins fold to `https://`/`http://`
  /// like `RelayConfig.baseUrl`, so both onboarding paths share a snapshot.
  static String key(String pubkey, String relayUrl) {
    final relay = normalizeCommunityRelayUrl(
      RelayConfig(baseUrl: normalizeCommunityRelayUrl(relayUrl)).baseUrl,
    );
    return '$_keyPrefix:${pubkey.toLowerCase()}:${Uri.encodeComponent(relay)}';
  }

  /// Returns the scope's snapshot, or null when absent or unusable.
  ChannelListSnapshot? read(String pubkey, String relayUrl) {
    final key = ChannelListSnapshotStorage.key(pubkey, relayUrl);
    final raw = _prefs.getString(key);
    if (raw == null) return null;
    try {
      // UTF-16 length is at most the UTF-8 length, so this skips encoding
      // for the oversized case before measuring the exact bound.
      if (raw.length > maxChannelListSnapshotBytes ||
          utf8.encode(raw).length > maxChannelListSnapshotBytes) {
        throw const FormatException('size');
      }
      final json = jsonDecode(raw) as Map<String, dynamic>;
      if (json['v'] != _version) throw const FormatException('version');
      final channels = json['channels'] as List<dynamic>;
      if (channels.length > maxChannelListSnapshotChannels) {
        throw const FormatException('count');
      }
      return ChannelListSnapshot(
        channels: [
          for (final channel in channels) channel as Map<String, dynamic>,
        ],
        verifiedHuddleIds: {
          for (final id
              in (json['verified_huddle_ids'] as List<dynamic>? ?? []))
            id as String,
        },
        hiddenDmIds: {
          for (final id in json['hidden_dm_ids'] as List<dynamic>) id as String,
        },
        // A `group_ids` field is ignored on purpose: groups are saved in
        // their own store (see [readGroupIds]); no shipped build wrote it here.
      );
    } catch (_) {
      // Unusable cache: drop it without retiring in-flight writers.
      _savedValues.remove(key);
      _prefs.remove(key).ignore();
      return null;
    }
  }

  /// The scope's group key: the list's key under the groups prefix.
  static String groupsKey(String pubkey, String relayUrl) =>
      _groupsKeyOf(ChannelListSnapshotStorage.key(pubkey, relayUrl));

  static String _groupsKeyOf(String listKey) =>
      '$_groupsKeyPrefix${listKey.substring(_keyPrefix.length)}';

  static String _listKeyOf(String groupsKey) =>
      '$_keyPrefix${groupsKey.substring(_groupsKeyPrefix.length)}';

  /// The ids of the groups the viewer was in when they were last saved for the
  /// scope, or null when not known (never saved, or unusable): the groups are
  /// then read from scratch. Like the list, a cache of relay state.
  Set<String>? readGroupIds(String pubkey, String relayUrl) {
    final key = groupsKey(pubkey, relayUrl);
    final raw = _prefs.getString(key);
    if (raw == null) return null;
    try {
      if (raw.length > maxChannelListSnapshotBytes) {
        throw const FormatException('size');
      }
      final json = jsonDecode(raw) as Map<String, dynamic>;
      if (json['v'] != _version) throw const FormatException('version');
      return {for (final id in json['ids'] as List<dynamic>) id as String};
    } catch (_) {
      _savedValues.remove(key);
      _prefs.remove(key).ignore();
      return null;
    }
  }

  /// Replaces the scope's saved group ids, under the same fence as [write]:
  /// returns false when [token] was retired, the ids are too many, or
  /// storage rejected the write.
  Future<bool> writeGroupIds(
    ChannelListSnapshotToken token,
    Set<String> ids,
  ) async {
    if ((_epochs[token._key] ?? 0) != token._epoch) return false;
    final key = _groupsKeyOf(token._key);
    final raw = jsonEncode({'v': _version, 'ids': ids.toList()..sort()});
    if (raw.length > maxChannelListSnapshotBytes) {
      _savedValues.remove(key);
      await _prefs.remove(key);
      return false;
    }
    if (_savedValues[key] == raw && _prefs.getString(key) == raw) return true;
    _savedValues.remove(key);
    final saved = await _prefs.setString(key, raw);
    if (saved && (_epochs[token._key] ?? 0) == token._epoch) {
      _savedValues[key] = raw;
    }
    return saved;
  }

  /// Captures write permission for the scope before its fetch starts.
  ChannelListSnapshotToken capture(String pubkey, String relayUrl) {
    final key = ChannelListSnapshotStorage.key(pubkey, relayUrl);
    return ChannelListSnapshotToken._(key, _epochs[key] ?? 0);
  }

  /// Replaces the scope's snapshot. Returns false when [token] was retired,
  /// the snapshot exceeds the size bounds, or storage rejected the write.
  Future<bool> write(
    ChannelListSnapshotToken token,
    ChannelListSnapshot snapshot,
  ) async {
    if ((_epochs[token._key] ?? 0) != token._epoch) return false;
    final raw = snapshot.channels.length > maxChannelListSnapshotChannels
        ? null
        : jsonEncode({
            'v': _version,
            'channels': snapshot.channels,
            'hidden_dm_ids': snapshot.hiddenDmIds.toList()..sort(),
            'verified_huddle_ids': snapshot.verifiedHuddleIds.toList()..sort(),
          });
    if (raw == null || utf8.encode(raw).length > maxChannelListSnapshotBytes) {
      // An older, smaller snapshot no longer describes this list.
      _savedValues.remove(token._key);
      await _prefs.remove(token._key);
      return false;
    }
    if (_savedValues[token._key] == raw &&
        _prefs.getString(token._key) == raw) {
      return true;
    }
    // The token check and SharedPreferences' synchronous in-memory update run
    // without an intervening await, so a later remove always wins.
    // Failed platform writes still change SharedPreferences' memory cache.
    // Only skip values known to have been successfully persisted.
    _savedValues.remove(token._key);
    final saved = await _prefs.setString(token._key, raw);
    if (saved && (_epochs[token._key] ?? 0) == token._epoch) {
      _savedValues[token._key] = raw;
    }
    return saved;
  }

  /// Deletes the scope's snapshot and saved groups, and retires its
  /// outstanding tokens.
  ///
  /// Throws on storage failure. Community sign-out treats this as best-effort;
  /// orphan cleanup retries the remaining disk entry.
  Future<void> remove(String pubkey, String relayUrl) async {
    await _removeScope(ChannelListSnapshotStorage.key(pubkey, relayUrl));
  }

  /// Retires and deletes snapshots without a stored community. Failed deletes
  /// remain on disk for retry at the next startup or community mutation.
  Future<void> removeOrphans(Set<String> retainedKeys) async {
    // A scope is named by its list key, whichever of its two entries is left.
    final scopes = <String>{
      for (final key in {..._prefs.getKeys(), ..._epochs.keys})
        if (key.startsWith('$_keyPrefix:'))
          key
        else if (key.startsWith('$_groupsKeyPrefix:'))
          _listKeyOf(key),
    };
    // Start every deletion before yielding: later community additions must not
    // have a new writer retired by an older cleanup's delayed next iteration.
    await Future.wait([
      for (final key in scopes)
        if (!retainedKeys.contains(key))
          _removeScope(key).catchError((Object error) {
            debugPrint('[ChannelListSnapshotStorage] cleanup failed: $error');
          }),
    ]);
  }

  Future<void> _removeScope(String key) async {
    final groups = _groupsKeyOf(key);
    _savedValues.remove(key);
    _savedValues.remove(groups);
    _epochs[key] = (_epochs[key] ?? 0) + 1;
    // Both removals start before either is awaited. A groups entry never
    // saved needs no delete, so a scope without one costs the one it had.
    final removed = await Future.wait([
      _prefs.remove(key),
      if (_prefs.containsKey(groups)) _prefs.remove(groups),
    ]);
    if (removed.contains(false)) {
      throw StateError('Channel list snapshot could not be removed.');
    }
  }
}

/// The app's snapshot storage, or null where preferences were never provided
/// (isolated tests). Null means there is no snapshot to read, write or remove.
final channelListSnapshotStorageProvider =
    Provider<ChannelListSnapshotStorage?>((ref) {
      final SharedPreferences prefs;
      try {
        prefs = ref.watch(savedPrefsProvider);
      } catch (_) {
        // The unprovided override throws, wrapped by Riverpod.
        return null;
      }
      return ChannelListSnapshotStorage(prefs);
    });
