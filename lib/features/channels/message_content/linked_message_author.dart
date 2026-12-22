import 'dart:async';

import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../../shared/deeplink/deep_link.dart';
import '../../../shared/identity_names/identity_names.dart';
import '../../../shared/identity_names/identity_names_provider.dart';
import '../../../shared/profile/user_cache_provider.dart';
import '../../../shared/relay/relay.dart';
import '../channel_messages_provider.dart';
import '../channels_provider.dart';
import '../dm_channel_labels.dart';

typedef LinkedMessageTarget = ({String channelId, String messageId});

String _author(NostrEvent event) => event.getTagValue('buzz:workflow') == 'true'
    ? 'Workflow'
    : event.pubkey.toLowerCase();

String? _loadedAuthor(Ref ref, LinkedMessageTarget target) {
  final timeline = channelMessagesProvider(target.channelId);
  if (!ref.exists(timeline)) return null;
  final messages = ref.read(timeline).asData?.value;
  if (messages == null) return null;
  for (final event in messages) {
    if (event.id == target.messageId &&
        event.channelId == target.channelId &&
        EventKind.channelMessageEventKinds.contains(event.kind)) {
      return _author(event);
    }
  }
  return null;
}

final _authors = NotifierProvider<_Authors, Map<LinkedMessageTarget, String>>(
  _Authors.new,
);

/// Only immutable author IDs are retained. Resolving display names against the
/// live profile cache lets renames take effect without re-reading messages.
class _Authors extends Notifier<Map<LinkedMessageTarget, String>> {
  final _pending = <LinkedMessageTarget, Completer<String?>>{};
  final _absentUntil = <LinkedMessageTarget, DateTime>{};
  final _local = <LinkedMessageTarget, String>{};
  static const _batchSize = 64;
  final _inFlight = <LinkedMessageTarget>{};
  DateTime? _retryAfter;
  var _generation = 0;
  bool _running = false;

  @override
  Map<LinkedMessageTarget, String> build() {
    ref.watch(relayConfigProvider);
    ref.onDispose(() {
      _generation++;
      for (final request in _pending.values) {
        request.complete(null);
      }
      _pending.clear();
      _absentUntil.clear();
      _local.clear();
      _inFlight.clear();
      _retryAfter = null;
      _running = false;
    });
    return const {};
  }

  Future<String?> lookup(LinkedMessageTarget target) {
    final known = state[target];
    if (known != null) return Future.value(known);
    final existing = _pending[target];
    if (existing != null) return existing.future;
    // Resolve an already-visible message immediately, even while another
    // channel's read is stalled. No relay admission or queue slot is needed.
    final loaded = _loadedAuthor(ref, target);
    if (loaded != null) {
      // A linker may run during widget build. Publish all local hits from
      // that build together, outside it, without waiting for a network read.
      if (_local.isEmpty) {
        final generation = _generation;
        scheduleMicrotask(() {
          if (generation != _generation) return;
          _remember(_local);
          _local.clear();
        });
      }
      _local[target] = loaded;
      return Future.value(loaded);
    }
    if (!_canRead()) return Future.value(null);
    final retryAt = _absentUntil[target];
    if (retryAt != null && DateTime.now().isBefore(retryAt)) {
      return Future.value(null);
    }
    // Keep the newest visible links when a scroll outruns a slow read.
    if (_pending.length - _inFlight.length >= _batchSize) {
      final oldest = _pending.keys.firstWhere(
        (key) => !_inFlight.contains(key),
      );
      _pending.remove(oldest)!.complete(null);
    }
    final request = _pending[target] = Completer<String?>();
    if (!_running) {
      _running = true;
      final generation = _generation;
      scheduleMicrotask(() => _drain(generation));
    }
    return request.future;
  }

  void _remember(Map<LinkedMessageTarget, String> found) {
    if (found.isEmpty) return;
    final next = {...state, ...found};
    while (next.length > 1024) {
      next.remove(next.keys.first);
    }
    state = next;
  }

  bool _canRead() =>
      (_retryAfter == null || !DateTime.now().isBefore(_retryAfter!)) &&
      ref.read(relaySessionProvider.notifier).canReadLinkPreviews;

  /// The family provider owns one shared request for all visible occurrences.
  /// An obsolete provider must not withdraw a later request for the same ID.
  bool withdraw(LinkedMessageTarget target, Future<String?> request) {
    if (_inFlight.contains(target) ||
        !identical(_pending[target]?.future, request)) {
      return false;
    }
    _pending.remove(target)!.complete(null);
    return true;
  }

  Future<void> _drain(int generation) async {
    while (generation == _generation && _pending.isNotEmpty) {
      if (!_canRead()) {
        for (final request in _pending.values) {
          request.complete(null);
        }
        _pending.clear();
        break;
      }
      final batch = _pending.keys.take(_batchSize).toSet();
      _inFlight.addAll(batch);
      final found = <LinkedMessageTarget, String>{};
      final missing = <String, List<String>>{};
      for (final target in batch) {
        final loaded = _loadedAuthor(ref, target);
        if (loaded != null) {
          found[target] = loaded;
        } else {
          (missing[target.channelId] ??= []).add(target.messageId);
        }
      }
      if (missing.isNotEmpty) {
        try {
          final events = await ref
              .read(relaySessionProvider.notifier)
              .queryRelay([
                for (final entry in missing.entries)
                  NostrFilter(
                    kinds: EventKind.channelMessageEventKinds,
                    ids: entry.value,
                    tags: {
                      '#h': [entry.key],
                    },
                    limit: entry.value.length,
                  ),
              ]);
          if (generation != _generation) return;
          for (final event in events) {
            final target = (
              channelId: event.channelId ?? '',
              messageId: event.id,
            );
            if (batch.contains(target) &&
                EventKind.channelMessageEventKinds.contains(event.kind)) {
              found[target] = _author(event);
            }
          }
          // A healthy relay may not have the target yet. Share that answer
          // briefly when the same link scrolls back into view.
          final retryAt = DateTime.now().add(const Duration(minutes: 1));
          for (final target in batch) {
            if (!found.containsKey(target)) {
              _absentUntil.remove(target);
              _absentUntil[target] = retryAt;
            }
          }
          while (_absentUntil.length > 1024) {
            _absentUntil.remove(_absentUntil.keys.first);
          }
        } catch (_) {
          if (generation != _generation) return;
          // Give foreground traffic the next opportunity. In particular, a
          // refused background read must never start another batch that can
          // extend the session's rate-limit window while a send is waiting.
          _retryAfter = DateTime.now().add(const Duration(minutes: 1));
        }
      }
      _remember(found);
      for (final target in batch) {
        _pending.remove(target)!.complete(found[target]);
      }
      _inFlight.clear();
    }
    if (generation == _generation) _running = false;
  }
}

final linkedMessageAuthorProvider = FutureProvider.autoDispose
    .family<String?, LinkedMessageTarget>((ref, target) async {
      ref.watch(relayConfigProvider);
      final cache = ref.watch(_authors.notifier);
      final request = cache.lookup(target);
      var withdrawn = false;
      var listening = true;
      void withdraw() {
        listening = false;
        if (cache.withdraw(target, request)) withdrawn = true;
      }

      ref.onCancel(withdraw);
      ref.onDispose(withdraw);
      ref.onResume(() {
        listening = true;
        if (!withdrawn) return;
        // Riverpod only allows invalidation outside its lifecycle callbacks.
        // The last link may leave again before this microtask runs.
        scheduleMicrotask(() {
          if (listening && withdrawn && ref.mounted) {
            withdrawn = false;
            ref.invalidateSelf();
          }
        });
      });
      final author = await request;
      if (ref.mounted && author == null) {
        ref.listen(relaySessionProvider.select((s) => s.status), (
          previous,
          next,
        ) {
          if (next == SessionStatus.connected) ref.invalidateSelf();
        });
      }
      return author;
    });

/// Reuse the channel listing's membership snapshot for namesakes; reading
/// it does not open the linked channel's roster or start profile lookups.
final _linkedNames = Provider.autoDispose.family<IdentityNames, String>((
  ref,
  channelId,
) {
  final members = ref.watch(pinMemberSnapshotProvider(channelId));
  return ref
      .watch(identityNameSourcesProvider)
      .scope(
        members.map((m) => m.pubkey),
        agentPubkeys: {
          for (final m in members)
            if (m.isBot) m.pubkey,
        },
        fallbackNames: {for (final m in members) m.pubkey: ?m.displayName},
      );
});

typedef LinkedMessageLabelArgs = ({
  MessageDeepLink link,
  String? knownName,
  bool cacheOnly,
});

final linkedMessageLabelProvider = Provider.autoDispose
    .family<String, LinkedMessageLabelArgs>((ref, args) {
      final channel = ref.watch(
        channelsProvider.select((state) {
          final c = state.asData?.value
              .where((c) => c.id == args.link.channelId)
              .firstOrNull;
          return c == null
              ? null
              : (
                  name: c.name,
                  withheld: c.isPrivate && !c.isMember,
                  solo: c.isSolo,
                  dm: c.isDm ? c : null,
                );
        }),
      );
      if (channel?.withheld == true) return 'Private channel';
      if (channel?.dm case final dm?) {
        if (args.cacheOnly && !ref.exists(identityNameSourcesProvider)) {
          return resolveDmChannelDisplayLabel(
            dm,
            currentPubkey: ref.watch(myPubkeyProvider),
          );
        }
        return ref.watch(
          identityNameSourcesProvider.select(
            (names) => resolveDmChannelDisplayLabel(
              dm,
              currentPubkey: names.viewer,
              names: names,
            ),
          ),
        );
      }
      final name = channel?.name ?? args.knownName;
      if (name == null || name.isEmpty) return 'Message';
      if (channel?.solo == true) return name;
      final label = '#$name';
      if (channel == null) return label;
      final target = (
        channelId: args.link.channelId,
        messageId: args.link.messageId,
      );
      // The scope changes even if the new relay has the same channel and IDs.
      ref.watch(relayConfigProvider);
      final cached = ref.watch(_authors.select((cache) => cache[target]));
      final key =
          cached ??
          (args.cacheOnly
              ? _loadedAuthor(ref, target)
              : ref.watch(
                  linkedMessageAuthorProvider(
                    target,
                  ).select((s) => s.asData?.value),
                ));
      if (key == null) return label;
      if (key == 'Workflow') return 'Workflow in $label';
      // A passive preview may be the only mounted surface. Don't start the
      // identity directory or its profile reads solely to fill its byline.
      if (args.cacheOnly && !ref.exists(identityNameSourcesProvider)) {
        return label;
      }
      final author = ref.watch(
        _linkedNames(target.channelId).select((names) {
          return names.hasName(key) ? names.labelFor(key) : null;
        }),
      );
      if (!args.cacheOnly && author != null) {
        // A name only a background lookup cached still gets its verified
        // name.
        if (ref.read(userCacheProvider.notifier).needsSeenTracking(key)) {
          scheduleMicrotask(() {
            if (ref.mounted) {
              ref.read(userCacheProvider.notifier).trackSeen([key]);
            }
          });
        }
      }
      if (!args.cacheOnly && author == null) {
        final users = ref.read(userCacheProvider.notifier);
        if (users.needsLinkedRequest(key)) {
          scheduleMicrotask(() {
            if (ref.mounted) {
              ref.read(userCacheProvider.notifier).requestLinked([key]);
            }
          });
        }
      }
      return author == null ? label : '$author in $label';
    });
