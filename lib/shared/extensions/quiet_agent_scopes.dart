import 'package:buzz_extension_api/buzz_extension_api.dart';
import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import 'app_extension_host.dart';
import 'extension_registry.dart';

final _rootId = RegExp(r'^[0-9a-f]{64}$');

/// The conversations every extension named quiet for agents, for the active
/// identity (see [BuzzExtension.quietAgentConversations]).
@immutable
class QuietAgentScopes {
  const QuietAgentScopes._(this._channels, this._threads);

  static const none = QuietAgentScopes._({}, {});

  /// Whole channels.
  final Set<String> _channels;

  /// Thread roots by channel.
  final Map<String, Set<String>> _threads;

  bool get isEmpty => _channels.isEmpty && _threads.isEmpty;

  /// Whether [channelId], or a thread in it, is named.
  bool names(String channelId) =>
      _channels.contains(channelId) || _threads.containsKey(channelId);

  /// Whether a message in [channelId] whose thread root is [rootId] (its own
  /// id when it is a root) is in a named conversation.
  bool covers(String channelId, String rootId) =>
      _channels.contains(channelId) ||
      (_threads[channelId]?.contains(rootId) ?? false);

  /// The scopes [conversations] name, dropping malformed entries.
  static QuietAgentScopes of(Iterable<QuietAgentConversation> conversations) {
    final channels = <String>{};
    final threads = <String, Set<String>>{};
    for (final conversation in conversations) {
      final channelId = conversation.channelId;
      if (channelId.isEmpty) continue;
      final rootId = conversation.rootId;
      if (rootId == null) {
        channels.add(channelId);
      } else if (_rootId.hasMatch(rootId)) {
        threads.putIfAbsent(channelId, () => {}).add(rootId);
      }
    }
    if (channels.isEmpty && threads.isEmpty) return none;
    return QuietAgentScopes._(channels, threads);
  }

  @override
  bool operator ==(Object other) =>
      other is QuietAgentScopes &&
      setEquals(other._channels, _channels) &&
      other._threads.length == _threads.length &&
      _threads.entries.every(
        (entry) => setEquals(other._threads[entry.key], entry.value),
      );

  @override
  int get hashCode => Object.hash(
    Object.hashAllUnordered(_channels),
    Object.hashAllUnordered(_threads.keys),
  );
}

/// Each extension's quiet agent conversations, asked once per run.
final _quietAgentSourcesProvider =
    Provider<List<ValueListenable<QuietAgentConversations?>>>((ref) {
      final extensions = ref.watch(buzzExtensionsProvider);
      if (extensions.isEmpty) return const [];
      final host = ref.watch(extensionHostProvider);
      return [
        for (final extension in extensions)
          ?_guarded(
            extension,
            'while asking for quiet agent conversations',
            () => extension.quietAgentConversations(host),
          ),
      ];
    });

/// The quiet agent conversations named for the active identity. A value
/// listed for another identity names nothing, as does one that throws.
final quietAgentScopesProvider =
    NotifierProvider<QuietAgentScopesNotifier, QuietAgentScopes>(
      QuietAgentScopesNotifier.new,
    );

class QuietAgentScopesNotifier extends Notifier<QuietAgentScopes> {
  @override
  QuietAgentScopes build() {
    final sources = ref.watch(_quietAgentSourcesProvider);
    if (sources.isEmpty) return QuietAgentScopes.none;
    final identity = ref.watch(extensionIdentityProvider);
    void changed() {
      final next = _read(sources, identity);
      if (next != state) state = next;
    }

    for (final source in sources) {
      source.addListener(changed);
    }
    ref.onDispose(() {
      for (final source in sources) {
        source.removeListener(changed);
      }
    });
    return _read(sources, identity);
  }

  static QuietAgentScopes _read(
    List<ValueListenable<QuietAgentConversations?>> sources,
    ExtensionIdentity? identity,
  ) {
    if (identity == null) return QuietAgentScopes.none;
    final conversations = <QuietAgentConversation>[];
    for (final source in sources) {
      try {
        final value = source.value;
        if (value != null && value.identity == identity) {
          conversations.addAll(value.conversations);
        }
      } catch (error, stackTrace) {
        _report(error, stackTrace, 'while reading quiet agent conversations');
      }
    }
    return QuietAgentScopes.of(conversations);
  }
}

T? _guarded<T>(BuzzExtension extension, String context, T? Function() read) {
  try {
    return read();
  } catch (error, stackTrace) {
    _report(error, stackTrace, '$context of extension ${extension.id}');
    return null;
  }
}

void _report(Object error, StackTrace stackTrace, String context) =>
    FlutterError.reportError(
      FlutterErrorDetails(
        exception: error,
        stack: stackTrace,
        library: 'buzz extensions',
        context: ErrorDescription(context),
      ),
    );
