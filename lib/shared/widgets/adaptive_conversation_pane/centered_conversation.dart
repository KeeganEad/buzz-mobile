part of '../adaptive_conversation_pane.dart';

/// Fades the whole window to the chat surface while the native route moves
/// the centered conversation. Back gestures drive the same animation in reverse.
///
/// Nested conversation pages share a full-width navigator and the same body insets.
class CenteredConversationRoute extends MaterialPageRoute<void> {
  CenteredConversationRoute({required super.builder});

  final _column = GlobalKey<NavigatorState>();
  final _observer = appRouteObserver.createNestedObserver();
  late final _first = _CenteredFirstPageRoute(this);

  /// The centered route whose first page [context] is in, if any.
  static CenteredConversationRoute? ofFirstPage(BuildContext context) =>
      switch (ModalRoute.of(context)) {
        _CenteredFirstPageRoute(:final column) => column,
        _ => null,
      };

  // A page pushed inside the column, or a veto from the conversation, takes
  // Back first. The swipe is disabled until the column is back at its start.
  @override
  RoutePopDisposition get popDisposition =>
      _first.navigator != null &&
          (!_first.isCurrent ||
              _first.popDisposition == RoutePopDisposition.doNotPop)
      ? RoutePopDisposition.doNotPop
      : super.popDisposition;

  @override
  void onPopInvokedWithResult(bool didPop, void result) {
    if (!didPop) _column.currentState?.maybePop();
    super.onPopInvokedWithResult(didPop, result);
  }

  // Reduce Motion paints the backdrop at once only while opening.
  var _opened = false;

  @override
  TickerFuture didPush() => super.didPush()..then((_) => _opened = true);

  @override
  Widget buildContent(BuildContext context) {
    // The column's pages are current inside it even while another route
    // covers the whole conversation.
    final current = ModalRoute.isCurrentOf(context) ?? true;
    return CenteredConversationColumn(
      fullWidthNavigation: true,
      // A sheet that keeps the chat's controls leaves them in the rail.
      active: current || BottomUpPageRoute.hasRetainedControls(_first),
      child: _ConversationPaneActive(
        active: current,
        child: Navigator(
          key: _column,
          observers: [_observer],
          onGenerateInitialRoutes: (_, _) => [_first],
        ),
      ),
    );
  }

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    // iOS reports Reduce Motion separately from disabled animations.
    final reduceMotion =
        MediaQuery.disableAnimationsOf(context) ||
        WidgetsBinding
            .instance
            .platformDispatcher
            .accessibilityFeatures
            .reduceMotion;
    return Stack(
      fit: StackFit.expand,
      children: [
        IgnorePointer(
          child: ListenableBuilder(
            listenable: animation,
            builder: (context, backdrop) => Opacity(
              key: const ValueKey('conversation-backdrop-fade'),
              // Closing, including a back swipe and its cancel, still follows
              // the route so Home appears as it goes.
              opacity: reduceMotion && !_opened ? 1 : animation.value,
              child: backdrop,
            ),
            child: ColoredBox(color: Theme.of(context).scaffoldBackgroundColor),
          ),
        ),
        super.buildTransitions(context, animation, secondaryAnimation, child),
      ],
    );
  }
}

/// The conversation a [CenteredConversationRoute] opens with. Back from it
/// closes the whole route, so it returns to Home rather than an empty column.
class _CenteredFirstPageRoute extends MaterialPageRoute<void> {
  _CenteredFirstPageRoute(this.column) : super(builder: column.builder);

  final CenteredConversationRoute column;

  @override
  void install() {
    super.install();
    addLocalHistoryEntry(LocalHistoryEntry(onRemove: _close));
  }

  void _close() {
    final navigator = column.navigator;
    if (column.isCurrent) {
      navigator?.pop();
    } else if (column.isActive) {
      navigator?.removeRoute(column);
    }
  }
}

/// Centers the usable Messages detail width in the open Duo window.
///
/// Every pose builds the same wrappers, so folding or rotating keeps the
/// conversation, its composer and its scroll position mounted.
class CenteredConversationColumn extends StatelessWidget {
  const CenteredConversationColumn({
    super.key,
    this.active = true,
    this.fullWidthNavigation = false,
    required this.child,
  });

  /// Lets conversation scaffolds draw their header across the open Duo.
  final bool fullWidthNavigation;

  /// Whether the column's rail controls are live.
  final bool active;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final view = View.of(context);
    final size = view.physicalSize / view.devicePixelRatio;
    final strip = FoldGeometry.of(context).strip;
    final book = bookDivisionOf(context);
    final media = MediaQuery.of(context);
    final parent = DuoToolbarScope.maybeOf(context);
    final centered =
        size.width > size.height &&
        (strip != null || book != null) &&
        usesConversationPanes(context, strip: strip, windowSize: size);
    double? width;
    if (centered) {
      final available = size.width - (strip?.width ?? 0);
      final leftInset = strip?.side == FoldStripSide.left ? strip!.width : 0.0;
      final list = _splitListWidth(
        available,
        book,
        leftInset,
        strip == null ? null : duoMessagesListWidth,
        null,
      );
      width = available - list - (book == null ? 1 : book.width / 2);
    }
    return Center(
      child: SizedBox(
        width: fullWidthNavigation ? double.infinity : width ?? double.infinity,
        height: double.infinity,
        child: MediaQuery(
          data: width == null
              ? media
              : media.copyWith(
                  size: Size(width, size.height),
                  padding: media.padding.copyWith(left: 0, right: 0),
                  viewPadding: media.viewPadding.copyWith(left: 0, right: 0),
                ),
          child: DuoToolbarScope(
            strip: strip,
            active: active && (parent?.active ?? true),
            leadingSlots: width == null ? parent?.leadingSlots ?? 0 : 0,
            contentInsets: width == null
                ? duoContentInsetsOf(context)
                : fullWidthNavigation
                ? EdgeInsets.symmetric(horizontal: (size.width - width) / 2)
                : EdgeInsets.zero,
            child: child,
          ),
        ),
      ),
    );
  }
}
