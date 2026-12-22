import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show SchedulerPhase;
import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/foundation.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:duo_kit/duo_kit.dart';

import '../diagnostics/diagnostic_navigation_observer.dart';
import 'duo_toolbar.dart';
import 'feedback_snackbar.dart';
import 'app_route_observer.dart';
import 'bottom_up_page_route.dart';
import 'covered_route_keyboard_insets.dart';
import 'ios_navigation_metrics.dart';
import 'profile_workspace.dart';
import 'duo_workspace_scaffold.dart';
import 'reduce_motion.dart';

import '../theme/buzz_icons.dart';
import '../theme/theme.dart';

part 'adaptive_conversation_pane/bottom_controls_clearance.dart';
part 'adaptive_conversation_pane/centered_conversation.dart';
part 'adaptive_conversation_pane/detail_cover_observer.dart';
part 'adaptive_conversation_pane/duo_conversation_prompt.dart';
part 'adaptive_conversation_pane/duo_workspace_split.dart';

/// Duo uses the phone navigation model in portrait, even on its large display.
/// Callers inside a pane supply the full window size.
bool usesConversationPanes(
  BuildContext context, {
  FoldStrip? strip,
  Size? windowSize,
}) {
  final size = windowSize ?? MediaQuery.sizeOf(context);
  final rail = strip ?? FoldGeometry.of(context).strip;
  if (defaultTargetPlatform == TargetPlatform.iOS &&
      size.height >= size.width &&
      (rail != null || usesPhoneHomeToolbar(context, windowSize: size))) {
    return false;
  }
  final bookDivision = bookDivisionOf(context);
  // A landscape phone is wide enough for the breakpoint, but not for two
  // usable panes. Fold geometry keeps Duo eligible in its supported poses.
  if (size.shortestSide < 600 && rail == null && bookDivision == null) {
    return false;
  }
  return bookDivision != null || size.width - (rail?.width ?? 0) >= 640;
}

/// The active vertical fold, in window coordinates, when held like a book.
Rect? bookDivisionOf(BuildContext context) {
  final geometry = FoldGeometry.of(context);
  final division = geometry.division;
  if (division != null &&
      division.axis == Axis.vertical &&
      (division.isHalfOpened ||
          (defaultTargetPlatform == TargetPlatform.android &&
              division.bounds.width > 0))) {
    return division.bounds;
  }
  final native = IosNavigationMetrics.of(context);
  return native.windowSize == geometry.size ? native.bookDivision : null;
}

double _splitListWidth(
  double width,
  Rect? book,
  double leftInset,
  double? preferred,
  double? fraction,
) {
  if (book != null) return book.center.dx - leftInset;
  if (fraction != null) return (width - 1) * fraction;
  return preferred?.clamp(0.0, (width - 1) / 2) ??
      (width / 3).clamp(280.0, 360.0);
}

/// The usable width of the list pane in a side-by-side workspace [width]
/// wide without a fold strip, short of any hinge, as
/// [AdaptiveConversationPane] lays it out.
double splitListContentWidth(
  BuildContext context,
  double width, {
  double? preferred,
}) {
  final shared = DuoWorkspaceSplit.of(context);
  if (shared != null) return shared.divider - (shared.book?.width ?? 0) / 2;
  final book = bookDivisionOf(context);
  return _splitListWidth(width, book, 0, preferred, null) -
      (book?.width ?? 0) / 2;
}

const duoMessagesListWidth = 375.0;

/// The panes mounted on each route. A route may hold several, such as
/// Home's Messages and the tab beside it; each registers its own controller.
final _routePanes = Expando<Set<ConversationPaneController>>();

/// The pane on [route] whose conversation is shown and in use. At most one
/// is: a pane hidden behind another tab is inactive.
ConversationPaneController? _activePane(Route<dynamic> route) =>
    _routePanes[route]?.where((pane) => pane._detailActive).firstOrNull;

/// The sheet, dialog or page pushed onto the detail pane's own navigator over
/// the selected conversation, in any layout, or null when none is. Shortcuts
/// leave a sheet or dialog every key, and a page the keys that would replace
/// the conversation, so they can't discard an unsaved edit.
Route<dynamic>? conversationPaneDetailCover(Route<dynamic> route) {
  final navigator = _activePane(route)?._detail;
  if (navigator == null) return null;
  Route<dynamic>? top;
  // A predicate that accepts the first route it sees pops nothing.
  navigator.popUntil((nested) {
    top = nested;
    return true;
  });
  return top?.settings is Page ? null : top;
}

/// Unwinds a compact destination or a centered conversation for a shortcut
/// or tab, without bypassing page vetoes or composer work. Returns false for
/// other routes or when a nested page refuses to close.
bool popCompactConversationDestination(Route<dynamic> route) => switch (route) {
  CenteredConversationRoute(:final _column) => _popToFirst(
    _column.currentState,
  ),
  _ => _activePane(route)?.popCompactConversation() ?? false,
};

bool _popToFirst(NavigatorState? navigator) {
  if (navigator == null || _holdsWork(navigator)) return false;
  var cleared = false;
  navigator.popUntil((nested) {
    if (nested.popDisposition == RoutePopDisposition.doNotPop) return true;
    cleared = nested.isFirst;
    return cleared;
  });
  return cleared;
}

/// Whether closing [route] would lose work, such as staged attachments, an
/// upload or a voice note being recorded, or the page refuses to close.
bool routeHoldsWork(Route<dynamic> route) =>
    (_pinPopGuards[route]?.any((guard) => guard()) ?? false) ||
    route.popDisposition == RoutePopDisposition.doNotPop;

/// Said when covering a conversation would end the voice note being recorded.
const voiceNoteHeldNotice = 'Finish or discard your voice note first';

/// Whether a page may be pushed over [navigator]'s pages, which hides them.
/// Covering ends a voice note being recorded, so it is refused with a notice
/// the way the pane gate refuses it. Staged attachments survive being
/// covered, so they don't count. [navigator] defaults to the one above
/// [context].
bool mayCoverConversation(
  BuildContext context, {
  NavigatorState? navigator,
  bool includeNested = false,
}) {
  final stack = navigator ?? Navigator.of(context);
  // The blocking lookup dialog also covers recordings in nested detail panes.
  final covered = _coverGuards.entries.any((entry) {
    final owner = entry.key.navigator;
    if (owner == null || !owner.mounted) return false;
    return (owner == stack ||
            (includeNested &&
                Navigator.of(owner.context, rootNavigator: true) == stack)) &&
        entry.value.any((guard) => guard());
  });
  if (!covered) return true;
  ScaffoldMessenger.maybeOf(context)?.showFeedbackSnackBar(
    const SnackBar(content: Text(voiceNoteHeldNotice)),
    kind: ToastKind.error,
  );
  return false;
}

bool _holdsWork(NavigatorState navigator, {bool inSheet = false}) =>
    _pinPopGuards.entries.any(
      (entry) =>
          entry.key.navigator == navigator &&
          (!inSheet || entry.key is PopupRoute) &&
          entry.value.any((guard) => guard()),
    );

bool _losesWorkWhenHidden(NavigatorState navigator) => _coverGuards.entries.any(
  (entry) =>
      entry.key.navigator == navigator && entry.value.any((guard) => guard()),
);

/// Selection belongs to the workspace, rather than to a particular display pose.
class ConversationPaneController extends ChangeNotifier {
  final _nativeHeaderKey = GlobalKey();

  /// Reveals the pane for explicit navigation to the given id, including an
  /// already selected chat, which [reopen] rebuilds. Returns false to cancel
  /// the open, such as when revealing the pane or replacing its chat would
  /// lose work.
  bool Function(String id, bool reopen)? onOpen;
  String? selectedId;

  /// Whether a sheet, viewer or other page covers the conversation.
  final detailCovered = ValueNotifier(false);
  final _railRoute = ValueNotifier<ConversationPageRoute<dynamic>?>(null);
  ValueListenable<ConversationPageRoute<dynamic>?> get railRoute => _railRoute;
  final _pushed = ValueNotifier(false);

  /// Keeps the last conversation identifiable when a compact detail closes.
  String? lastOpenedId;
  WidgetBuilder? detailBuilder;
  bool animateSelection = true;
  int _request = 0;
  // Every open is a fresh page identity, so a deep-link request may target the
  // same item after its nested route popped and rerun initialization without
  // clearing the selection when Navigator removes the previous page. Renaming
  // the selection keeps it, and so keeps its page.
  LocalKey _selectionKey = const ValueKey(0);
  LocalKey get selectionKey => _selectionKey;

  // Kept by the one pane hosting this controller.
  GlobalKey<NavigatorState>? _navigator;
  bool _detailActive = false;
  bool _compactSelection = false;

  NavigatorState? get _detail =>
      _detailActive ? _navigator?.currentState : null;

  /// Whether closing this pane's conversation would lose work: staged
  /// attachments, an upload, a voice note being recorded, or a sheet over it
  /// that holds work, such as a message being edited.
  bool get holdsWork {
    final navigator = _navigator?.currentState;
    return navigator != null && _holdsWork(navigator);
  }

  /// Whether a sheet or dialog over this pane's conversation holds work.
  bool get holdsWorkInSheet {
    final navigator = _navigator?.currentState;
    return navigator != null && _holdsWork(navigator, inSheet: true);
  }

  /// Whether hiding or covering this pane's conversation would lose work,
  /// such as a voice note being recorded. Staged attachments and uploads
  /// survive being hidden, so they don't count.
  bool get losesWorkWhenHidden {
    final navigator = _navigator?.currentState;
    return navigator != null && _losesWorkWhenHidden(navigator);
  }

  /// Returns a compact pane from its conversation to the list, without
  /// bypassing page vetoes or composer work. False when nothing closed.
  bool popCompactConversation() => _compactSelection && _popToFirst(_detail);

  /// Goes back in this pane's conversation as the system Back does: a page
  /// over it first, then the conversation itself, honoring page vetoes.
  void maybePopConversation() => unawaited(_detail?.maybePop());

  /// The navigator showing the selection and the pages over it, while a pane
  /// hosts it and its conversation is in use.
  NavigatorState? get detailNavigator => _detail;

  bool open(
    String id,
    WidgetBuilder builder, {
    bool animate = true,
    bool reopen = false,
  }) {
    if (onOpen?.call(id, reopen) == false) return false;
    if (id == selectedId && !reopen) return true;
    // Keyed by controller too: two panes' first opens of a chat must differ.
    _selectionKey = ValueKey((this, id, ++_request));
    selectedId = id;
    lastOpenedId = id;
    detailBuilder = builder;
    animateSelection = animate;
    notifyListeners();
    return true;
  }

  /// Reveals the selected conversation for an explicit open that keeps it.
  /// False when the pane refuses, as [onOpen] may.
  bool reveal() {
    final id = selectedId;
    return id == null || onOpen?.call(id, false) != false;
  }

  /// Names the selection [id] without replacing its page, for an open that
  /// lands on the page already showing it, so the list highlights the row
  /// that was tapped.
  void reselect(String id) {
    if (selectedId == null || selectedId == id) return;
    selectedId = id;
    lastOpenedId = id;
    notifyListeners();
  }

  void clear() {
    if (selectedId == null) return;
    selectedId = null;
    detailBuilder = null;
    notifyListeners();
  }

  @override
  void dispose() {
    detailCovered.dispose();
    _railRoute.dispose();
    _pushed.dispose();
    super.dispose();
  }
}

class ConversationPaneScope
    extends InheritedNotifier<ConversationPaneController> {
  ConversationPaneScope({
    required ConversationPaneController controller,
    required Widget child,
    bool active = true,
    super.key,
  }) : super(
         notifier: controller,
         child: _ConversationPaneActive(active: active, child: child),
       );

  /// Whether a compact detail is covering its list. A selection alone doesn't
  /// imply a cover: another workspace can be using the same controller.
  static bool listCoveredOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_ListCovered>()?.covered ??
      false;

  /// Only the selected page owns the pane's implicit root navigation.
  /// Imperatively pushed pages retain ordinary Back navigation.
  static bool isBaseRouteOf(BuildContext context) {
    final controller = maybeOf(context);
    final settings = ModalRoute.of(context)?.settings;
    return controller?.selectedId != null &&
        settings is Page &&
        settings.key == controller!.selectionKey;
  }

  /// Whether a header on this page offers Back. The selected page of a split
  /// view is the pane's content, so Back there would only empty it.
  static bool showsBackOf(BuildContext context) =>
      (!isBaseRouteOf(context) || !_isWide(context)) &&
      !(ModalRoute.of(context) is ConversationPageRoute &&
          maybeOf(context) != null &&
          ConversationRailBackScope.enabledOf(context));

  /// Keeps the native header surface alive across immediate sidebar selections.
  /// Conversation state still belongs to its separately keyed route.
  static GlobalKey? nativeHeaderKeyOf(BuildContext context) {
    final controller = maybeOf(context);
    if (!isBaseRouteOf(context) || !_isWide(context)) return null;
    return controller?._nativeHeaderKey;
  }

  /// A replaced zero-duration page can remain mounted until frame cleanup.
  /// It must relinquish the shared header before the next page adopts it.
  static bool isReplacedBaseRouteOf(BuildContext context) {
    final settings = ModalRoute.of(context)?.settings;
    return settings is _ConversationDetailPage &&
        !isBaseRouteOf(context) &&
        _isWide(context);
  }

  static bool _isWide(BuildContext context) => usesConversationPanes(
    context,
    windowSize: ProfileWorkspace.windowSizeOf(context),
  );

  /// Depends only on [active], which flips whenever a route covers the pane,
  /// so readers of [maybeOf] (rows, the list) don't rebuild with it.
  static bool isActiveOf(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<_ConversationPaneActive>()
          ?.active ??
      true;

  /// Whether the conversation is on screen, even under a sheet or other
  /// route: false only while the list or another tab hides it.
  static bool isShownOf(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<_ConversationPaneActive>()
          ?.shown ??
      true;

  /// [isActiveOf] read once, for callers outside build.
  static bool readActive(BuildContext context) =>
      context
          .getInheritedWidgetOfExactType<_ConversationPaneActive>()
          ?.active ??
      true;

  static ConversationPaneController? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<ConversationPaneScope>()
      ?.notifier;
}

class _ConversationPaneActive extends InheritedWidget {
  const _ConversationPaneActive({
    required this.active,
    this.shown = true,
    required super.child,
  });

  final bool active;
  final bool shown;

  @override
  bool updateShouldNotify(_ConversationPaneActive oldWidget) =>
      active != oldWidget.active || shown != oldWidget.shown;
}

/// Keeps both the list and its detail navigator mounted across compact/regular
/// layouts, so opening or closing Duo does not recreate the composer or thread.
class AdaptiveConversationPane extends HookConsumerWidget {
  const AdaptiveConversationPane({
    required this.controller,
    required this.list,
    this.active = true,
    this.strip,
    this.emptyLabel,
    this.listWidthFraction,
    this.preferredListWidth,
    this.persistentSelection = false,
    this.requireFoldForSplit = false,
    this.expandList = false,
    this.showPlaceholder = false,
    this.listToolbarSlots = 0,
    this.pauseCoveredList = true,
    this.detailBottomClearance = 0,
    super.key,
  });

  final bool persistentSelection;
  final bool requireFoldForSplit;
  final bool expandList;

  /// Keep the selected route mounted but inactive when the other list
  /// sharing this split view has no selection of its own.
  final bool showPlaceholder;

  /// Rail slots reserved for workspace controls that stay active in wide mode.
  final int listToolbarSlots;

  /// Whether a covered list pauses as a whole. When false, the list pauses
  /// its own slots with [PauseWhenCovered].
  final bool pauseCoveredList;

  /// Room conversations and their threads keep for controls drawn over the
  /// pane, such as a phone tab bar. Other routes over them don't get it.
  final double detailBottomClearance;

  /// Optional list share of the usable width; defaults to the compact sidebar.
  final double? listWidthFraction;

  /// Preferred sidebar width, capped at half the usable area for narrow windows.
  final double? preferredListWidth;

  /// Non-conversation destinations supply their own prompt.
  final String? emptyLabel;
  final FoldStrip? strip;
  final ConversationPaneController controller;
  final Widget list;
  final bool active;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // The detail stack belongs to its controller. A normal pop keeps the
    // old chat mounted during its reverse animation.
    final stackKeys = [controller];
    final lastDetailSize = useRef<Size?>(null);
    // Compact detail routes still mounted. A pop clears the selection as it
    // starts, so the detail stays onstage until its reverse transition ends.
    // Not disposed with the pane: a detail unmounting with the pane reports
    // after the frame, once the pane is gone.
    final mountedDetails = useMemoized(() => ValueNotifier(0), stackKeys);
    final routeObserver = useMemoized(
      appRouteObserver.createNestedObserver,
      stackKeys,
    );
    final screenObserver = useMemoized(
      ref.read(diagnosticScreenTrailProvider).observer,
      stackKeys,
    );
    // Lives with the navigator and reports to the current controller.
    final coverObserver = useMemoized(_DetailCoverObserver.new, stackKeys)
      ..covered = controller.detailCovered
      ..railRoute = controller._railRoute
      ..pushed = controller._pushed;
    useEffect(
      () => () {
        coverObserver.covered = null;
        coverObserver.railRoute = null;
        coverObserver.pushed = null;
      },
      [coverObserver],
    );
    useEffect(() => screenObserver.dispose, [screenObserver]);
    final navigator = useMemoized(() => GlobalKey<NavigatorState>(), stackKeys);
    final ownerRoute = ModalRoute.of(context);
    useEffect(() {
      final panes = ownerRoute == null
          ? null
          : (_routePanes[ownerRoute] ??= {});
      panes?.add(controller);
      return () => panes?.remove(controller);
    }, [ownerRoute, controller]);
    useEffect(() {
      return () {
        if (controller._navigator == navigator) {
          controller
            .._navigator = null
            .._detailActive = false
            .._compactSelection = false;
        }
      };
    }, [controller, navigator]);
    // The compact detail route that fully covers the list. While a detail
    // pushes, pops or follows a back swipe, the list stays painted beneath it.
    final coveringDetail = useValueNotifier<Route<Object?>?>(null, stackKeys);
    return ConversationPaneScope(
      controller: controller,
      active: active && (ModalRoute.isCurrentOf(context) ?? true),
      child: ListenableBuilder(
        listenable: controller,
        builder: (context, _) => LayoutBuilder(
          builder: (context, constraints) {
            final stripWidth = strip?.width ?? 0;
            final leftInset = strip?.side == FoldStripSide.left
                ? stripWidth
                : 0.0;
            final rightInset = strip?.side == FoldStripSide.right
                ? stripWidth
                : 0.0;
            final contentWidth = constraints.maxWidth - stripWidth;
            final wide =
                (!requireFoldForSplit || strip != null) &&
                usesConversationPanes(context, strip: strip);
            final workspace =
                wide &&
                    listWidthFraction == null &&
                    (strip == null || preferredListWidth != null)
                ? DuoWorkspaceSplit.of(context)
                : null;
            final book =
                workspace?.book ?? (wide ? bookDivisionOf(context) : null);
            final selected = controller.selectedId;
            final placeholder = wide && showPlaceholder && selected != null;
            final detailActive = active && !expandList && !placeholder;
            final detailShown =
                detailActive && (ModalRoute.isCurrentOf(context) ?? true);
            final popsWithList = detailActive && wide && persistentSelection;
            controller
              .._navigator = navigator
              .._detailActive = detailActive
              .._compactSelection = !wide && selected != null;
            // Pane surfaces meet at the fold so their header backdrops remain
            // continuous. Content insets below keep controls out of its bounds.
            final listWidth = workspace != null
                ? workspace.divider - leftInset
                : wide
                ? _splitListWidth(
                    contentWidth,
                    book,
                    leftInset,
                    preferredListWidth,
                    listWidthFraction,
                  )
                : constraints.maxWidth;
            final detailLeft = wide
                ? listWidth + leftInset + (book == null ? 1 : 0)
                : 0.0;
            final detailInsets = EdgeInsets.only(
              left: wide ? (book?.width ?? 0) / 2 : leftInset,
              right: rightInset,
            );
            Widget emptyDetail() => Material(
              color: context.colors.surface,
              child: Center(
                child:
                    (strip != null ||
                            workspace != null ||
                            (wide &&
                                defaultTargetPlatform == TargetPlatform.iOS)) &&
                        emptyLabel == null
                    ? Padding(
                        padding: detailInsets,
                        child: const _DuoConversationPrompt(),
                      )
                    : Text(
                        emptyLabel ?? _conversationPrompt,
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                          decoration: TextDecoration.none,
                        ),
                      ),
              ),
            );
            return TweenAnimationBuilder<Offset>(
              tween: Tween(end: Offset(listWidth, detailLeft)),
              duration: workspace == null && wide && !reduceMotionOf(context)
                  ? const Duration(milliseconds: 240)
                  : Duration.zero,
              curve: Curves.easeInOutCubic,
              builder: (context, geometry, _) {
                final listWidth = geometry.dx;
                final detailLeft = geometry.dy;
                // A different tab owns the divider while this navigator is
                // offstage. Keep its constraints and MediaQuery in sync.
                final freeze = expandList && workspace != null;
                final detailSize = freeze && lastDetailSize.value != null
                    ? lastDetailSize.value!
                    : Size(
                        constraints.maxWidth - detailLeft,
                        constraints.maxHeight,
                      );
                lastDetailSize.value = detailSize;
                final detailWidth = detailSize.width;
                return Stack(
                  fit: StackFit.expand,
                  children: [
                    Positioned(
                      left: 0,
                      top: 0,
                      bottom: 0,
                      width: expandList
                          ? constraints.maxWidth
                          : wide
                          ? listWidth + leftInset
                          : listWidth,
                      child: ValueListenableBuilder(
                        valueListenable: coveringDetail,
                        builder: (context, covering, list) => Offstage(
                          offstage:
                              !expandList &&
                              !wide &&
                              selected != null &&
                              (covering?.isActive ?? false),
                          child: list,
                        ),
                        child: _CoveredList(
                          covered: !expandList && !wide && selected != null,
                          pause: pauseCoveredList,
                          child: MediaQueryOverride(
                            transform: (media) => media.copyWith(
                              size: Size(
                                expandList ? constraints.maxWidth : listWidth,
                                constraints.maxHeight,
                              ),
                            ),
                            child: DuoToolbarScope(
                              showsAdjacentConversation:
                                  wide && detailActive && selected != null,
                              besideConversation: wide && !expandList,
                              strip: strip,
                              contentInsets: EdgeInsets.only(
                                left: leftInset,
                                right: wide && !expandList
                                    ? (book?.width ?? 0) / 2
                                    : rightInset,
                              ),
                              active:
                                  active &&
                                  (expandList ||
                                      selected == null ||
                                      (wide &&
                                          (persistentSelection ||
                                              listToolbarSlots > 0))) &&
                                  (ModalRoute.isCurrentOf(context) ?? true),
                              child: list,
                            ),
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      left: detailLeft,
                      top: 0,
                      height: detailSize.height,
                      width: detailWidth,
                      child: ValueListenableBuilder<int>(
                        valueListenable: mountedDetails,
                        builder: (context, mounted, detail) {
                          final shown =
                              !expandList &&
                              !placeholder &&
                              (wide || selected != null || mounted > 0);
                          return Offstage(
                            offstage: !shown,
                            child: TickerMode(enabled: shown, child: detail!),
                          );
                        },
                        child: MediaQueryOverride(
                          transform: (media) =>
                              media.copyWith(size: detailSize),
                          // A conversation hidden behind Home must not read
                          // what arrives while the user is elsewhere.
                          child: _ConversationPaneActive(
                            active: detailShown,
                            shown: detailActive,
                            child: DuoToolbarScope(
                              strip: strip,
                              leadingSlots: wide ? listToolbarSlots : 0,
                              contentInsets: detailInsets,
                              active: detailShown && selected != null,
                              child: Semantics(
                                container: true,
                                explicitChildNodes: true,
                                child: PopScope<Object?>(
                                  canPop:
                                      !detailActive ||
                                      selected == null ||
                                      (wide && persistentSelection),
                                  onPopInvokedWithResult: (didPop, result) {
                                    if (!didPop &&
                                        detailActive &&
                                        selected != null &&
                                        !(wide && persistentSelection)) {
                                      navigator.currentState!.maybePop(result);
                                    }
                                  },
                                  child: ExcludeFocus(
                                    excluding:
                                        !detailActive || selected == null,
                                    child: _BottomControlsClearance(
                                      clearance: detailBottomClearance,
                                      child: NavigatorPopHandler<Object?>(
                                        enabled: popsWithList,
                                        // Flutter still calls this when
                                        // disabled and another scope refused
                                        // the Back, so the pane that isn't
                                        // handling it must not pop.
                                        onPopWithResult: (result) {
                                          if (popsWithList) {
                                            navigator.currentState!.pop(result);
                                          }
                                        },
                                        child: Navigator(
                                          requestFocus:
                                              !expandList &&
                                              !placeholder &&
                                              selected != null,
                                          key: navigator,
                                          observers: [
                                            routeObserver,
                                            screenObserver,
                                            coverObserver,
                                          ],
                                          pages: [
                                            if (!(wide &&
                                                persistentSelection &&
                                                selected != null))
                                              _ConversationPlaceholderPage(
                                                key: const ValueKey(
                                                  'conversation-placeholder',
                                                ),
                                                // Compact panes show the list
                                                // through this page while a
                                                // detail pushes or pops.
                                                child: !wide
                                                    ? const SizedBox.shrink()
                                                    : emptyDetail(),
                                              ),
                                            if (selected != null)
                                              _ConversationDetailPage(
                                                key: controller.selectionKey,
                                                animate:
                                                    !wide &&
                                                    controller.animateSelection,
                                                backGestures: detailShown,
                                                child: _CoveringDetail(
                                                  covering: coveringDetail,
                                                  mounted: mountedDetails,
                                                  builder:
                                                      controller.detailBuilder!,
                                                ),
                                              ),
                                          ],
                                          onDidRemovePage: (page) {
                                            if (page.key ==
                                                controller.selectionKey) {
                                              controller.clear();
                                            }
                                          },
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    if (placeholder && !expandList)
                      Positioned(
                        left: detailLeft,
                        top: 0,
                        bottom: 0,
                        width: detailWidth,
                        child: emptyDetail(),
                      ),
                    if (wide && !expandList)
                      Positioned(
                        left: listWidth + leftInset,
                        top: 0,
                        bottom: 0,
                        width: 1,
                        child: IgnorePointer(
                          child: ColoredBox(
                            color: context.colors.outlineVariant,
                          ),
                        ),
                      ),
                  ],
                );
              },
            );
          },
        ),
      ),
    );
  }
}

/// Hides the compact list from input, focus and screen readers while a
/// detail sits above it, even during a transition that still paints it.
class _CoveredList extends StatelessWidget {
  const _CoveredList({
    required this.covered,
    required this.pause,
    required this.child,
  });

  final bool covered;
  final bool pause;
  final Widget child;

  @override
  Widget build(BuildContext context) => TickerMode(
    enabled: !(pause && covered),
    child: _ListCovered(
      covered: covered,
      child: IgnorePointer(
        ignoring: covered,
        child: ExcludeFocus(
          excluding: covered,
          child: ExcludeSemantics(
            excluding: covered,
            // A detail's keyboard must not relayout the list it covers. The
            // scope keeps the detail's focus from counting as the list's own.
            child: FocusScope(
              child: CoveredRouteKeyboardInsets(
                isCovered: covered,
                child: child,
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

/// Pauses [child] while a detail covers the compact list, when [enabled].
///
/// A ticker mode flip rebuilds every consumer below it, so a slot nobody can
/// see passes false to keep its mode steady through covers.
class PauseWhenCovered extends StatelessWidget {
  const PauseWhenCovered({
    required this.enabled,
    required this.child,
    super.key,
  });

  final bool enabled;
  final Widget child;

  @override
  Widget build(BuildContext context) => TickerMode(
    enabled: !enabled || !ConversationPaneScope.listCoveredOf(context),
    child: child,
  );
}

class _ListCovered extends InheritedWidget {
  const _ListCovered({required this.covered, required super.child});

  final bool covered;

  @override
  bool updateShouldNotify(_ListCovered oldWidget) =>
      oldWidget.covered != covered;
}

/// Derives [child]'s [MediaQuery] in a leaf, so the caller's build does not
/// depend on every field (keyboard insets change on each animation frame).
class MediaQueryOverride extends StatelessWidget {
  const MediaQueryOverride({
    required this.transform,
    required this.child,
    super.key,
  });

  final MediaQueryData Function(MediaQueryData) transform;
  final Widget child;

  @override
  Widget build(BuildContext context) =>
      MediaQuery(data: transform(MediaQuery.of(context)), child: child);
}

/// Reports its route as [covering] once the route fully covers the compact
/// list, and withdraws it while the route pushes, pops or follows a back swipe.
class _CoveringDetail extends HookWidget {
  const _CoveringDetail({
    required this.covering,
    required this.mounted,
    required this.builder,
  });

  final ValueNotifier<Route<Object?>?> covering;

  /// Counts mounted details. A popped route unmounts its content only once
  /// its reverse transition has finished.
  final ValueNotifier<int> mounted;
  final WidgetBuilder builder;

  @override
  Widget build(BuildContext context) {
    final route = ModalRoute.of(context);
    final navigator = Navigator.of(context);
    useEffect(() {
      // The count rebuilds an ancestor, which cannot rebuild while this
      // mounts or unmounts.
      WidgetsBinding.instance.addPostFrameCallback((_) => mounted.value++);
      return () =>
          WidgetsBinding.instance.addPostFrameCallback((_) => mounted.value--);
    }, [mounted]);
    useEffect(() {
      if (route == null) return null;
      void sync() {
        final settled =
            route.animation?.status != AnimationStatus.forward &&
            route.animation?.status != AnimationStatus.reverse &&
            !navigator.userGestureInProgress;
        if (settled && route.isCurrent) {
          covering.value = route;
        } else if (covering.value == route) {
          covering.value = null;
        }
      }

      void syncStatus(AnimationStatus _) {
        // An immediate pane pop can notify while Navigator builds. Its
        // covering listener is an ancestor, so update after that frame.
        final binding = WidgetsBinding.instance;
        if (binding.schedulerPhase == SchedulerPhase.persistentCallbacks) {
          binding.addPostFrameCallback((_) {
            if (context.mounted) sync();
          });
        } else {
          sync();
        }
      }

      route.animation?.addStatusListener(syncStatus);
      navigator.userGestureInProgressNotifier.addListener(sync);
      // An immediate route can settle before these listeners attach.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.mounted) sync();
      });
      return () {
        route.animation?.removeStatusListener(syncStatus);
        navigator.userGestureInProgressNotifier.removeListener(sync);
      };
    }, [route, navigator]);
    // Page updates during divider drags should only rebuild the chat when
    // its own dependencies (such as the visible pane size) change.
    return useMemoized(() => Builder(builder: builder), [builder]);
  }
}

/// A stable route below the conversation. Its own Material fills the wide
/// pane. A transparent route lets Android paint the compact list underneath.
class _ConversationPlaceholderPage extends MaterialPage<void> {
  const _ConversationPlaceholderPage({required super.child, super.key});

  @override
  Route<void> createRoute(BuildContext context) =>
      _ConversationPlaceholderRoute(this);
}

class _ConversationPlaceholderRoute extends PageRoute<void>
    with MaterialRouteTransitionMixin<void> {
  _ConversationPlaceholderRoute(_ConversationPlaceholderPage page)
    : super(settings: page);

  @override
  bool get opaque => false;

  @override
  bool get maintainState => true;

  @override
  Widget buildContent(BuildContext context) =>
      (settings as _ConversationPlaceholderPage).child;
}

/// Keeps the route identity stable across layout changes. Sidebar selections
/// are immediate; compact navigation retains the platform push and back swipe.
class _ConversationDetailPage extends MaterialPage<void> {
  const _ConversationDetailPage({
    required this.animate,
    required this.backGestures,
    required super.child,
    super.key,
  });

  final bool animate;

  /// False while another route covers the pane's own route. The chat is still
  /// current in the pane's navigator then, and would otherwise claim a Back
  /// gesture meant for the page on top.
  final bool backGestures;

  @override
  Route<void> createRoute(BuildContext context) =>
      _ConversationDetailRoute(this);
}

class _ConversationDetailRoute extends MaterialPageRoute<void> {
  _ConversationDetailRoute(_ConversationDetailPage page)
    : super(builder: (_) => page.child, settings: page);

  _ConversationDetailPage get _page => settings as _ConversationDetailPage;

  @override
  Widget buildContent(BuildContext context) =>
      _ClearsBottomControls(child: _page.child);

  @override
  bool get popGestureEnabled => _page.backGestures && super.popGestureEnabled;

  @override
  Duration get transitionDuration =>
      _page.animate ? super.transitionDuration : Duration.zero;

  @override
  Duration get reverseTransitionDuration =>
      _page.animate ? super.reverseTransitionDuration : Duration.zero;

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => super.buildTransitions(
    context,
    _page.animate ? animation : kAlwaysCompleteAnimation,
    secondaryAnimation,
    child,
  );
}

final _pinPopGuards = <Route<dynamic>, Set<bool Function()>>{};
final _coverGuards = <Route<dynamic>, Set<bool Function()>>{};

/// Keeps pin navigation from discarding transient composer state on this route.
/// [lostWhenCovered] is work that covering the route discards too, like a
/// recording; it also keeps the route.
void usePinPopGuard(
  BuildContext context,
  bool Function() shouldKeepRoute, {
  bool Function()? lostWhenCovered,
}) {
  final route = ModalRoute.of(context);
  final current = useRef(shouldKeepRoute)..value = shouldKeepRoute;
  final covered = useRef(lostWhenCovered)..value = lostWhenCovered;
  useEffect(() {
    if (route == null) return null;
    bool lost() => covered.value?.call() ?? false;
    bool guard() => current.value() || lost();
    void add(Map<Route<dynamic>, Set<bool Function()>> to, bool Function() g) =>
        (to[route] ??= {}).add(g);
    void remove(Map<Route<dynamic>, Set<bool Function()>> from, Object g) {
      final guards = from[route]?..remove(g);
      if (guards != null && guards.isEmpty) from.remove(route);
    }

    add(_pinPopGuards, guard);
    add(_coverGuards, lost);
    return () {
      remove(_pinPopGuards, guard);
      remove(_coverGuards, lost);
    };
  }, [route]);
}

/// A pin returns to the existing chat page, preserving its composer and history.
void openPinnedConversation(
  BuildContext context,
  String id,
  WidgetBuilder builder,
) {
  final pane = ConversationPaneScope.maybeOf(context);
  if (pane != null && pane.selectedId == id) {
    pane._detail?.popUntil(
      (route) =>
          route.settings is Page ||
          route.isFirst ||
          route is! PageRoute ||
          routeHoldsWork(route),
    );
    return;
  }
  openConversationPane(context, id, builder);
}

/// Opens a result in its workspace's detail pane, or an ordinary pushed route.
Future<void> openConversationPane(
  BuildContext context,
  String selectionId,
  WidgetBuilder builder, {
  bool reopen = false,
}) async {
  final pane = ConversationPaneScope.maybeOf(context);
  if (pane != null) {
    pane.open(selectionId, builder, reopen: reopen);
  } else {
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: builder));
  }
}

/// A list/detail workspace for destinations such as Search and Inbox.
class AdaptiveConversationDestination extends HookConsumerWidget {
  const AdaptiveConversationDestination({
    required this.child,
    this.emptyLabel,
    this.listWidthFraction,
    this.controller,
    this.persistentSelection = false,
    this.requireFoldForSplit = false,
    this.listToolbarSlots = 0,
    this.preferredListWidth,
    this.detailBottomClearance = 0,
    super.key,
  });

  /// Optional list share of the usable width; defaults to the compact sidebar.
  final ConversationPaneController? controller;

  /// See [AdaptiveConversationPane.detailBottomClearance].
  final double detailBottomClearance;
  final bool persistentSelection;
  final bool requireFoldForSplit;

  /// Rail slots reserved for workspace controls that stay active in wide mode.
  final int listToolbarSlots;

  /// Preferred sidebar width, capped to preserve room for its detail pane.
  final double? preferredListWidth;
  final double? listWidthFraction;
  final String? emptyLabel;
  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ownedController = useMemoized(ConversationPaneController.new);
    useEffect(() => ownedController.dispose, [ownedController]);
    final controller = this.controller ?? ownedController;
    final strip = FoldGeometry.of(context).strip;
    return ColoredBox(
      color: context.colors.surface,
      child: DuoWorkspaceScaffold(
        navigationBuilder: (_, _) => const SizedBox.shrink(),
        body: MediaQueryOverride(
          transform: (media) => media.removePadding(
            removeLeft: strip?.side == FoldStripSide.left,
            removeRight: strip?.side == FoldStripSide.right,
          ),
          child: AdaptiveConversationPane(
            active: DuoToolbarScope.maybeOf(context)?.active ?? true,
            controller: controller,
            persistentSelection: persistentSelection,
            requireFoldForSplit: requireFoldForSplit,
            listToolbarSlots: listToolbarSlots,
            detailBottomClearance: detailBottomClearance,
            emptyLabel: emptyLabel,
            listWidthFraction: listWidthFraction,
            preferredListWidth: preferredListWidth,
            strip: strip,
            list: child,
          ),
        ),
      ),
    );
  }
}
