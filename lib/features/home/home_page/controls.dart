part of '../home_page.dart';

/// Home-owned keys for the feed header's native views. The feed is keyed by
/// community, so it starts over when its community loads after Home shows;
/// its header keeps these keys instead, because re-creating its native views
/// can empty iOS's accessibility tree. A switch between communities still
/// re-creates them: Home tears the feed down for a frame first.
class _FeedHeaderKeys {
  final bar = GlobalKey();
  final _inboxOptions = GlobalKey();
  final _profile = GlobalKey();
  final _search = GlobalKey();
  final _group = GlobalKey();

  /// The header's actions, joined into pills first so each pill keeps one
  /// key and stays one native view.
  List<Widget> actions({
    required Widget Function()? inboxOptions,
    required Widget Function()? profile,
    required Widget Function()? search,
  }) {
    final keys = Map<Widget, GlobalKey>.identity();
    Widget keyed(GlobalKey key, Widget control) {
      keys[control] = key;
      return control;
    }

    final controls = [
      if (inboxOptions != null) keyed(_inboxOptions, inboxOptions()),
      if (profile != null) ...[
        const SizedBox(width: Grid.xxs),
        keyed(_profile, profile()),
      ],
      if (search != null) keyed(_search, search()),
    ];
    // Three controls make at most one pill.
    return [
      for (final action in joinNavigationButtons(controls))
        switch (action) {
          NavigationButtonGroup(:final items) => NavigationButtonGroup(
            key: _group,
            items: items,
          ),
          _ => switch (keys[action]) {
            final key? => KeyedSubtree(key: key, child: action),
            null => action,
          },
        },
    ];
  }
}

extension _HomeControls on HomePage {
  ({
    Widget Function() profileButton,
    Widget Function() inboxOptions,
    Widget Function() searchButton,
    Widget Function(ValueChanged<bool>) newMessageButton,
    Widget Function() activityButton,
    Widget Function() segmentControl,
    VoidCallback openActivityFilters,
  })
  _headerControls({
    required BuildContext context,
    required VoidCallback openSettings,
    required ValueChanged<WidgetBuilder> openPage,
    required ValueChanged<VoidCallback> cover,
    required ValueNotifier<InboxFilter> activityType,
    required ValueNotifier<String> activitySender,
    required ValueNotifier<bool> showSummary,
    required VoidCallback openSearch,
    required List<({String label, String symbol, VoidCallback? onPressed})>
    creationActions,
    required bool Function() mayCover,
    required VoidCallback openInbox,
    required bool hasUnreadInbox,
    required AnimationController page,
    required ValueNotifier<MobileTab> selectedTab,
    required bool Function(MobileTab) changeTab,
    required ValueChanged<MobileTab> trySelectTab,
    required ValueChanged<bool> saveSummary,
  }) {
    final ios = defaultTargetPlatform == TargetPlatform.iOS;
    final reducedMotion = reduceMotionOf(context);
    final inboxLabel = hasUnreadInbox
        ? 'Activity, unread items'
        : 'Activity'; // Give the avatar its own native surface and profile popover.
    Widget profileButton() => NavigationButtonGroup(
      items: [
        NavigationGroupItem(
          icon: IosGlassNavigationIcon.person,
          materialIcon: BuzzIcons.user,
          semanticLabel: 'Your profile',
          onPressed: openSettings,
          profileBuilder: (child) => _ProfileMenuData(
            child: child,
            appearance: communityAppearancePageBuilder == null
                ? null
                : () => openPage(communityAppearancePageBuilder!),
          ),
        ),
      ],
    );
    void openActivityFilters() => cover(() {
      if (changeTab(MobileTab.activity)) {
        unawaited(showActivityFilters(context, activityType, activitySender));
      }
    });
    Widget inboxOptions() => NavigationIconButton(
      icon: IosGlassNavigationIcon.more,
      materialIcon: BuzzIcons.ellipsis,
      semanticLabel: 'Inbox options',
      onPressed: () => cover(() async {
        final filters = await showInboxSheet<bool>(
          context: context,
          title: 'Inbox options',
          builder: (sheet) => Padding(
            padding: const EdgeInsets.fromLTRB(
              Grid.gutter,
              Grid.xxs,
              Grid.gutter,
              Grid.xs,
            ),
            child: ValueListenableBuilder<bool>(
              valueListenable: showSummary,
              builder: (_, visible, _) => SheetActionSection(
                children: [
                  ListTile(
                    leading: const AppListRowIcon(BuzzIcons.filter2),
                    title: const Text('Activity filters'),
                    trailing: const Icon(BuzzIcons.chevronRight),
                    onTap: () => Navigator.of(sheet).pop(true),
                  ),
                  SwitchListTile.adaptive(
                    key: const ValueKey('inbox-show-summary'),
                    secondary: const AppListRowIcon(BuzzIcons.fileTextSpark),
                    title: const Text('Show Updates tab'),
                    value: visible,
                    onChanged: (value) {
                      if (!value && !changeTab(MobileTab.activity)) {
                        return;
                      }
                      showSummary.value = value;
                      saveSummary(value);
                    },
                  ),
                ],
              ),
            ),
          ),
        );
        if (filters == true && context.mounted) openActivityFilters();
      }),
    );
    Widget searchButton() => NavigationIconButton(
      icon: IosGlassNavigationIcon.search,
      materialIcon: BuzzIcons.search,
      semanticLabel: 'Search',
      onPressed: openSearch,
    );
    Widget newMessageButton(ValueChanged<bool> onMenuVisibilityChanged) => ios
        ? IosMessageCreateButton(
            key: const ValueKey('home-bottom-new'),
            actions: creationActions,
            icon: 'compose',
            onMenuVisibilityChanged: onMenuVisibilityChanged,
            dividerBefore: const {3},
            accessibilityLabel: 'New message',
            width: mobileTabBarHeight,
            height: mobileTabBarHeight,
            plain: false,
          )
        : AndroidExpandingMenuButton(
            key: const ValueKey('home-bottom-new'),
            label: 'New message',
            actions: creationActions,
            mayOpen: mayCover,
            dividerBefore: const {3},
            width: mobileTabBarHeight,
            height: mobileTabBarHeight,
            trigger: const Icon(BuzzIcons.edit),
            blurBackground: true,
            floating: true,
          );
    Widget activityButton() => NavigationIconButton(
      icon: IosGlassNavigationIcon.bell,
      materialIcon: BuzzIcons.bell,
      semanticLabel: inboxLabel,
      onPressed: openInbox,
      overlay: ExcludeSemantics(
        child: Center(
          child: AnimatedOpacity(
            opacity: hasUnreadInbox ? 1 : 0,
            duration: reducedMotion
                ? Duration.zero
                : const Duration(milliseconds: 150),
            curve: Curves.easeOut,
            child: SizedBox.square(
              key: const Key('home-inbox-badge'),
              dimension: 24,
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  Positioned(
                    top: 0,
                    right: 2,
                    child: Container(
                      key: const Key('home-inbox-dot'),
                      width: 10,
                      height: 10,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: context.colors.primary,
                        border: Border.all(
                          color: defaultTargetPlatform == TargetPlatform.android
                              ? context.buzz.surfaceApp
                              : context.controlSurface,
                          width: 2,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    Widget segmentControl() => Padding(
      padding: EdgeInsets.only(
        top: usesPinnedInboxToolbar(context)
            ? phoneFilterTopGap +
                  math.max(
                    0.0,
                    (topLevelFilterRowHeight(context) -
                            FilterChipBar.slidingFilterHeight(context)) /
                        2,
                  )
            : Grid.half,
      ),
      child: DecoratedBox(
        key: const ValueKey('inbox-tab-divider'),
        decoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(width: 0, color: context.colors.outlineVariant),
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: Grid.gutter),
          child: _ActivitySegments(
            selectedTab: selectedTab,
            progress: page,
            onChanged: (value) {
              if (value == MobileTab.activity &&
                  selectedTab.value == MobileTab.activity &&
                  !page.isAnimating) {
                openActivityFilters();
              } else {
                trySelectTab(value);
              }
            },
          ),
        ),
      ),
    );
    return (
      profileButton: profileButton,
      inboxOptions: inboxOptions,
      searchButton: searchButton,
      newMessageButton: newMessageButton,
      activityButton: activityButton,
      segmentControl: segmentControl,
      openActivityFilters: openActivityFilters,
    );
  }
}

Widget _homeRail(
  BuildContext context, {
  required FoldStrip? strip,
  required bool showWorkspaceNavigation,
  required double progress,
  required bool homeSelected,
  required GlobalKey homeCommunityAvatar,
  required Widget Function() communityMenuButton,
  required List<({String label, String symbol, VoidCallback? onPressed})>
  creationActions,
  required List<HostedExtensionDestination> railDestinations,
  required bool Function() mayCover,
  required MobileTab selectedTab,
  required Widget Function() searchButton,
  required Widget Function(Axis) navigationBar,
}) {
  final window = MediaQuery.sizeOf(context);
  final wide = usesConversationPanes(context, strip: strip);
  return _NativeControlsGate(
    builder: (railContext, visible) {
      if (strip == null ||
          defaultTargetPlatform != TargetPlatform.iOS ||
          !showWorkspaceNavigation ||
          progress != 0) {
        return const SizedBox.shrink();
      }
      final anchor = duoRailAnchor(
        window,
        strip,
        IosNavigationMetrics.of(context),
      );
      // Offstage under a covering route, like the tab bar: re-creating the
      // rail's native controls on reveal can empty iOS's accessibility tree.
      return Offstage(
        offstage: !visible,
        child: Transform.translate(
          offset: Offset(anchor.dx - strip.rect.center.dx, 0),
          child: Padding(
            padding: EdgeInsets.only(
              top: anchor.dy - strip.rect.top,
              // The workspace gives the rail the home indicator's inset too.
              bottom: MediaQuery.paddingOf(railContext).bottom + Grid.xs,
            ),
            // A short window scrolls the rail rather than clipping its tabs.
            child: CustomScrollView(
              primary: false,
              physics: const ClampingScrollPhysics(),
              slivers: [
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: Column(
                    children: [
                      // Activity is its own tab here, so the rail has no
                      // bell. The slot stays, so New holds its place as the
                      // tabs change.
                      if (homeSelected)
                        SizedBox(
                          key: homeCommunityAvatar,
                          child: communityMenuButton(),
                        )
                      else
                        const SizedBox.square(
                          dimension: buzzNavigationActionSize,
                        ),
                      const SizedBox(height: Grid.xs),
                      IosMessageCreateButton(
                        key: const ValueKey('home-rail-new'),
                        actions: creationActions,
                        dividerBefore: const {3},
                        accessibilityLabel: 'New',
                        width: buzzNavigationActionSize,
                        height: buzzNavigationActionSize,
                        plain: false,
                      ),
                      ExtensionDestinationStrip(
                        destinations: railDestinations,
                        axis: Axis.vertical,
                        size: buzzNavigationActionSize,
                        canOpen: mayCover,
                      ),
                      // Home here has no header, so the rail carries its
                      // Search as it does its community menu. Folded, the
                      // rail carries Messages' Search too: its header keeps
                      // the room beside the rising title.
                      if (homeSelected ||
                          (!wide && selectedTab == MobileTab.messages)) ...[
                        const SizedBox(height: Grid.xs),
                        searchButton(),
                      ],
                      const Spacer(),
                      navigationBar(Axis.vertical),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}

class _ProfileMenuData extends HookConsumerWidget {
  const _ProfileMenuData({required this.child, required this.appearance});
  final VoidCallback? appearance;
  final Widget Function(NavigationProfile) child;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final profile = ref.watch(profileProvider).asData?.value;
    final presence = ref.watch(presenceProvider).value;
    final url = profile?.avatarUrl;
    final initial = profile?.initial ?? '?';
    final auth = ref.watch(mediaGetAuthServiceProvider);
    final client = ref.watch(mediaHttpClientProvider);
    final diskCache = ref.watch(mediaDiskCacheProvider);
    final background = context.colors.primaryContainer;
    final foreground = context.colors.onPrimaryContainer;
    final future = useMemoized(
      () => profile == null
          ? null
          : nativeAvatarImage(
              url: url,
              initial: initial,
              circular: true,
              dimension: 96,
              background: background,
              foreground: foreground,
              networkImages: (url) => smallMediaImageProviders(
                url: url,
                auth: auth,
                client: client,
                diskCache: diskCache,
              ),
            ),
      [
        url,
        initial,
        profile == null,
        background,
        foreground,
        auth,
        client,
        diskCache,
      ],
    );
    return child((
      name: profile?.label ?? 'Your profile',
      presence: switch (presence) {
        'online' => 'Online',
        'away' => 'Away',
        _ => 'Offline',
      },
      presenceColor: (switch (presence) {
        'online' => context.appColors.success,
        'away' => context.appColors.warning,
        _ => context.buzz.statusOffline,
      }).toARGB32(),
      appearance: appearance,
      avatar: useFuture(future, preserveState: false).data,
    ));
  }
}

Widget _workspaceList(
  BuildContext paneContext, {
  required bool constrainBar,
  required bool hideVoice,
  required String? voiceKey,
  required bool wide,
  required bool hasRail,
  required bool phoneNavigation,
  required bool activitySelected,
  required bool activityChatShown,
  required double? sidebarWidth,
  required double barTop,
  required double tabBarReserve,
  required double footer,
  required Widget destinations,
  required Widget Function() tabBarWithNew,
}) {
  final insets =
      DuoToolbarScope.maybeOf(paneContext)?.contentInsets ?? EdgeInsets.zero;
  // Activity, Search and Agents expand this slot over the whole
  // workspace; their bar keeps to the list pane's width.
  final barWidth = wide && !hasRail && constrainBar
      ? splitListContentWidth(
          paneContext,
          MediaQuery.sizeOf(paneContext).width,
          preferred: sidebarWidth,
        )
      : null;
  return Stack(
    fit: StackFit.expand,
    children: [
      // A leaf reads the pane's MediaQuery, so the bar
      // below doesn't rebuild on each keyboard frame.
      // The list keeps the insets it was tuned with
      // beneath the bar.
      MediaQueryOverride(
        transform: (paneMedia) => paneMedia.copyWith(
          padding: paneMedia.padding.copyWith(
            bottom: phoneNavigation
                ? barTop + tabBarReserve
                : paneMedia.padding.bottom + (activitySelected ? 0 : footer),
          ),
          viewPadding: paneMedia.viewPadding.copyWith(
            bottom: phoneNavigation
                ? tabBarReserve
                : paneMedia.viewPadding.bottom +
                      (activitySelected ? 0 : footer),
          ),
        ),
        child: destinations,
      ),
      if ((wide && !hasRail) || phoneNavigation)
        _TabBarFade(
          width: barWidth,
          hidden: activityChatShown,
          tint: paneContext.controlSurface,
        ),
      if (voiceKey != null)
        Positioned(
          right: insets.right + Grid.sm,
          bottom: mobileTabBarTop(paneContext) + Grid.sm,
          child: Offstage(
            offstage: hideVoice,
            child: PauseWhenCovered(
              enabled: true,
              child: BestieTranscriptionControl(
                key: ValueKey(voiceKey),
                scope: voiceKey,
                recipient: null,
                recoveryOnly: true,
                child: const SizedBox.shrink(),
              ),
            ),
          ),
        ),
      if (wide && !hasRail) ...[
        Positioned(
          left: insets.left,
          right: barWidth == null ? insets.right : null,
          width: barWidth == null ? null : barWidth - insets.left,
          bottom: mobileTabBarBottom(paneContext),
          height: mobileTabBarHeight,
          child: _NativeControlsOffstage(builder: (_) => tabBarWithNew()),
        ),
      ],
    ],
  );
}
