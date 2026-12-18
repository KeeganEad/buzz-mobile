import '../../shared/widgets/native_profile_sheet.dart';
import 'package:buzz/shared/widgets/feedback_snackbar.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/agents/agents_surface.dart';
import '../../shared/deeplink/deep_link.dart';
import '../../shared/deeplink/pending_deep_link_provider.dart';
import '../../shared/relay/relay.dart';
import '../../shared/share/pending_share.dart';
import '../../shared/drafts/compose_drafts_provider.dart';
import '../invites/invite_join_provider.dart';
import '../invites/invite_join_sheet.dart';
import 'channel.dart';
import 'channel_detail_page.dart';
import 'channels_provider.dart';
import 'me/me_page.dart';
import 'package:buzz/shared/channels/open_channel_routes.dart';
import '../../shared/widgets/app_route_observer.dart';
import 'open_conversation.dart';

/// Routes pending `buzz://message` deep links into the channel view.
///
/// Wraps the authenticated home subtree. Whenever a parsed link is parked in
/// [pendingDeepLinkProvider] and the channel list is available, this pushes
/// the target [ChannelDetailPage] on the enclosing [Navigator]. Links are
/// held (not dropped) while channels are still loading, so cold-start links
/// dispatch as soon as the first channel fetch completes.
typedef DeepLinkDestinationBuilder =
    Widget Function(Channel channel, BuzzDeepLink link);

class DeepLinkDispatcher extends ConsumerStatefulWidget {
  final Widget child;
  final DeepLinkDestinationBuilder? destinationBuilder;
  final bool dispatchMessageLinks;

  /// App composition handles account onboarding without feature imports here.
  /// Return true only after the destination has retained the link durably.
  final Future<bool> Function(BuildContext, BuzzDeepLink)? onboardingHandler;

  const DeepLinkDispatcher({
    super.key,
    required this.child,
    this.destinationBuilder,
    this.dispatchMessageLinks = true,
    this.onboardingHandler,
  });

  @override
  ConsumerState<DeepLinkDispatcher> createState() => _DeepLinkDispatcherState();
}

class _DeepLinkDispatcherState extends ConsumerState<DeepLinkDispatcher> {
  bool _closingProfile = false;
  bool _preparingInvite = false;
  bool _preparingShare = false;

  /// Manifests of share links, read once the link reaches dispatch.
  final Map<ShareDeepLink, PendingShare> _shares = {};
  bool _handlingOnboarding = false;
  bool _resolvingLink = false;
  bool _openingChannel = false;
  bool _lookupInterrupted = false;
  ProviderSubscription<SessionState>? _session;

  // A link whose channel's membership the list couldn't check waits under a
  // notice until the list read's retry answers ([ChannelsNotifier.
  // membershipOf]), rather than being reported gone. The notice's Cancel,
  // sign-out, a community switch, a later link, or any navigation drops it.
  BuzzDeepLink? _parked;
  MembershipWait? _membershipWait;
  ScaffoldFeatureController<MaterialBanner, MaterialBannerClosedReason>?
  _waitingNotice;

  @override
  void initState() {
    super.initState();
    appRouteObserver.addNavigationListener(_onNavigation);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _maybeDispatch(ref.read(pendingDeepLinkProvider));
    });
  }

  @override
  void didUpdateWidget(DeepLinkDispatcher oldWidget) {
    super.didUpdateWidget(oldWidget);
    // A link parked while dispatch was off waits for this, not a new event.
    if (widget.dispatchMessageLinks && !oldWidget.dispatchMessageLinks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final pending = ref.read(pendingDeepLinkProvider);
        // A link whose wait was answered while dispatch was off follows the
        // list as it is now.
        if (pending != null &&
            identical(_parked, pending) &&
            _membershipWait == null) {
          _resumeWaited(pending);
          return;
        }
        _maybeDispatch(pending);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    // Re-evaluate dispatch when either a new link arrives or channels load.
    ref.listen<BuzzDeepLink?>(pendingDeepLinkProvider, (previous, link) {
      if (identical(previous, link)) {
        // Another link is queued behind this one.
        if (link != null && identical(_parked, link)) {
          _dropParked(link: link, discard: false);
        }
        return;
      }
      if (_parked != null && !identical(_parked, link)) _unpark();
      _maybeDispatch(link);
    });
    ref.listen(relayConfigProvider, (_, _) => _dropParked(discard: false));
    // Signing out discards a waiting share's items: they shouldn't outlive
    // the account that was going to send them.
    ref.listen(myPubkeyProvider, (_, _) => _dropParked(discard: true));
    if (widget.dispatchMessageLinks) {
      ref.listen<AsyncValue<List<Channel>>>(channelsProvider, (_, _) {
        _maybeDispatch(ref.read(pendingDeepLinkProvider));
      });
    }

    return widget.child;
  }

  void _maybeDispatch(BuzzDeepLink? link) {
    if (link == null || _preparingInvite || _handlingOnboarding) return;
    if (_closingProfile) return;
    final dismissal = dismissNativeProfilesForNavigation();
    if (dismissal != null) {
      _closingProfile = true;
      unawaited(
        dismissal.whenComplete(() {
          _closingProfile = false;
          if (mounted) _maybeDispatch(ref.read(pendingDeepLinkProvider));
        }),
      );
      return;
    }
    if (link is AgentCreationDeepLink) {
      // Held until signed in and the community is hydrated.
      if (!widget.dispatchMessageLinks) return;
      unawaited(_dispatchAgentCreation(link));
      return;
    }
    if (widget.onboardingHandler != null &&
        (link is InviteDeepLink ||
            link is NostrBindDeepLink ||
            link is AddCommunityDeepLink)) {
      unawaited(_dispatchOnboarding(link));
      return;
    }
    if (link is InviteDeepLink) {
      _maybeDispatchInvite(link);
      return;
    }
    if (link is ShareDeepLink) {
      if (widget.dispatchMessageLinks) unawaited(_dispatchShare(link));
      return;
    }
    if ((link is! MessageDeepLink && link is! ChannelDeepLink) ||
        !widget.dispatchMessageLinks) {
      return;
    }
    if (link is MessageDeepLink) {
      unawaited(_dispatchNotificationLink(link));
      return;
    }

    _dispatchNavigableLink(link);
  }

  Future<void> _dispatchAgentCreation(AgentCreationDeepLink link) async {
    _handlingOnboarding = true;
    try {
      final handler = ref.read(agentCreationSurfaceProvider);
      if (handler == null) {
        ScaffoldMessenger.maybeOf(context)?.showFeedbackSnackBar(
          const SnackBar(
            content: Text('Agent creation is unavailable in this build.'),
          ),
          kind: ToastKind.error,
        );
      } else {
        await handler(context, link);
      }
    } catch (error) {
      debugPrint('deep-link: agent draft failed: $error');
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showFeedbackSnackBar(
          const SnackBar(
            content: Text('Couldn’t open this agent card. Reopen the link.'),
          ),
          kind: ToastKind.error,
        );
      }
    } finally {
      if (mounted) {
        if (ref.read(pendingDeepLinkProvider) == link) {
          ref.read(pendingDeepLinkProvider.notifier).consume();
        }
        _handlingOnboarding = false;
        _maybeDispatch(ref.read(pendingDeepLinkProvider));
      }
    }
  }

  Future<void> _dispatchOnboarding(BuzzDeepLink link) async {
    _handlingOnboarding = true;
    var consumed = false;
    try {
      final handled = await widget.onboardingHandler!(context, link);
      if (!mounted) return;
      if (handled) {
        if (ref.read(pendingDeepLinkProvider) == link) {
          ref.read(pendingDeepLinkProvider.notifier).consume();
          consumed = true;
        }
      } else if (link is InviteDeepLink) {
        _maybeDispatchInvite(link);
      } else if (ref.read(pendingDeepLinkProvider) == link) {
        // No fallback owns this link. It must not block later entry attempts.
        ref.read(pendingDeepLinkProvider.notifier).consume();
        consumed = true;
      }
    } catch (_) {
      if (mounted) {
        if (ref.read(pendingDeepLinkProvider) == link) {
          ref.read(pendingDeepLinkProvider.notifier).consume();
          consumed = true;
        }
        ScaffoldMessenger.maybeOf(context)?.showFeedbackSnackBar(
          const SnackBar(
            content: Text('Couldn’t open setup. Reopen the link.'),
          ),
          kind: ToastKind.error,
        );
      }
    } finally {
      _handlingOnboarding = false;
      if (mounted && (consumed || ref.read(pendingDeepLinkProvider) != link)) {
        _maybeDispatch(ref.read(pendingDeepLinkProvider));
      }
    }
  }

  Future<void> _dispatchNotificationLink(MessageDeepLink link) async {
    final preparation = await ref
        .read(pendingDeepLinkProvider.notifier)
        .prepareCommunity(link.communityId);
    if (!mounted || !identical(ref.read(pendingDeepLinkProvider), link)) return;
    switch (preparation) {
      case DeepLinkCommunityPreparation.ready:
        _dispatchNavigableLink(link);
      case DeepLinkCommunityPreparation.switched:
        // The community-scoped app subtree remounts and consumes the parked
        // target after its channels load.
        return;
      case DeepLinkCommunityPreparation.unavailable:
        ref.read(pendingDeepLinkProvider.notifier).consume();
        ScaffoldMessenger.maybeOf(context)?.showFeedbackSnackBar(
          const SnackBar(content: Text('Community unavailable')),
          kind: ToastKind.error,
        );
      case DeepLinkCommunityPreparation.failed:
        ScaffoldMessenger.maybeOf(context)?.showFeedbackSnackBar(
          const SnackBar(content: Text('Couldn’t open community')),
          kind: ToastKind.error,
        );
    }
  }

  Future<void> _dispatchShare(ShareDeepLink link) async {
    if (_preparingShare || _resolvingLink) return;
    _preparingShare = true;
    DeepLinkCommunityPreparation? preparation;
    try {
      final share = _shares[link] ??= await loadPendingShare(link.shareId);
      final target = share.target;
      if (target != null) {
        preparation = await ref
            .read(pendingDeepLinkProvider.notifier)
            .prepareCommunity(target.communityId);
      }
    } catch (error) {
      debugPrint('share: ${link.shareId} unavailable: $error');
    } finally {
      _preparingShare = false;
    }
    if (!mounted || ref.read(pendingDeepLinkProvider) != link) return;
    final share = _shares[link];
    if (share == null) {
      ref.read(pendingDeepLinkProvider.notifier).consume();
      _rejectShare(link);
      _maybeDispatch(ref.read(pendingDeepLinkProvider));
      return;
    }
    if (share.target == null) {
      ref.read(pendingDeepLinkProvider.notifier).consume();
      _shares.remove(link);
      ref
          .read(composerShareInboxProvider.notifier)
          .deliver(composeDraftKey(newSoloComposerKey), share);
      // Completes only when the chat closes; later links needn't wait.
      unawaited(openNewSoloChat(context, ref));
      _maybeDispatch(ref.read(pendingDeepLinkProvider));
      return;
    }
    switch (preparation) {
      case DeepLinkCommunityPreparation.ready:
        _dispatchNavigableLink(link);
      case DeepLinkCommunityPreparation.switched:
        // The community-scoped subtree remounts and dispatches the link again.
        return;
      case DeepLinkCommunityPreparation.unavailable:
        ref.read(pendingDeepLinkProvider.notifier).consume();
        _rejectShare(link);
        _maybeDispatch(ref.read(pendingDeepLinkProvider));
      case DeepLinkCommunityPreparation.failed || null:
        ScaffoldMessenger.maybeOf(context)?.showFeedbackSnackBar(
          const SnackBar(content: Text('Couldn’t open community')),
          kind: ToastKind.error,
        );
    }
  }

  /// Reports a share whose items or conversation can't be opened, and drops
  /// its copied items.
  void _rejectShare(ShareDeepLink link) {
    _shares.remove(link);
    unawaited(deletePendingShare(link.shareId));
    ScaffoldMessenger.maybeOf(context)?.showFeedbackSnackBar(
      const SnackBar(content: Text('That conversation isn’t available')),
      kind: ToastKind.error,
    );
  }

  void _dispatchNavigableLink(BuzzDeepLink link) {
    if (_resolvingLink || _openingChannel || !widget.dispatchMessageLinks) {
      return;
    }
    final channelId = switch (link) {
      MessageDeepLink(:final channelId) => channelId,
      ChannelDeepLink(:final channelId) => channelId,
      ShareDeepLink() => _shares[link]!.target!.channelId,
      _ => throw StateError('unsupported navigable deep link: $link'),
    };
    // Waiting on the list's answer ([_wait]); a list change doesn't settle it.
    if (identical(_parked, link)) return;
    final channels = ref.read(channelsProvider).asData?.value;
    // Cached channels stay usable while the session reconnects.
    final listed = channels?.where((c) => c.id == channelId).firstOrNull;
    // Before reusing a shown conversation too: a directory preview of an
    // unsettled channel waits; a kept member row is reused at once.
    if (channels != null &&
        ref
            .read(channelsProvider.notifier)
            .awaitsMembership(channelId, listed)) {
      _wait(link, channelId);
      return;
    }
    if (_reuseShownChannel(channelId, link)) {
      ref.read(pendingDeepLinkProvider.notifier).consume();
      return;
    }
    // Channels not loaded yet — keep the link parked; the channelsProvider
    // listener re-attempts once data arrives.
    if (channels == null) return;
    if (listed != null) {
      _pushChannel(listed, link);
      ref.read(pendingDeepLinkProvider.notifier).consume();
      return;
    }
    // Keep the link parked; the session listener re-attempts on connect.
    if (_watchSession().status != SessionStatus.connected) return;
    unawaited(_fetchAndPush(link, channelId));
  }

  /// An unlisted channel's lookup needs an authenticated session. A drop
  /// cancels a running lookup; a connect retries the parked link.
  SessionState _watchSession() {
    _session ??= ref.listenManual<SessionState>(relaySessionProvider, (
      previous,
      next,
    ) {
      if (next.status != SessionStatus.connected) {
        if (_resolvingLink) _lookupInterrupted = true;
        return;
      }
      if (previous?.status != SessionStatus.connected) {
        _maybeDispatch(ref.read(pendingDeepLinkProvider));
      }
    });
    return _session!.read();
  }

  Future<void> _fetchAndPush(BuzzDeepLink link, String channelId) async {
    _resolvingLink = true;
    _lookupInterrupted = false;
    Channel? channel;
    Object? failure;
    var wait = false;
    var joinedWithoutRow = false;
    try {
      final notifier = ref.read(channelsProvider.notifier);
      // The cached list can predate a channel the link names, such as a DM
      // someone started while the app was closed, whose notification opened
      // it. Membership reads first, since only they list private channels.
      // Only memberships are needed, so listed channels' latest messages are
      // not read again; a newly listed one still gets its latest message.
      final members = await notifier.fetchFresh(fetchLastMessage: false);
      channel = members.where((c) => c.id == channelId).firstOrNull;
      wait = notifier.awaitsMembership(channelId, channel);
      joinedWithoutRow =
          notifier.membershipOf(channelId) == Membership.joined &&
          !(channel?.isMember ?? false);
      if (!wait && !joinedWithoutRow) {
        channel ??= await notifier.fetchOpenChannel(channelId);
      }
    } catch (error) {
      failure = error;
    } finally {
      _resolvingLink = false;
    }
    // Dispatch can turn off during the lookup (hosted setup is showing).
    // Keep the link parked; didUpdateWidget re-dispatches when it turns on.
    if (!mounted || !widget.dispatchMessageLinks) return;
    if (ref.read(pendingDeepLinkProvider) != link) {
      // The guard above held back whatever replaced this link meanwhile.
      _maybeDispatch(ref.read(pendingDeepLinkProvider));
      return;
    }
    // The list couldn't answer for this membership yet: wait for it.
    if (wait) {
      _wait(link, channelId);
      return;
    }
    // Joined, but its row can't be read even after the list's retry.
    if (joinedWithoutRow && failure == null) {
      _failOpen(link);
      return;
    }
    if (failure is StaleChannelRefresh) {
      // A newer list request, such as the one a cold start makes on connect,
      // owns the refresh. Retry against its list instead of dropping the link.
      _maybeDispatch(link);
      return;
    }
    if (failure != null) {
      final connected = _watchSession().status == SessionStatus.connected;
      if (!connected || _lookupInterrupted) {
        // The session dropped and cancelled the lookup. Keep the link: retry
        // now if it is already back, else the session listener retries.
        if (connected) _maybeDispatch(link);
        return;
      }
    }
    if (channel != null) {
      _pushChannel(channel, link);
      ref.read(pendingDeepLinkProvider.notifier).consume();
      return;
    }
    ref.read(pendingDeepLinkProvider.notifier).consume();
    if (link is ShareDeepLink) {
      debugPrint('share: channel $channelId unavailable: $failure');
      _rejectShare(link);
      return;
    }
    if (failure != null) {
      debugPrint('deep-link: channel $channelId lookup failed: $failure');
      ScaffoldMessenger.maybeOf(context)?.showFeedbackSnackBar(
        const SnackBar(content: Text('Could not open the conversation')),
        kind: ToastKind.error,
      );
    } else {
      debugPrint(
        'deep-link: channel $channelId not found in workspace; dropping link',
      );
      ScaffoldMessenger.maybeOf(context)?.showFeedbackSnackBar(
        const SnackBar(content: Text('Conversation not found here')),
        kind: ToastKind.error,
      );
    }
  }

  /// Parks [link] under the waiting notice until the list settles
  /// [channelId]'s membership, then follows the answer before any row or
  /// metadata fallback: removed is reported, joined opens the published row,
  /// and no answer (not named) takes the ordinary path.
  void _wait(BuzzDeepLink link, String channelId) {
    _park(link);
    final wait = ref
        .read(channelsProvider.notifier)
        .settledMembership(channelId);
    _membershipWait = wait;
    unawaited(
      wait.future.then((membership) {
        // Dropped meanwhile ([_unpark] cancels the wait).
        if (!mounted || !identical(_membershipWait, wait)) return;
        _membershipWait = null;
        // Hosted setup is showing. The link stays waited, with its notice
        // and Cancel, but this answer isn't kept: when dispatch resumes, the
        // link follows the list as it is then ([_resumeWaited]).
        if (!widget.dispatchMessageLinks) return;
        _settle(link, channelId, membership);
      }),
    );
  }

  /// Follows the published membership for a waited [link] once dispatch
  /// resumes: waits again while it is unsettled, else settles on it.
  void _resumeWaited(BuzzDeepLink link) {
    final channelId = switch (link) {
      MessageDeepLink(:final channelId) => channelId,
      ChannelDeepLink(:final channelId) => channelId,
      ShareDeepLink() => _shares[link]?.target?.channelId,
      _ => null,
    };
    if (channelId == null) {
      _unpark();
      _maybeDispatch(link);
      return;
    }
    final membership = ref
        .read(channelsProvider.notifier)
        .membershipOf(channelId);
    if (membership == Membership.unconfirmed) {
      _wait(link, channelId);
      return;
    }
    _settle(link, channelId, membership);
  }

  /// Follows a settled [membership] for a parked [link], unless it was
  /// dropped or another link took its place.
  void _settle(BuzzDeepLink link, String channelId, Membership? membership) {
    if (!identical(_parked, link) ||
        !identical(ref.read(pendingDeepLinkProvider), link)) {
      return;
    }
    // Settled: the push below isn't the user leaving the wait.
    _unpark();
    final row = ref
        .read(channelsProvider)
        .asData
        ?.value
        .where((c) => c.id == channelId && c.isMember)
        .firstOrNull;
    switch (membership) {
      case Membership.removed:
        ref.read(pendingDeepLinkProvider.notifier).consume();
        _reportRemoved(link);
      case Membership.joined when row != null:
        _pushChannel(row, link);
        ref.read(pendingDeepLinkProvider.notifier).consume();
      case Membership.joined:
        _failOpen(link);
      default:
        _dispatchNavigableLink(link);
    }
  }

  /// Consumes [link] to a channel the user is in but whose row can't be read,
  /// with feedback they can retry from: never "not found". A share keeps its
  /// items until that is dismissed.
  void _failOpen(BuzzDeepLink link) {
    ref.read(pendingDeepLinkProvider.notifier).consume();
    if (link is ShareDeepLink) {
      _shares.remove(link);
      _keepUntilDismissed(link, 'Could not open the conversation');
      return;
    }
    ScaffoldMessenger.maybeOf(context)?.showFeedbackSnackBar(
      const SnackBar(content: Text('Could not open the conversation')),
      kind: ToastKind.error,
    );
  }

  /// Reports a waited-for channel the user isn't a member of. A share's items
  /// are kept until the user has seen why ([_keepUntilDismissed]).
  void _reportRemoved(BuzzDeepLink link) {
    if (link is ShareDeepLink) {
      _shares.remove(link);
      _keepUntilDismissed(link, 'Conversation not found here');
      return;
    }
    ScaffoldMessenger.maybeOf(context)?.showFeedbackSnackBar(
      const SnackBar(content: Text('Conversation not found here')),
      kind: ToastKind.error,
    );
  }

  /// Tells the user a share wasn't delivered ([message]) and deletes its
  /// staged items once they dismiss that, so none are left behind untracked.
  void _keepUntilDismissed(ShareDeepLink link, String message) {
    final notice = ScaffoldMessenger.maybeOf(context)?.showFeedbackSnackBar(
      SnackBar(
        content: Text(message),
        duration: const Duration(days: 1),
        action: SnackBarAction(label: 'Dismiss', onPressed: () {}),
      ),
      kind: ToastKind.error,
    );
    void drop() => unawaited(deletePendingShare(link.shareId));
    if (notice == null) {
      drop();
    } else {
      unawaited(notice.closed.then((_) => drop()));
    }
  }

  /// Any page navigation while a link waits means the user went elsewhere.
  void _onNavigation() {
    if (_parked != null) _dropParked(discard: false);
  }

  void _park(BuzzDeepLink link) {
    if (identical(_parked, link)) return;
    _unpark();
    _parked = link;
    final notice = ScaffoldMessenger.maybeOf(context)?.showMaterialBanner(
      MaterialBanner(
        content: const Text('Opening conversation…'),
        actions: [
          TextButton(
            onPressed: () => _dropParked(link: link, discard: true),
            child: const Text('Cancel'),
          ),
        ],
      ),
    );
    _waitingNotice = notice;
    unawaited(
      notice?.closed.then((_) {
        if (identical(_waitingNotice, notice)) _waitingNotice = null;
      }),
    );
  }

  void _unpark() {
    _parked = null;
    _membershipWait?.cancel();
    _membershipWait = null;
    final notice = _waitingNotice;
    _waitingNotice = null;
    notice?.close();
  }

  /// Stops waiting for the parked link ([link] only, when given) and consumes
  /// it, so the next link dispatches. A share's staged items are deleted at
  /// once when [discard]ed (Cancel, sign-out); otherwise the user is told the
  /// share wasn't sent, and they go once that is dismissed.
  void _dropParked({BuzzDeepLink? link, required bool discard}) {
    final parked = _parked;
    if (parked == null || (link != null && !identical(parked, link))) return;
    _unpark();
    if (!mounted || !identical(ref.read(pendingDeepLinkProvider), parked)) {
      return;
    }
    if (parked is ShareDeepLink) {
      _shares.remove(parked);
      if (discard) {
        unawaited(deletePendingShare(parked.shareId));
      } else {
        _keepUntilDismissed(parked, 'Share not sent');
      }
    }
    ref.read(pendingDeepLinkProvider.notifier).consume();
  }

  @override
  void dispose() {
    appRouteObserver.removeNavigationListener(_onNavigation);
    _membershipWait?.cancel();
    final notice = _waitingNotice;
    _waitingNotice = null;
    notice?.close();
    super.dispose();
  }

  bool _reuseShownChannel(String channelId, BuzzDeepLink link) {
    if (link is! ChannelDeepLink && link is! MessageDeepLink) return false;
    final open = ref
        .read(openChannelRoutesProvider)
        .latest(channelId, shownOn: Navigator.of(context));
    if (open == null) return false;
    if (link is MessageDeepLink) {
      // An earlier target still being placed keeps this page; the new one
      // gets its own, as before reuse.
      if (open.pendingTarget?.placed == false) return false;
      open.messageTarget.value = ChannelMessageTarget(
        link.messageId,
        link.threadRootId,
      );
    }
    return true;
  }

  void _pushChannel(Channel channel, BuzzDeepLink link) {
    // A channel may have opened while metadata or an invite was resolving.
    if (_reuseShownChannel(channel.id, link)) return;
    final navigator = Navigator.of(context);
    if (link is ShareDeepLink) {
      ref
          .read(composerShareInboxProvider.notifier)
          .deliver(composeDraftKey(channel.id), _shares.remove(link)!);
      // A page already open for the conversation keeps the draft and its
      // attachments with one composer. Nothing covering it is closed, since
      // that could discard another draft; its composer takes the share once
      // the person goes back to it.
      final open = ref.read(openChannelRoutesProvider).latest(channel.id);
      if (open != null) {
        if (!isOpenChannelShown(open.route, navigator)) {
          ScaffoldMessenger.maybeOf(context)?.showFeedbackSnackBar(
            const SnackBar(
              content: Text('Go back to that conversation to finish sharing'),
            ),
            kind: ToastKind.generic,
          );
        }
        return;
      }
    }
    final destination = widget.destinationBuilder;
    if (destination != null) {
      navigator.push(
        MaterialPageRoute<void>(builder: (_) => destination(channel, link)),
      );
      return;
    }
    // A link to a conversation that is already open returns to it.
    unawaited(
      openConversation(
        context,
        ConversationTarget(
          channel: channel,
          messageId: link is MessageDeepLink ? link.messageId : null,
          threadRootId: link is MessageDeepLink ? link.threadRootId : null,
        ),
        usePane: false,
      ),
    );
    // A queued link can dispatch during consume(), before this route has
    // mounted and registered. Resume after the destination gets that frame.
    _openingChannel = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _openingChannel = false;
      _maybeDispatch(ref.read(pendingDeepLinkProvider));
    });
  }

  void _maybeDispatchInvite(InviteDeepLink link) {
    if (_preparingInvite) return;
    _preparingInvite = true;
    final navigatorContext = context;
    final messenger = ScaffoldMessenger.maybeOf(context);
    Future.microtask(() async {
      var consumed = false;
      try {
        await ref.read(inviteJoinProvider.notifier).prepare(link);
        ref.read(pendingDeepLinkProvider.notifier).consume();
        consumed = true;
        if (!navigatorContext.mounted) return;
        final inviteState = ref.read(inviteJoinProvider);
        final status = inviteState.status;
        if (status == InviteJoinStatus.confirming ||
            inviteState.isStarterSetupRecovery) {
          final sheet = showInviteJoinSheet(navigatorContext);
          if (status == InviteJoinStatus.claiming &&
              inviteState.isStarterSetupRecovery) {
            unawaited(
              ref.read(inviteJoinProvider.notifier).startStarterSetupRecovery(),
            );
          }
          final shouldFocusStarter = await sheet;
          final focusChannelId = ref.read(inviteJoinProvider).focusChannelId;
          if (shouldFocusStarter == true &&
              focusChannelId != null &&
              ref.read(pendingDeepLinkProvider) == null &&
              navigatorContext.mounted) {
            final channels = ref.read(channelsProvider).asData?.value;
            final channel = channels
                ?.where((candidate) => candidate.id == focusChannelId)
                .firstOrNull;
            if (channel != null) {
              _pushChannel(channel, ChannelDeepLink(channelId: focusChannelId));
            }
          }
        } else if (status == InviteJoinStatus.switchedExisting) {
          messenger?.showFeedbackSnackBar(
            const SnackBar(content: Text('Community switched')),
            kind: ToastKind.generic,
          );
        }
      } catch (error) {
        debugPrint('deep-link: failed to prepare invite: $error');
        if (navigatorContext.mounted) {
          messenger?.showFeedbackSnackBar(
            const SnackBar(
              content: Text('Couldn’t open invite. Reopen the link.'),
            ),
            kind: ToastKind.error,
          );
        }
      } finally {
        _preparingInvite = false;
        if (mounted && consumed) {
          _maybeDispatch(ref.read(pendingDeepLinkProvider));
        }
      }
    });
  }
}
