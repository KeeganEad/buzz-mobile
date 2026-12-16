part of '../reaction_row.dart';

Future<bool> _showNativeReactionDetails(
  BuildContext context,
  String channelId,
  ValueListenable<List<TimelineReaction>> reactions,
  ValueChanged<String> onToggle,
  VoidCallback? onAddReaction,
) async {
  if (!NativeMessagePresentation.isSupportedPlatform) return false;
  var addRequested = false;
  final handled = await NativeMessagePresentation.withLease(() async {
    final container = ProviderScope.containerOf(context, listen: false);
    final theme = Theme.of(context);
    if (reactions.value.isEmpty) return true;
    final nativeMediaHeaders = container.read(nativeMediaHeadersProvider);
    final requestId = DateTime.now().microsecondsSinceEpoch.toString();
    List<String> pubkeys() =>
        reactions.value.expand((r) => r.userPubkeys).toSet().toList();
    final sent = <String, ({String name, String? avatarUrl})>{};
    final legacyPngs = <String, Uint8List>{};
    var disposed = false;
    void Function() onLegacyPng = () {};
    Map<String, Object?> profiles({bool onlyChanges = false}) {
      if (reactions.value.isEmpty) return {};
      final cache = container.read(userCacheProvider);
      final names = container.read(channelIdentityNamesProvider(channelId));
      final result = <String, Object?>{};
      for (final pubkey in pubkeys()) {
        final value = (
          name: names.labelFor(pubkey),
          avatarUrl: cache[pubkey.toLowerCase()]?.avatarUrl,
        );
        if (onlyChanges && sent[pubkey] == value) continue;
        sent[pubkey] = value;
        final url = value.avatarUrl;
        final legacyPng = url == null ? null : legacyPngs[url];
        final legacy = legacyPng == null ? legacyEmojiAvatarPng(url) : null;
        if (url != null && legacy != null) {
          // Sent again with its shared PNG once that is drawn.
          unawaited(
            legacy.then((png) {
              if (png == null || disposed) return;
              legacyPngs[url] = png;
              sent.remove(pubkey);
              onLegacyPng();
            }, onError: (_) {}),
          );
        }
        result[pubkey] = {
          'name': value.name,
          if (legacyPng != null) ...{
            'url': url,
            'bytes': legacyPng,
          } else if (url != null && !url.startsWith('data:')) ...{
            'url': url,
            'headers': nativeMediaHeaders(url),
          },
        };
      }
      return result;
    }

    Timer? timer;
    var flushing = false;
    var dirty = false;
    void scheduleProfiles() {
      dirty = true;
      if (disposed || timer != null || flushing) return;
      timer = Timer(const Duration(milliseconds: 50), () async {
        timer = null;
        flushing = true;
        dirty = false;
        try {
          final changes = profiles(onlyChanges: true).entries.toList();
          // Backpressure bounds each platform message; only changed users cross
          // the bridge, even when hydration publishes several thousand-user pages.
          for (
            var start = 0;
            start < changes.length && !disposed;
            start += 256
          ) {
            await NativeMessagePresentation.present('updateProfiles', {
              'requestId': requestId,
              'profiles': Map.fromEntries(changes.skip(start).take(256)),
            });
          }
        } finally {
          flushing = false;
          if (dirty && !disposed) scheduleProfiles();
        }
      });
    }

    onLegacyPng = scheduleProfiles;
    final subscription = container.listen(
      userCacheProvider,
      (_, _) => scheduleProfiles(),
    );
    final namesSubscription = container.listen(
      channelIdentityNamesProvider(channelId),
      (_, _) => scheduleProfiles(),
    );
    final dataset = container.read(emojiDatasetOrEmptyProvider);
    Map<String, Object?> reactionRow(
      TimelineReaction reaction,
      List<CustomEmoji> palette,
    ) {
      final url = _reactionImageUrl(reaction, palette);
      return {
        'emoji': reaction.emoji,
        'label': dataset.displayName(reaction.emoji),
        'count': reaction.count,
        'selected': reaction.reactedByCurrentUser,
        'burst': isPositiveEmojiParticle(reaction.emoji),
        'users': reaction.userPubkeys.toSet().toList(),
        // `isShortcode` tells the native glyph never to print the text. The
        // sheet asks for `imageKey`'s bytes through `mediaBytes`.
        if (url != null || _isShortcodeReaction(reaction.emoji))
          'isShortcode': true,
        'imageKey': ?url,
      };
    }

    List<Map<String, Object?>> reactionData() {
      // An unmounted row empties the list, possibly after its container is
      // disposed.
      if (reactions.value.isEmpty) return const [];
      final palette = container.read(customEmojiListProvider);
      return [
        for (final reaction in reactions.value) reactionRow(reaction, palette),
      ];
    }

    void updateReactions() {
      if (disposed) return;
      unawaited(
        NativeMessagePresentation.present('updateReactions', {
          'requestId': requestId,
          'reactions': reactionData(),
        }),
      );
      if (reactions.value.isNotEmpty) {
        container.read(userCacheProvider.notifier).preload(pubkeys());
        scheduleProfiles();
      }
    }

    final mediaBytes = NativeMediaBytes.emoji(container);

    reactions.addListener(updateReactions);
    // A tagless shortcode shows the placeholder until the palette arrives.
    final paletteSubscription = container.listen(
      customEmojiListProvider,
      (_, _) => updateReactions(),
    );
    // Native headers read the cached assertion synchronously, and that cache
    // reads as empty inside its refresh margin while the live socket is still
    // valid. Present at once with what is cached, refresh in the background,
    // and resend the media rows if the refresh produced a new assertion, so a
    // stalled issuer never delays the sheet.
    final config = container.read(relayConfigProvider);
    final auth = container.read(hostedRelayAuthProvider);
    final cachedAuth = auth.cachedHeaders(config);
    unawaited(() async {
      try {
        await auth.headers(config);
      } on AccountFailure {
        // Send without the assertion; the relay decides, and sign-in is
        // offered elsewhere.
        return;
      }
      if (disposed || mapEquals(auth.cachedHeaders(config), cachedAuth)) return;
      // Only avatars fetch on the native side.
      sent.clear();
      scheduleProfiles();
    }());
    try {
      final sheetColors = utilitySheetThemeData(theme).colorScheme;
      final pending = NativeMessagePresentation.present(
        'reactions',
        {
          'requestId': requestId,
          'sheetColor': sheetColors.surface.toARGB32(),
          'foregroundColor': sheetColors.primary.toARGB32(),
          'outlineColor': theme.colorScheme.onSurface
              .withValues(alpha: 0.25)
              .toARGB32(),
          'dark': theme.brightness == Brightness.dark,
          'canAddReaction': onAddReaction != null,
          'addReactionIconCodePoint': BuzzIcons.smilePlus.codePoint,
          'profiles': profiles(),
          'reactions': reactionData(),
        },
        onReaction: onToggle,
        onCall: mediaBytes.handle,
      );
      container.read(userCacheProvider.notifier).preload(pubkeys());
      final result = await pending;
      addRequested = result?['action'] == 'addReaction';
      return result != null;
    } finally {
      disposed = true;
      mediaBytes.close();
      reactions.removeListener(updateReactions);
      timer?.cancel();
      subscription.close();
      namesSubscription.close();
      paletteSubscription.close();
    }
  });
  // The row may be gone after the native tray's dismissal animation; the
  // callback holds what it needs, so an Add the user tapped still opens.
  if (addRequested) onAddReaction?.call();
  return handled;
}
