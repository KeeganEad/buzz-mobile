import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/mentions/agent_identity_provider.dart';
import '../../shared/mentions/mention_identity_links.dart';
import '../../shared/mentions/mention_tags.dart';
import '../../shared/profile/user_cache_provider.dart';
import '../../shared/relay/relay_provider.dart';
import '../../shared/widgets/buzz_agent_icon.dart';
import '../../shared/widgets/avatar_image.dart';

import '../../shared/theme/buzz_icons.dart';
import '../../shared/theme/theme.dart';
import 'channel_identity_names_provider.dart';
import 'mentions/mention_candidates_provider.dart';

/// The inline identity label shared by chat mentions and channel actions.
class MessageMentionPill extends ConsumerWidget {
  /// Visible contextual identity name.
  final String label;

  /// Full identity label for assistive technologies.
  final String? semanticsLabel;

  /// Whether to use the desktop robot icon instead of the @ prefix.
  final bool isAgent;

  /// Resolved identity; unresolved names never receive the self highlight.
  final String? pubkey;

  /// Whether the chip sits inside the viewer’s colored message bubble.
  final bool ownBubble;

  /// Picture supplied by the mention picker before the profile cache resolves.
  final String? candidateAvatar;

  /// Render on the editable composer surface.
  final bool composer;

  /// Typography inherited from the surrounding message.
  final TextStyle? textStyle;

  /// Whether to show the identity's picture. Previews pass false: their
  /// ellipsis lays out cut-off chips too, which would fetch pictures that
  /// never show.
  final bool showPortrait;

  /// Whether the message names this identity without notifying them: drawn
  /// as desktop draws it, a dashed outline in muted ink instead of the fill,
  /// with no self highlight, and read out as not notified.
  final bool quiet;

  /// Creates a chat mention with an agent icon or human @ prefix.
  const MessageMentionPill({
    super.key,
    required this.label,
    this.semanticsLabel,
    required this.isAgent,
    this.textStyle,
    this.pubkey,
    this.ownBubble = false,
    this.candidateAvatar,
    this.composer = false,
    this.showPortrait = true,
    this.quiet = false,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final neutral =
        context
            .dependOnInheritedWidgetOfExactType<IdentityLinkChannel>()
            ?.neutralMentionChips ??
        false;
    final viewer = pubkey == null || neutral || quiet
        ? null
        : ref.watch(myPubkeyProvider);
    final coloredBubble = ownBubble && !neutral;
    final isSelf =
        viewer != null && pubkey?.toLowerCase() == viewer.toLowerCase();
    final chat = ChatColors.of(context);
    final ink = composer
        ? context.colors.primary
        : quiet
        ? quietMentionInk(
            coloredBubble ? chat.foreground : context.colors.onSurface,
            coloredBubble
                ? chat.outgoing
                : receivedMessageSurface(context.colors.brightness),
          )
        : coloredBubble || isSelf
        ? chat.foreground
        : context.colors.onSurface;
    final fill = composer
        ? context.colors.primary.withValues(alpha: 0.16)
        : quiet
        ? Colors.transparent
        : coloredBubble
        ? chatCodeTint(chat.foreground, 0.18)
        : isSelf
        ? chat.outgoing
        : neutral && InboxSelection.of(context)
        ? context.theme.brightness == Brightness.dark
              ? context.buzz.affordanceFloatingSelected
              : InboxSelection.detailFill(context)
        : (context.colors.brightness == Brightness.dark
              ? Colors.white.withValues(alpha: 0.16)
              : Colors.black.withValues(alpha: 0.10));
    final style =
        (textStyle ?? context.textTheme.bodyMedium)?.copyWith(
          color: ink,
          fontWeight: FontWeight.w500,
          height: 1,
        ) ??
        TextStyle(color: ink, fontWeight: FontWeight.w500, height: 1);
    final fontSize = style.fontSize ?? 16;

    final key = pubkey?.toLowerCase();
    final profile = key == null || !showPortrait
        ? null
        : ref.watch(userCacheProvider.select((cache) => cache[key]));
    final picture = key == null || !showPortrait
        ? null
        : profile != null
        ? profile.avatarUrl
        : (isAgent
                  ? ref.watch(
                      agentDirectoryPicturesProvider.select(
                        (pictures) => pictures[key],
                      ),
                    )
                  : null) ??
              candidateAvatar ??
              (isAgent
                  ? null
                  : ref
                        .watch(mentionSearchCacheProvider)
                        .profileFor(key)
                        ?.avatarUrl);
    final hasPicture = picture != null && picture.isNotEmpty;
    final personAvatar = !isAgent && showPortrait && key != null;
    final hasAvatar = hasPicture || personAvatar;
    // The enclosing span already scales the chip.
    final size = fontSize;
    final icon = !isAgent
        ? Text('@', style: style)
        : composer
        ? Icon(BuzzIcons.bot, size: size, color: ink)
        : BuzzAgentIcon(size: size, color: ink);

    final radius = isAgent ? Radii.sm : Radii.full;
    final shownLabel = semanticsLabel ?? label;
    // The span's scale covers the chip's text too, so it must not scale again.
    return MediaQuery.withNoTextScaling(
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: fontSize / 17),
        child: CustomPaint(
          foregroundPainter: quiet ? _DashedOutline(ink, radius) : null,
          child: Container(
            padding: EdgeInsetsDirectional.fromSTEB(
              hasAvatar ? Grid.quarter : Grid.quarter * 1.5,
              Grid.quarter,
              Grid.quarter * 3,
              Grid.quarter,
            ),
            decoration: BoxDecoration(
              color: fill,
              borderRadius: BorderRadius.circular(radius),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (hasAvatar) ...[
                  IgnoreBaseline(
                    child: ExcludeSemantics(
                      child: AvatarImage(
                        key: ValueKey((key, picture)),
                        imageUrl: picture,
                        radius: size / 2,
                        backgroundColor: personAvatar
                            ? context.controlSurface
                            : Colors.transparent,
                        fallback: personAvatar
                            ? Text(
                                profile?.initial ??
                                    (label.trim().characters.firstOrNull ?? '?')
                                        .toUpperCase(),
                                style: TextStyle(
                                  fontSize: size * 0.4,
                                  fontWeight: FontWeight.w600,
                                  color: context.colors.onPrimaryContainer,
                                ),
                              )
                            : icon,
                        isAgent: isAgent,
                        fallbackWhileLoading: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: Grid.quarter),
                ] else if (isAgent || !composer)
                  icon,
                Flexible(
                  child: Text(
                    composer && !isAgent && !hasAvatar ? '@$label' : label,
                    style: style,
                    semanticsLabel: quiet
                        ? "$shownLabel wasn't notified"
                        : semanticsLabel,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The muted ink of a name the message didn't notify: [foreground] faded
/// toward [surface] only as far as small text keeps 4.5:1 on it.
@visibleForTesting
Color quietMentionInk(Color foreground, Color surface) {
  double contrast(Color a) {
    final x = a.computeLuminance() + .05;
    final y = surface.computeLuminance() + .05;
    return x > y ? x / y : y / x;
  }

  for (var percent = 60; percent < 100; percent += 2) {
    final ink = Color.alphaBlend(
      foreground.withValues(alpha: percent / 100),
      surface,
    );
    if (contrast(ink) >= 4.5) return ink;
  }
  return foreground;
}

/// A one-pixel dashed outline inside the pill's rounded edge.
class _DashedOutline extends CustomPainter {
  const _DashedOutline(this.color, this.radius);
  final Color color;
  final double radius;

  /// Dash paths by pill size and corner radius, so a repaint (an animated
  /// emoji in the same row repaints every frame) draws one cached path
  /// instead of measuring and extracting every dash again. Bounded: pills
  /// come in few sizes, and the cache starts over once it is full.
  static final _dashes = <(Size, double), Path>{};
  static const _maxDashPaths = 256;

  static Path _dashesFor(Size size, double radius) {
    final cached = _dashes[(size, radius)];
    if (cached != null) return cached;
    final rect = (Offset.zero & size).deflate(.5);
    final outline = Path()
      ..addRRect(
        RRect.fromRectAndRadius(
          rect,
          Radius.circular(math.min(radius, rect.shortestSide / 2)),
        ),
      );
    final dashes = Path();
    for (final metric in outline.computeMetrics()) {
      for (double start = 0; start < metric.length; start += 5) {
        dashes.addPath(metric.extractPath(start, start + 3), Offset.zero);
      }
    }
    if (_dashes.length >= _maxDashPaths) _dashes.clear();
    return _dashes[(size, radius)] = dashes;
  }

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawPath(
      _dashesFor(size, radius),
      Paint()
        ..color = color
        ..strokeWidth = 1
        ..style = PaintingStyle.stroke,
    );
  }

  @override
  bool shouldRepaint(_DashedOutline oldDelegate) =>
      oldDelegate.color != color || oldDelegate.radius != radius;
}

/// [label] as a pill shows it: a full-key namesake qualifier, `(<64 hex>)`,
/// shortened to its first eight and last four digits.
String mentionVisibleLabel(String label) => label.replaceAllMapped(
  RegExp(r'\(([0-9a-f]{64})\)'),
  (m) => '(${m[1]!.substring(0, 8)}…${m[1]!.substring(60)})',
);

/// The pill for an identity link, `[@Name](nostr:npub1…)`: the mention an
/// edit writes into the body. The link names its own key, so it needs no
/// tag and opens that person. Like buzz-app, it shows the name that key
/// resolves to, from [mentionLabels] then [mentionNames], so a label written
/// into the link can't pass one person off as another; the written label
/// shows only when the key is unknown here. Under an [IdentityLinkChannel]
/// the pill resolves its key in that channel itself and requests its
/// profile, so a row looks up only the links it draws. It takes the self highlight and the
/// own-bubble tint as a tagged mention's pill does, and draws as not notified
/// unless [notified], the keys the message notified, holds its key; null
/// [notified] means the message can't say. Null for any other link.
InlineSpan? identityMentionSpan(
  LinkBuildDetails link,
  String url,
  TextStyle style,
  Map<String, String> mentionLabels,
  Map<String, String> mentionNames,
  Set<String> agentMentionPubkeys,
  void Function(String pubkey)? onMentionTap, {
  bool ownBubble = false,
  Set<String>? notified,
}) {
  final pubkey = mentionIdentityLinkKey(url);
  if (pubkey == null) return null;
  var text = '';
  TextSpan(children: link.labelSpans).visitChildren((span) {
    if (span is TextSpan && span.text != null) {
      text += span.text!;
    }
    return true;
  });
  final label = text.replaceAll('\u00A0', ' ');
  if (!isMentionIdentityLabel(label)) return null;
  final pill = _IdentityLinkPill(
    pubkey: pubkey,
    written: label.substring(1),
    name: mentionLabels[pubkey],
    fallbackName: mentionIdentityLinkName(pubkey, mentionNames[pubkey]),
    isAgent: agentMentionPubkeys.any((key) => key.toLowerCase() == pubkey),
    ownBubble: ownBubble,
    quiet: notified != null && !notified.contains(pubkey),
    style: style,
  );
  return link.asWidgetSpan(
    onMentionTap == null
        ? pill
        : GestureDetector(onTap: () => onMentionTap(pubkey), child: pill),
  );
}

/// Names the channel that identity-link pills below it resolve their keys
/// in: each pill then watches only its own key's label and requests that
/// key's profile as it builds, so a row looks up only the links it draws.
class IdentityLinkChannel extends InheritedWidget {
  final String channelId;

  final bool neutralMentionChips;

  const IdentityLinkChannel({
    this.neutralMentionChips = false,
    super.key,
    required this.channelId,
    required super.child,
  });

  static String? of(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<IdentityLinkChannel>()
      ?.channelId;

  @override
  bool updateShouldNotify(IdentityLinkChannel oldWidget) =>
      oldWidget.channelId != channelId ||
      oldWidget.neutralMentionChips != neutralMentionChips;
}

/// An identity link's pill. Under an [IdentityLinkChannel] it names its key
/// from that channel's names; otherwise from the row's [name] (contextual
/// label) then [fallbackName] (mention name), and the written label when
/// neither is known.
class _IdentityLinkPill extends HookConsumerWidget {
  final String pubkey;
  final String written;
  final String? name;
  final String? fallbackName;
  final bool isAgent;
  final bool ownBubble;
  final bool quiet;
  final TextStyle style;

  const _IdentityLinkPill({
    required this.pubkey,
    required this.written,
    required this.name,
    required this.fallbackName,
    required this.isAgent,
    required this.ownBubble,
    required this.quiet,
    required this.style,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final channelId = IdentityLinkChannel.of(context);
    useEffect(() {
      if (channelId != null &&
          ref.read(userCacheProvider.notifier).needsLinkedRequest(pubkey)) {
        Future.microtask(() {
          if (context.mounted) {
            ref.read(userCacheProvider.notifier).requestLinked([pubkey]);
          }
        });
      }
      return null;
    }, [channelId, pubkey]);
    final resolved = channelId == null
        ? (name: name, isAgent: false)
        : ref.watch(
            channelIdentityNamesProvider(channelId).select(
              (names) => (
                name: names.hasName(pubkey) ? names.labelFor(pubkey) : null,
                isAgent: names.isAgent(pubkey),
              ),
            ),
          );
    final shown = resolved.name ?? fallbackName;
    return MessageMentionPill(
      label: shown == null ? written : mentionVisibleLabel(shown),
      semanticsLabel: shown,
      pubkey: pubkey,
      ownBubble: ownBubble,
      isAgent: isAgent || resolved.isAgent,
      quiet: quiet,
      textStyle: style,
    );
  }
}

/// The keys a message's [tags] name ([named]) and, among them, the keys its
/// `p` tags address ([addressed]). Requests, after this build, the
/// profiles of those [mentionNames] can't name yet, so their plain "@Name"
/// text becomes a chip once the profile arrives; a row that watches those
/// profiles rebuilds then, and nothing else does.
({Set<String> named, Set<String> addressed}) loadMentionProfiles(
  WidgetRef ref,
  List<List<String>> tags,
  Map<String, String> mentionNames,
) {
  final read = readMentionTags(tags);
  // Matched in any case, as [tagsAddress] and notifications match them, so a
  // name an uppercase `p` key notified doesn't draw as not notified. A
  // workflow's owner attribution names no one in the text.
  final addressed = {
    for (final tag in tags)
      if (tag.length >= 2 && tag[0] == 'p')
        if (tag[1].toLowerCase() case final pubkey
            when isMentionKey(pubkey) && tagsAddress(tags, pubkey))
          pubkey,
  };
  bool unnamed(String pubkey) =>
      mentionIdentityLinkName(pubkey, mentionNames[pubkey]) == null;
  requestLinkedProfiles(ref, [
    for (final pubkey in addressed)
      if (unnamed(pubkey)) pubkey,
    for (final pubkey in read.references)
      if (unnamed(pubkey)) pubkey,
  ]);
  // A named key whose name only a background lookup cached still gets its
  // verified name.
  final cache = ref.read(userCacheProvider.notifier);
  final seen = [
    for (final pubkey in {...addressed, ...read.references})
      if (!unnamed(pubkey) && cache.needsSeenTracking(pubkey)) pubkey,
  ];
  if (seen.isNotEmpty) {
    Future.microtask(() {
      if (ref.context.mounted) {
        ref.read(userCacheProvider.notifier).trackSeen(seen);
      }
    });
  }
  return (
    named: {...read.mentions, ...addressed, ...read.references},
    addressed: addressed,
  );
}
