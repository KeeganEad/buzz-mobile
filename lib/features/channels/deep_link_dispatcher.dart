import '../../shared/widgets/native_profile_sheet.dart';
import '../../shared/widgets/adaptive_conversation_pane.dart'
    show voiceNoteHeldNotice;
import 'package:buzz/shared/widgets/feedback_snackbar.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/agents/agents_surface.dart';
import '../../shared/deeplink/deep_link.dart';
import '../../shared/deeplink/pending_deep_link_provider.dart';
import '../../shared/share/pending_share.dart';
import '../../shared/drafts/compose_drafts_provider.dart';
import '../invites/invite_join_provider.dart';
import '../invites/invite_join_sheet.dart';
import 'channel.dart';
import 'channel_link_navigation.dart';
import 'channels_provider.dart';
import 'me/me_page.dart';
import 'package:buzz/shared/channels/open_channel_routes.dart';
import 'open_conversation.dart';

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
  bool _openingChannel = false;

  @override
  void initState() {
    super.initState();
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
        _maybeDispatch(ref.read(pendingDeepLinkProvider));
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<BuzzDeepLink?>(pendingDeepLinkProvider, (_, link) {
      _maybeDispatch(link);
    });
    return widget.child;
  }

  void _maybeDispatch(BuzzDeepLink? link) {
    if (link == null || _preparingInvite || _handlingOnboarding) return;
    if (_closingProfile || _openingChannel) return;
    if (_waitForLookup()) return;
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

    unawaited(_dispatchNavigableLink(link));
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

  // Home can change communities in place. A replacement dispatcher takes
  // the link in initState, otherwise recheck its community after the switch.
  Future<void> _afterCommunitySwitch(BuzzDeepLink link) async {
    await WidgetsBinding.instance.endOfFrame;
    if (mounted && identical(ref.read(pendingDeepLinkProvider), link)) {
      _maybeDispatch(link);
    }
  }

  Future<void> _dispatchNotificationLink(MessageDeepLink link) async {
    final preparation = await ref
        .read(pendingDeepLinkProvider.notifier)
        .prepareCommunity(link.communityId);
    if (!mounted || !identical(ref.read(pendingDeepLinkProvider), link)) return;
    switch (preparation) {
      case DeepLinkCommunityPreparation.ready:
        unawaited(_dispatchNavigableLink(link));
      case DeepLinkCommunityPreparation.switched:
        await _afterCommunitySwitch(link);
      case DeepLinkCommunityPreparation.unavailable:
        ref.read(pendingDeepLinkProvider.notifier).consume();
        ScaffoldMessenger.maybeOf(context)?.showFeedbackSnackBar(
          const SnackBar(content: Text('Community unavailable')),
          kind: ToastKind.error,
        );
      case DeepLinkCommunityPreparation.failed:
        ref.read(pendingDeepLinkProvider.notifier).consume();
        ScaffoldMessenger.maybeOf(context)?.showFeedbackSnackBar(
          const SnackBar(content: Text('Couldn’t open community')),
          kind: ToastKind.error,
        );
    }
  }

  Future<void> _dispatchShare(ShareDeepLink link) async {
    if (_preparingShare) return;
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
        unawaited(_dispatchNavigableLink(link));
      case DeepLinkCommunityPreparation.switched:
        await _afterCommunitySwitch(link);
      case DeepLinkCommunityPreparation.unavailable ||
          DeepLinkCommunityPreparation.failed ||
          null:
        _rejectShare(link);
        ref.read(pendingDeepLinkProvider.notifier).consume();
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

  // An in-app tap or Search can own the root dialog, including while
  // preparing a share. Leave the head in place until its turn to navigate.
  bool _waitForLookup() {
    final active = activeChannelLookup(context);
    if (active == null) return false;
    _openingChannel = true;
    unawaited(active.then((_) => _advanceAfterFrame()));
    return true;
  }

  Future<void> _advanceAfterFrame() async {
    await WidgetsBinding.instance.endOfFrame;
    _openingChannel = false;
    if (mounted) _maybeDispatch(ref.read(pendingDeepLinkProvider));
  }

  Future<void> _dispatchNavigableLink(BuzzDeepLink link) async {
    if (!widget.dispatchMessageLinks || _openingChannel || _waitForLookup()) {
      return;
    }
    final channelId = switch (link) {
      MessageDeepLink(:final channelId) => channelId,
      ChannelDeepLink(:final channelId) => channelId,
      ShareDeepLink() => _shares[link]!.target!.channelId,
      _ => throw StateError('unsupported navigable deep link: $link'),
    };
    // A second overlay would cover the first lookup. Finish this one and
    // let its destination register before dispatching the next arrival.
    _openingChannel = true;
    try {
      ref.read(pendingDeepLinkProvider.notifier).consume();
      if (reuseShownChannel(context, channelId, link)) return;
      final channel = await resolveChannelToOpen(
        context,
        channelId,
        onShareWithoutNavigation: link is ShareDeepLink
            ? (target, recording) {
                if (!mounted || !widget.dispatchMessageLinks) return;
                if (target == null) {
                  _rejectShare(link);
                } else {
                  ref
                      .read(channelsProvider.notifier)
                      .rememberLinkedChannel(target);
                  _deliverShare(target, link);
                  ScaffoldMessenger.maybeOf(context)?.showFeedbackSnackBar(
                    SnackBar(
                      content: Text(
                        recording
                            ? voiceNoteHeldNotice
                            : 'Open that conversation to finish sharing',
                      ),
                    ),
                    kind: recording ? ToastKind.error : ToastKind.generic,
                  );
                }
              }
            : null,
      );
      if (!mounted || !widget.dispatchMessageLinks) {
        if (link is ShareDeepLink && _shares.remove(link) != null) {
          unawaited(deletePendingShare(link.shareId));
        }
        return;
      }
      if (channel != null) {
        _pushChannel(channel, link);
      } else if (link is ShareDeepLink && _shares.remove(link) != null) {
        // Identity or community changed. Never hand the files to another account.
        unawaited(deletePendingShare(link.shareId));
        ScaffoldMessenger.maybeOf(context)?.showFeedbackSnackBar(
          const SnackBar(content: Text('Sharing interrupted. Share again.')),
          kind: ToastKind.error,
        );
      }
    } finally {
      await _advanceAfterFrame();
    }
  }

  void _deliverShare(Channel channel, ShareDeepLink link) {
    ref
        .read(composerShareInboxProvider.notifier)
        .deliver(composeDraftKey(channel.id), _shares.remove(link)!);
  }

  void _pushChannel(Channel channel, BuzzDeepLink link) {
    // A channel may have opened while metadata or an invite was resolving.
    if (reuseShownChannel(context, channel.id, link)) return;
    final navigator = Navigator.of(context);
    if (link is ShareDeepLink) {
      _deliverShare(channel, link);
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
          // Start loading the welcome channel while the invite is visible.
          ref.read(channelsProvider);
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
        if (mounted &&
            !consumed &&
            identical(ref.read(pendingDeepLinkProvider), link)) {
          ref.read(pendingDeepLinkProvider.notifier).consume();
          consumed = true;
        }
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
