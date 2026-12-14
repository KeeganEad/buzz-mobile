part of '../home_page.dart';

({
  HomeSide? side,
  bool Function(HomeSide?) changeSide,
  VoidCallback openLauncher,
})
_useVoiceHome(
  BuildContext context,
  WidgetRef ref,
  HomeVoiceNavigation? voiceNavigation,
  ConversationPaneController conversations,
  ConversationPaneController activityConversations, {
  required MobileTab currentTab,
  required bool Function(MobileTab) changeTab,
  required bool Function(_Intent) mayDisturb,
  required VoidCallback openSearch,
  required VoidCallback openSettings,
  required VoidCallback openInbox,
  required VoidCallback openAgents,
  required bool wide,
}) {
  final side = useState<HomeSide?>(null);
  useListenable(voiceNavigation?.raised);
  final selected = switch (currentTab) {
    MobileTab.activity => activityConversations.selectedId,
    MobileTab.messages => conversations.selectedId,
    _ => null,
  };
  voiceNavigation?.workspaceChannel = side.value == HomeSide.messages
      ? selected
      : null;
  voiceNavigation?.workspaceScreen = switch (side.value) {
    HomeSide.messages when selected != null => 'channel',
    HomeSide.messages =>
      currentTab == MobileTab.home ? 'feed' : currentTab.name,
    HomeSide.activity => 'activity',
    null => 'home',
  };
  bool changeSide(HomeSide? target) {
    if (!mayDisturb(const _Cover())) return false;
    if (target == HomeSide.messages && !changeTab(MobileTab.messages)) {
      return false;
    }
    side.value = target;
    return true;
  }

  void openAgentDestination(HomeCommand command) {
    if (!mayDisturb(const _Cover())) return;
    switch (command.destination) {
      case HomeDestination.home ||
          HomeDestination.messages ||
          HomeDestination.activity:
        if (voiceNavigation == null) {
          if (command.destination == HomeDestination.activity) openInbox();
          return;
        }
        Navigator.of(context).popUntil(
          (route) =>
              route.isFirst ||
              (route is ModalRoute &&
                  route.popDisposition == RoutePopDisposition.doNotPop),
        );
        if (command.destination == HomeDestination.messages &&
            !changeTab(MobileTab.messages)) {
          return;
        }
        side.value = switch (command.destination) {
          HomeDestination.messages => HomeSide.messages,
          HomeDestination.activity => HomeSide.activity,
          _ => null,
        };
      case HomeDestination.back:
        final navigator = Navigator.of(context);
        if (navigator.canPop()) {
          unawaited(navigator.maybePop());
        } else if (side.value == HomeSide.messages &&
            conversations.selectedId != null &&
            !wide) {
          if (mayDisturb(_Show(conversations, null))) conversations.clear();
        } else {
          side.value = null;
        }
      case HomeDestination.agents:
        if (command.query case final name?) {
          unawaited(showAgents(context, initialAgent: name));
        } else {
          openAgents();
        }
      case HomeDestination.search:
        openSearch();
      case HomeDestination.settings:
        openSettings();
      case HomeDestination.profile:
        if (ref.read(myPubkeyProvider) case final pubkey?) {
          unawaited(showUserProfileSheet(context, pubkey));
        }
      case HomeDestination.channel || HomeDestination.message:
        if (command.query case final target?) {
          final message = command.destination == HomeDestination.message
              ? parseMessageDeepLink(Uri.parse(target))
              : null;
          if (command.destination == HomeDestination.message &&
              message == null) {
            return;
          }
          final channel = ref
              .read(channelsProvider.notifier)
              .channelById(message?.channelId ?? target);
          if (channel != null) {
            unawaited(
              openConversationPane(
                context,
                channel.id,
                (_) => ChannelDetailPage(
                  channel: channel,
                  initialMessageId: message?.messageId,
                  initialThreadRootId: message?.threadRootId,
                ),
                reopen: message != null,
              ),
            );
          }
        }
    }
  }

  Future<String> openOnPhone(
    String destination,
    String? target,
    bool Function() current,
  ) async {
    final nav = voiceNavigation;
    if (nav == null || !current() || !context.mounted) return 'unavailable';
    if (!mayDisturb(const _Cover())) return 'blocked';
    final navigator = Navigator.of(context);
    final origin = nav.topRoute;
    final oldSide = side.value;
    final oldChannel = conversations.selectedId;
    bool unchanged() =>
        current() &&
        context.mounted &&
        origin == nav.topRoute &&
        oldSide == side.value &&
        oldChannel == conversations.selectedId;
    final command = destination == 'agent'
        ? HomeDestination.agents
        : HomeDestination.values.asNameMap()[destination];
    if (command == null ||
        ((target != null) !=
            const {'agent', 'channel', 'message'}.contains(destination))) {
      return 'unavailable';
    }
    if (destination == 'agent') {
      final result = Completer<String>();
      unawaited(
        showAgents(
          context,
          initialAgent: target,
          mayOpenInitialAgent: () => current() && !result.isCompleted,
          onInitialAgentResult: (status) {
            if (!result.isCompleted) result.complete(status);
          },
        ).whenComplete(() {
          if (!result.isCompleted) result.complete('unavailable');
        }),
      );
      return result.future;
    }
    if (command == HomeDestination.channel ||
        command == HomeDestination.message) {
      final uri = Uri.tryParse(
        command == HomeDestination.channel ? 'buzz://channel/$target' : target!,
      );
      final message = uri == null ? null : parseMessageDeepLink(uri);
      final channelId =
          (uri == null ? null : parseChannelDeepLink(uri)?.channelId) ??
          message?.channelId;
      if (channelId == null ||
          (command == HomeDestination.message && message == null)) {
        return 'unavailable';
      }
      final channels = ref.read(channelsProvider.notifier);
      final channel =
          channels.channelById(channelId) ??
          await channels.fetchOpenChannel(channelId);
      if (!unchanged()) return 'screen_changed';
      if (channel == null ||
          ((channel.isPrivate || channel.isDm) && !channel.isMember)) {
        return 'unavailable';
      }
      final route = MaterialPageRoute<void>(
        builder: (_) => ChannelDetailPage(
          channel: channel,
          initialMessageId: message?.messageId,
          initialThreadRootId: message?.threadRootId,
        ),
      );
      unawaited(navigator.push(route));
      await WidgetsBinding.instance.endOfFrame;
      if (!current() || !route.isCurrent || route.subtreeContext == null) {
        return 'screen_changed';
      }
      // The timeline loads its linked event independently of presenting the channel.
      return message == null ? 'opened' : 'conversation_opened';
    }
    if (command == HomeDestination.home ||
        command == HomeDestination.messages ||
        command == HomeDestination.activity) {
      final trail = ref.read(diagnosticScreenTrailProvider);
      while (nav.topRoute?.isFirst == false) {
        final host = nav.topRoute!;
        final page = trail.visiblePageOf(host);
        if (!page.isCurrent || page.popDisposition != RoutePopDisposition.pop) {
          return 'blocked';
        }
        await page.navigator!.maybePop();
        if (!current() || !context.mounted || page.isCurrent) {
          return 'blocked';
        }
        if (page != host) {
          // The parent can pop once the sheet has left and NavigatorPopHandler rebuilds.
          final revealed = trail.visiblePageOf(host);
          await page.completed;
          await WidgetsBinding.instance.endOfFrame;
          if (!current() ||
              !context.mounted ||
              nav.topRoute != host ||
              trail.visiblePageOf(host) != revealed) {
            return 'screen_changed';
          }
        }
      }
      if (command == HomeDestination.messages) {
        if (!mayDisturb(_Show(conversations, null)) ||
            !changeTab(MobileTab.messages)) {
          return 'blocked';
        }
        conversations.clear();
      }
      side.value = switch (command) {
        HomeDestination.messages => HomeSide.messages,
        HomeDestination.activity => HomeSide.activity,
        _ => null,
      };
      await WidgetsBinding.instance.endOfFrame;
      return current() &&
              nav.topRoute?.isFirst == true &&
              nav.workspaceScreen == destination
          ? 'opened'
          : 'blocked';
    }
    if (command == HomeDestination.back) {
      final oldScreen = nav.screen(ref);
      if (origin?.isFirst == false) {
        await navigator.maybePop();
      } else if (side.value == HomeSide.messages &&
          oldChannel != null &&
          !wide) {
        if (!mayDisturb(_Show(conversations, null))) return 'blocked';
        conversations.clear();
      } else if (side.value != null) {
        side.value = null;
      }
      await WidgetsBinding.instance.endOfFrame;
      return current() &&
              (origin != nav.topRoute || oldScreen != nav.screen(ref))
          ? 'opened'
          : 'blocked';
    }
    openAgentDestination((destination: command, query: null));
    await WidgetsBinding.instance.endOfFrame;
    return current() && nav.topRoute != origin && nav.screen(ref) == destination
        ? 'opened'
        : 'unavailable';
  }

  useEffect(() {
    voiceNavigation?.onPhoneOpen = openOnPhone;
    voiceNavigation?.onNavigate = openAgentDestination;
    return () {
      voiceNavigation?.onNavigate = null;
      voiceNavigation?.onPhoneOpen = null;
    };
  });

  final pendingLink = voiceNavigation == null
      ? null
      : ref.watch(pendingDeepLinkProvider);
  final shortcut = useValueListenable(pendingHomeScreenShortcut);
  useEffect(() {
    if (voiceNavigation != null &&
        (pendingLink is ChannelDeepLink ||
            pendingLink is MessageDeepLink ||
            shortcut != null)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.mounted) changeSide(HomeSide.messages);
      });
    }
    return null;
  }, [pendingLink, shortcut, voiceNavigation]);

  Future<void> openHomeLauncher() async {
    final openedCommunity = ref.read(activeCommunityProvider).value?.id;
    await Navigator.of(context).push(
      HomeBriefingRoute(
        initial: false,
        reducedMotion: MediaQuery.disableAnimationsOf(context),
        onNavigate: (command) {
          if (!context.mounted ||
              ref.read(activeCommunityProvider).value?.id != openedCommunity) {
            return;
          }
          openAgentDestination(command);
        },
      ),
    );
  }

  return (
    side: side.value,
    changeSide: changeSide,
    openLauncher: openHomeLauncher,
  );
}
