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
  /// key and stays one native view. Only iOS keys them: elsewhere they have
  /// no native views to keep.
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
    if (defaultTargetPlatform != TargetPlatform.iOS) return controls;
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
  /// Settings rises from the bottom like Search, on an opaque page that keeps
  /// the platform's Back gestures.
  Route<void> _settingsRoute(bool reducedMotion, {bool openPresence = false}) =>
      BottomUpPageRoute<void>(
        // As a Material page route does, so screen readers announce the new
        // screen.
        builder: (context) => Semantics(
          scopesRoute: true,
          explicitChildNodes: true,
          child: (openPresence
              ? presenceSettingsPageBuilder ?? settingsPageBuilder
              : settingsPageBuilder)(context),
        ),
        reducedMotion: reducedMotion,
        platformBackGestures: true,
      );

  ({
    Widget Function() profileButton,
    Widget Function(bool, ConversationPaneController?) inboxOptions,
    Widget Function() searchButton,
    Widget Function(ValueChanged<bool>) newMessageButton,
    Widget Function() activityButton,
    Widget Function() segmentControl,
    VoidCallback openActivityFilters,
  })
  _headerControls({
    required BuildContext context,
    required bool hasRail,
    required VoidCallback openSettings,
    required ValueChanged<VoidCallback> cover,
    required ValueNotifier<InboxFilter> activityType,
    required ValueNotifier<String> activitySender,
    required ValueNotifier<ActivitySort> activitySort,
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
    void openPresence() => cover(
      () => Navigator.of(
        context,
      ).push(_settingsRoute(reducedMotion, openPresence: true)),
    );
    final inboxLabel = hasUnreadInbox ? 'Activity, unread items' : 'Activity';
    Widget profileButton() => expressiveAndroid
        ? _ProfileMenuData(
            openPresence: openPresence,
            child: (profile) => _AndroidProfileButton(
              profile: profile,
              openSettings: openSettings,
              mayCover: mayCover,
            ),
          )
        : NavigationButtonGroup(
            items: [
              NavigationGroupItem(
                icon: IosGlassNavigationIcon.person,
                materialIcon: BuzzIcons.user,
                semanticLabel: 'Your profile',
                onPressed: openSettings,
                profileBuilder: (child) =>
                    _ProfileMenuData(child: child, openPresence: openPresence),
              ),
            ],
          );
    final filtersOpen = useValueNotifier(false);
    void openActivityFilters() => cover(() async {
      if (!changeTab(MobileTab.activity)) return;
      filtersOpen.value = true;
      try {
        await showActivityFilters(
          context,
          activityType,
          activitySender,
          activitySort,
        );
      } finally {
        if (context.mounted) filtersOpen.value = false;
      }
    });
    void openOptions() => cover(() async {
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
    });
    Widget inboxOptions(bool visible, ConversationPaneController? adjacent) =>
        NavigationIconButton(
          // Keep the overlay's widget type constant so a segment switch
          // doesn't recreate the native glass button underneath it.
          overlay: visible && showSummary.value
              ? _InboxTipAnchor(adjacent, mayCover, () {
                  if (context.mounted) openOptions();
                })
              : const SizedBox.shrink(),
          icon: IosGlassNavigationIcon.more,
          materialIcon: BuzzIcons.ellipsis,
          semanticLabel: 'Inbox options',
          androidBackgroundColor: lightHeaderFill(context) == null
              ? context.buzz.surfacePopover
              : null,
          onPressed: openOptions,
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
            width: floatingRowHeight,
            height: floatingRowHeight,
            trigger: expressiveToolbar
                ? const Icon(BuzzIcons.plus, size: 24)
                : const Icon(BuzzIcons.edit),
            fabMenu: expressiveToolbar,
            blurBackground: !expressiveToolbar,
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
                              ? lightHeaderFill(context) ??
                                    context.buzz.surfaceApp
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
        top:
            hasRail ||
                usesPhoneHomeToolbar(context) ||
                (MediaQuery.sizeOf(context).shortestSide < 600 &&
                    defaultTargetPlatform == TargetPlatform.android)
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
            filtersOpen: filtersOpen,
            type: activityType,
            sender: activitySender,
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
  required Widget Function() profileButton,
  required List<({String label, String symbol, VoidCallback? onPressed})>
  creationActions,
  required List<HostedExtensionDestination> railDestinations,
  required bool Function() mayCover,
  required Widget Function(Axis) navigationBar,
}) {
  final window = MediaQuery.sizeOf(context);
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
                      KeyedSubtree(
                        key: const ValueKey('home-rail-profile'),
                        child: profileButton(),
                      ),
                      ExtensionDestinationStrip(
                        destinations: railDestinations,
                        axis: Axis.vertical,
                        size: buzzNavigationActionSize,
                        canOpen: mayCover,
                      ),
                      const Spacer(),
                      navigationBar(Axis.vertical),
                      const SizedBox(height: Grid.xs),
                      IosMessageCreateButton(
                        key: const ValueKey('home-rail-new'),
                        icon: 'compose',
                        actions: creationActions,
                        dividerBefore: const {3},
                        accessibilityLabel: 'New',
                        width: MessagesNavigationBar.railWidth,
                        height: MessagesNavigationBar.railWidth,
                        plain: false,
                      ),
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
  const _ProfileMenuData({required this.child, required this.openPresence});
  final VoidCallback openPresence;
  final Widget Function(NavigationProfile) child;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Android mounts this button at launch. Use only cached data here and
    // let Settings fetch the profile when opened.
    final key = expressiveAndroid
        ? ref.watch(myPubkeyProvider)?.toLowerCase()
        : null;
    final profile = expressiveAndroid
        ? ref.watch(userCacheProvider.select((users) => users[key]))
        : ref.watch(profileProvider).asData?.value;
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
      openPresence: openPresence,
      appearance: null,
      avatar: useFuture(future, preserveState: false).data,
    ));
  }
}

List<({String label, String symbol, VoidCallback? onPressed})>
_creationActions({
  required VoidCallback? newChat,
  required VoidCallback? newChannel,
  required VoidCallback? newDm,
  required VoidCallback? newWorkspace,
}) => [
  (label: 'New chat', symbol: 'message.circle', onPressed: newChat),
  (label: 'New channel', symbol: 'number', onPressed: newChannel),
  (label: 'New DM', symbol: 'person.circle', onPressed: newDm),
  (label: 'New workspace', symbol: 'folder', onPressed: newWorkspace),
];

// The community avatar menu that leads every top-level page header.
Widget _communityMenuButton(
  BuildContext context, {
  required List<({String label, String symbol, VoidCallback onPressed})>
  actions,
  required String? communityIcon,
  required String communityName,
  required String? relayUrl,
  required bool Function() mayCover,
  Color? fill,
}) => defaultTargetPlatform == TargetPlatform.iOS
    ? IosMessageCreateButton(
        actions: actions,
        dividerBefore: OrganizationEnvironment.enabled ? const {} : const {1},
        avatarUrl: communityIcon,
        avatarInitial: communityName.isEmpty
            ? '?'
            : communityName.characters.first.toUpperCase(),
        accessibilityLabel: 'Community menu',
        width: buzzNavigationActionSize,
        height: buzzNavigationActionSize,
        plain: false,
      )
    : AndroidExpandingMenuButton(
        label: 'Community menu',
        backgroundColor: fill ?? lightHeaderFill(context),
        mayOpen: mayCover,
        actions: actions,
        dividerBefore: !expressiveAndroid && OrganizationEnvironment.enabled
            ? const {}
            : const {1},
        width: androidNavigationActionSize,
        height: androidNavigationActionSize,
        trigger: CommunityAvatar(
          name: communityName,
          relayUrl: relayUrl,
          size: buzzNavigationAvatarSize,
        ),
      );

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
          height: floatingRowHeight,
          child: _NativeControlsOffstage(builder: (_) => tabBarWithNew()),
        ),
      ],
    ],
  );
}

const _inboxTipKey = 'inbox.optionsTip.v2';

/// A held pointer can still start a drag even when ScrollPosition is idle.
/// Track the whole gesture across header rebuilds and segment changes.
class _InboxTouchGuard extends HookConsumerWidget {
  const _InboxTouchGuard({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final prefs = ref.watch(savedPrefsProvider);
    final pointers = useMemoized(() => <int>{});
    final held = useValueNotifier(false);
    void release(PointerEvent event) {
      if (pointers.remove(event.pointer)) held.value = pointers.isNotEmpty;
    }

    return Listener(
      onPointerDown: (event) {
        // The tip never shows once seen or while Updates is hidden.
        if (prefs.containsKey(_inboxTipKey) ||
            prefs.getBool('inbox.showSummary.v1') == false) {
          return;
        }
        pointers.add(event.pointer);
        held.value = true;
      },
      onPointerCancel: release,
      onPointerUp: release,
      child: _InboxTouchScope(notifier: held, child: child),
    );
  }
}

class _InboxTouchScope extends InheritedNotifier<ValueNotifier<bool>> {
  const _InboxTouchScope({required super.notifier, required super.child});
}

class _InboxTipAnchor extends HookConsumerWidget {
  const _InboxTipAnchor(this.adjacent, this.mayCover, this.openOptions);
  final ConversationPaneController? adjacent;
  final VoidCallback openOptions;
  final bool Function() mayCover;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final prefs = ref.watch(savedPrefsProvider);
    const key = _inboxTipKey;
    final held = context
        .dependOnInheritedWidgetOfExactType<_InboxTouchScope>()!
        .notifier!;
    final entry = useRef<OverlayEntry?>(null);
    final size = MediaQuery.sizeOf(context);
    final reduced = reduceMotionOf(context);
    // The Updates feed stays mounted when its adjacent chat changes.
    final chatOpen = useListenableSelector(
      adjacent,
      () => adjacent?.selectedId != null,
    );
    final topInset = MediaQuery.viewPaddingOf(context).top;
    // UIKit can reserve a usable row beside the status indicators.
    final header = defaultTargetPlatform == TargetPlatform.iOS
        ? IosNavigationMetrics.of(context).portraitHeaderFor(size)
        : null;
    // Restart the pause after both the drag and any ballistic motion end.
    final scrolling =
        ActivityScrollScaffold.pinnedScrollingOf(context) ??
        Scrollable.maybeOf(
          context,
          axis: Axis.vertical,
        )?.position.isScrollingNotifier;
    final moving = useListenableSelector(
      scrolling,
      () =>
          !prefs.containsKey(key) &&
          prefs.getBool('inbox.showSummary.v1') != false &&
          scrolling?.value == true,
    );
    final active =
        !chatOpen &&
        !held.value &&
        !moving &&
        ModalRoute.isCurrentOf(context) == true &&
        TickerMode.valuesOf(context).enabled;
    final eligibility = [
      active,
      reduced,
      prefs,
      size,
      topInset,
      scrolling,
      adjacent,
    ];
    final showing = useValueNotifier(false, eligibility);
    final visible = useValueListenable(showing);
    void remove() {
      final current = entry.value;
      entry.value = null;
      current?.remove();
      current?.dispose();
    }

    void markSeen() {
      if (context.mounted && entry.value != null && !prefs.containsKey(key)) {
        unawaited(prefs.setBool(key, true));
      }
    }

    final reveal = useAnimationController(
      duration: const Duration(milliseconds: 400),
    );
    final opacity = useMemoized(
      () => reveal.drive(CurveTween(curve: Curves.easeInOut)),
      [reveal],
    );
    void close() {
      markSeen();
      remove();
      reveal.stop();
      if (context.mounted) showing.value = false;
    }

    // A late UIKit measurement moves an existing tip without replaying
    // the reveal or treating the saved preference as a dismissal.
    final anchor = useRef(Offset.zero);
    // Removing the tip also ends its fade; the reveal effect's cleanup
    // runs first and still sees the entry.
    useEffect(
      () => () {
        remove();
        reveal.stop();
      },
      eligibility,
    );
    useEffect(() {
      if (!active ||
          (entry.value == null && prefs.containsKey(key)) ||
          prefs.getBool('inbox.showSummary.v1') == false) {
        return null;
      }
      var cancelled = false;
      Timer? pause;
      // Where the tip would point, or null while it can't show.
      Offset? locate() {
        if (cancelled ||
            !context.mounted ||
            held.value ||
            adjacent?.selectedId != null ||
            scrolling?.value == true ||
            (entry.value == null && prefs.containsKey(key)) ||
            prefs.getBool('inbox.showSummary.v1') == false ||
            ModalRoute.isCurrentOf(context) != true ||
            !TickerMode.valuesOf(context).enabled ||
            !mayCover()) {
          return null;
        }
        final box = context.findRenderObject() as RenderBox?;
        if (box == null || !box.hasSize) return null;
        final center = box.localToGlobal(box.size.center(Offset.zero));
        final button = Rect.fromCenter(
          center: center,
          width: box.size.width,
          height: box.size.height,
        );
        final inHeader = header != null && header.intersect(button) == button;
        if (!(Offset.zero & size).contains(center) ||
            (button.top < topInset && !inHeader)) {
          return null;
        }
        return center;
      }

      void place(Offset center) {
        anchor.value = center;
        if (entry.value case final current?) {
          current.markNeedsBuild();
          return;
        }
        // A separate entry isolates semantics from the toolbar without
        // pushing a route that would hide native navigation.
        final overlay = OverlayEntry(
          builder: (_) => _InboxTip(anchor.value, opacity, markSeen, close, () {
            close();
            openOptions();
          }),
        );
        entry.value = overlay;
        Overlay.of(context).insert(overlay);
        showing.value = true;
      }

      void present() {
        // Match RenderAnimatedOpacity's eight-bit paint threshold.
        if (Color.getAlphaFromOpacity(opacity.value) == 0) return;
        reveal.removeListener(present);
        final center = locate();
        if (center == null) {
          reveal.stop();
          return;
        }
        place(center);
      }

      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (cancelled) return;
        if (entry.value != null) {
          if (locate() case final center?) place(center);
          return;
        }
        if (reduced) {
          reveal.addListener(present);
          reveal.value = 1;
          return;
        }
        // Pause without ticking, and start the fade only for a tip that
        // can show.
        pause = Timer(const Duration(milliseconds: 400), () {
          if (locate() == null) return;
          reveal.addListener(present);
          reveal.forward(from: 0);
        });
      });
      return () {
        cancelled = true;
        pause?.cancel();
        reveal.removeListener(present);
        if (entry.value == null) reveal.stop();
      };
    }, [...eligibility, header]);
    return PopScope<Object?>(
      canPop: !visible,
      onPopInvokedWithResult: (popped, _) {
        if (!popped && entry.value != null) close();
      },
      child: const SizedBox.expand(),
    );
  }
}

class _InboxTip extends HookWidget {
  const _InboxTip(
    this.center,
    this.opacity,
    this.onRevealed,
    this.close,
    this.openOptions,
  );
  final Animation<double> opacity;
  final VoidCallback onRevealed;
  final Offset center;
  final VoidCallback close;
  final VoidCallback openOptions;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final size = MediaQuery.sizeOf(context);
    final width = math.min(320.0, size.width - Grid.md);
    final left = (center.dx - width + 42).clamp(
      Grid.xs,
      size.width - width - Grid.xs,
    );
    final top = center.dy + 42;

    useEffect(() {
      void afterReveal() {
        if (!opacity.isCompleted) return;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (context.mounted) onRevealed();
        });
      }

      afterReveal();
      opacity.addListener(afterReveal);
      return () => opacity.removeListener(afterReveal);
    }, [opacity]);
    return BlockSemantics(
      child: FocusScope(
        child: CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.escape): close,
            const SingleActivator(LogicalKeyboardKey.enter): close,
            const SingleActivator(LogicalKeyboardKey.space): close,
          },
          child: Focus(
            autofocus: true,
            key: const ValueKey('inbox-tip-dismiss'),
            child: FadeTransition(
              key: const ValueKey('inbox-tip-fade'),
              opacity: opacity,
              child: Semantics(
                container: true,
                explicitChildNodes: true,
                label: 'Dismiss Inbox tip',
                onDismiss: close,
                onTap: close,
                button: true,
                child: GestureDetector(
                  onTap: close,
                  behavior: HitTestBehavior.opaque,
                  excludeFromSemantics: true,
                  child: Stack(
                    children: [
                      Positioned.fill(
                        child: ClipPath(
                          clipper: _Spot(center),
                          child: const ColoredBox(color: Color(0x88000000)),
                        ),
                      ),
                      Positioned(
                        left: center.dx - Grid.sm,
                        top: center.dy - Grid.sm,
                        child: _InboxTipTarget(openOptions),
                      ),
                      Positioned(
                        top: top - 7,
                        left: center.dx - 9,
                        child: Transform.rotate(
                          angle: math.pi / 4,
                          child: ColoredBox(
                            color: colors.surface,
                            child: const SizedBox.square(dimension: 18),
                          ),
                        ),
                      ),
                      Positioned(
                        left: left,
                        width: width,
                        top: top,
                        child: Material(
                          color: colors.surface,
                          borderRadius: BorderRadius.circular(Radii.dialog),
                          child: ConstrainedBox(
                            constraints: BoxConstraints(
                              maxHeight: math.max(
                                0,
                                size.height - top - Grid.gutter,
                              ),
                            ),
                            child: SingleChildScrollView(
                              padding: const EdgeInsets.fromLTRB(
                                Grid.gutter,
                                Grid.xs,
                                Grid.gutter,
                                Grid.gutter,
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  DecoratedBox(
                                    decoration: BoxDecoration(
                                      color: colors.primary,
                                      borderRadius: BorderRadius.circular(
                                        Radii.control,
                                      ),
                                    ),
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: Grid.xxs + Grid.quarter,
                                        vertical: Grid.half,
                                      ),
                                      child: Text(
                                        'New',
                                        style: theme.textTheme.labelMedium
                                            ?.copyWith(
                                              color: colors.onPrimary,
                                              fontWeight: FontWeight.w700,
                                            ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(
                                    height: Grid.xxs + Grid.quarter,
                                  ),
                                  Semantics(
                                    headingLevel: 2,
                                    child: Text(
                                      'Your Inbox, your way',
                                      style: navigationBucketHeadingStyle(
                                        context,
                                      ).copyWith(color: colors.primary),
                                    ),
                                  ),
                                  const SizedBox(height: Grid.half),
                                  Text(
                                    'Tap to hide the Updates tab or filter what you see in All Activity.',
                                    style: chatBodyTextStyle.copyWith(
                                      color: colors.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ),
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
        ),
      ),
    );
  }
}

class _InboxTipTarget extends StatelessWidget {
  const _InboxTipTarget(this.openOptions);
  final VoidCallback openOptions;

  @override
  Widget build(BuildContext context) => CallbackShortcuts(
    bindings: {
      const SingleActivator(LogicalKeyboardKey.enter): openOptions,
      const SingleActivator(LogicalKeyboardKey.space): openOptions,
    },
    child: Focus(
      child: Builder(
        builder: (context) {
          final focused = Focus.of(context).hasPrimaryFocus;
          return Semantics(
            button: true,
            label: 'Inbox options',
            child: GestureDetector(
              key: const ValueKey('inbox-tip-target'),
              behavior: HitTestBehavior.opaque,
              onTap: openOptions,
              child: SizedBox.square(
                dimension: Grid.xl,
                child: focused
                    ? DecoratedBox(
                        key: const ValueKey('inbox-tip-focus-ring'),
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: Theme.of(context).colorScheme.primary,
                            width: 2,
                          ),
                        ),
                      )
                    : null,
              ),
            ),
          );
        },
      ),
    ),
  );
}

class _Spot extends CustomClipper<Path> {
  const _Spot(this.center);
  final Offset center;
  @override
  Path getClip(Size size) => Path()
    ..fillType = PathFillType.evenOdd
    ..addRect(Offset.zero & size)
    ..addOval(Rect.fromCircle(center: center, radius: 28));
  @override
  bool shouldReclip(_Spot old) => old.center != center;
}
