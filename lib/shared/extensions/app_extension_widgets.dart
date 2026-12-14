import 'dart:async';

import 'package:buzz_extension_api/buzz_extension_api.dart';
import 'package:flutter/material.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../identity_names/identity_names_provider.dart';
import '../mentions/agent_identity_provider.dart';
import '../profile/user_cache_provider.dart';
import '../theme/theme.dart';
import '../widgets/avatar_image.dart';

/// [ExtensionWidgets] built from the app's own text, name and avatar widgets.
final class AppExtensionWidgets extends ExtensionWidgets {
  const AppExtensionWidgets();

  @override
  Widget markdown(String text) => _ExtensionMarkdown(text);

  @override
  Widget avatar(String pubkey, {double size = 32}) =>
      _ExtensionAvatar(pubkey: pubkey.toLowerCase(), size: size);

  @override
  Widget displayName(String pubkey, {TextStyle? style}) =>
      _ExtensionDisplayName(pubkey: pubkey.toLowerCase(), style: style);
}

/// Whether a link may open: only web pages with a host, in the browser.
bool _opensInBrowser(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || uri.host.isEmpty) return false;
  final scheme = uri.scheme.toLowerCase();
  return scheme == 'https' || scheme == 'http';
}

Future<void> _openInBrowser(String url) async {
  try {
    if (!await launchUrl(
      Uri.parse(url),
      mode: LaunchMode.externalApplication,
    )) {
      debugPrint('Extension link did not open');
    }
  } on Object catch (error) {
    debugPrint('Extension link did not open: $error');
  }
}

/// Plain Markdown, without the chat's message semantics. Extensions often
/// show relay content from anyone, and the chat's identity pills and channel
/// links only resolve safely inside a channel. So `nostr:` and other links
/// are drawn as their label, and images as their address, never fetched.
class _ExtensionMarkdown extends StatelessWidget {
  const _ExtensionMarkdown(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final style = context.textTheme.bodyMedium?.copyWith(
      color: context.colors.onSurface,
    );
    return GptMarkdown(
      text,
      style: style,
      // Only web links get a tap, so there is no package-wide link handler:
      // the package requires every link to stay tappable when one is set.
      inlineLinkBuilder: (link) => _opensInBrowser(link.url)
          ? LinkTextSpan.wrapping(
              children: link.labelSpans,
              url: link.url,
              linkStyle: link.linkStyle,
              style: link.style,
              hoverStyle: link.hoverStyle,
              onTap: () => unawaited(_openInBrowser(link.url)),
            )
          : TextSpan(text: link.label, style: style),
      imageBuilder: (context, url, _, _) => Text(
        url,
        style: style?.copyWith(color: context.colors.onSurfaceVariant),
      ),
    );
  }
}

class _ExtensionAvatar extends ConsumerWidget {
  const _ExtensionAvatar({required this.pubkey, required this.size});

  final String pubkey;
  final double size;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final profile = ref.watch(
      userCacheProvider.select((cache) => cache[pubkey]),
    );
    final isAgent =
        ref.watch(
          knownAgentPubkeysProvider.select((agents) => agents.contains(pubkey)),
        ) ||
        (profile?.isAgent ?? false);
    // As a mention pill does: a directory agent with no cached profile still
    // shows the picture its directory entry publishes.
    final picture = profile != null
        ? profile.avatarUrl
        : isAgent
        ? ref.watch(
            agentDirectoryPicturesProvider.select(
              (pictures) => pictures[pubkey],
            ),
          )
        : null;
    final names = watchIdentityNames(ref, [pubkey]);
    // The compact key labelFor falls back to starts with "npub", so an
    // unnamed identity shows its key's first character instead.
    final initial = names.hasName(pubkey)
        ? names.labelFor(pubkey).characters.firstOrNull?.toUpperCase()
        : null;
    final radius = size / 2;
    return AvatarImage(
      imageUrl: picture,
      notificationSender: pubkey,
      radius: radius,
      backgroundColor: context.controlSurface,
      isAgent: isAgent,
      fallback: Text(
        initial ?? (pubkey.isEmpty ? '?' : pubkey[0].toUpperCase()),
        // Sized to the circle, so it doesn't grow with the text scale.
        textScaler: TextScaler.noScaling,
        style: TextStyle(
          fontSize: radius * 0.75,
          fontWeight: FontWeight.w600,
          color: context.colors.onPrimaryContainer,
        ),
      ),
    );
  }
}

/// The name the rest of the app shows for [pubkey]: verified, then profile,
/// then agent directory, then the compact key. Loads an uncached profile.
class _ExtensionDisplayName extends ConsumerWidget {
  const _ExtensionDisplayName({required this.pubkey, this.style});

  final String pubkey;
  final TextStyle? style;

  @override
  Widget build(BuildContext context, WidgetRef ref) => Text(
    watchIdentityNames(ref, [pubkey]).labelFor(pubkey),
    style: style,
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
  );
}
