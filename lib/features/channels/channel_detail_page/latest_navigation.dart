part of '../channel_detail_page.dart';

void Function({String? targetMessageId, bool afterArrival}) _useScrollToLatest(
  BuildContext context, {
  required ItemScrollController itemScrollController,
  required ObjectRef<bool> isAutoScrolling,
  required int? Function(String?) reversedIndexOf,
  required double Function({double? inset}) latestAlignment,
  required double Function() timelineBottomInset,
  required bool Function() mayFollowLatest,
  required VoidCallback onStart,
  required ValueChanged<int> onArrived,
}) {
  final latestNavigationRequest = useState(0);
  final latestNavigationTargetId = useRef<String?>(null);

  Future<void> performLatestNavigation({double? arrivalInset}) async {
    if (!context.mounted || !itemScrollController.isAttached) {
      isAutoScrolling.value = false;
      return;
    }
    try {
      // A link or drag can take priority while an arrival waits for layout.
      if (arrivalInset != null && !mayFollowLatest()) return;
      final targetIndex = reversedIndexOf(latestNavigationTargetId.value) ?? 0;
      if (latestNavigationTargetId.value != null) {
        itemScrollController.jumpTo(
          index: targetIndex,
          // Index zero already includes the composer padding.
          alignment: targetIndex == 0 ? 0 : latestAlignment(),
        );
        return;
      }
      await itemScrollController.scrollTo(
        index: targetIndex,
        alignment: latestAlignment(inset: arrivalInset),
        duration: jumpToLatestScrollDuration,
        curve: jumpToLatestScrollCurve,
      );
      if (context.mounted) onArrived(targetIndex);
    } finally {
      isAutoScrolling.value = false;
    }
  }

  final latestNavigation = useRef(performLatestNavigation);
  latestNavigation.value = performLatestNavigation;

  void scrollToLatest({String? targetMessageId, bool afterArrival = false}) {
    if (!itemScrollController.isAttached || isAutoScrolling.value) return;
    isAutoScrolling.value = true;
    onStart();
    latestNavigationTargetId.value = targetMessageId;
    if (afterArrival && targetMessageId == null) {
      // The inset read here is the padding this frame was laid out with.
      // The microtask runs after the list has reported this frame's item
      // positions and the viewport height has updated, so the inset, the
      // viewport height and the positions all describe the same frame.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!context.mounted) return;
        final inset = timelineBottomInset();
        scheduleMicrotask(() {
          if (context.mounted) {
            unawaited(latestNavigation.value(arrivalInset: inset));
          }
        });
      });
      WidgetsBinding.instance.ensureVisualUpdate();
    } else {
      latestNavigationRequest.value += 1;
    }
  }

  useEffect(() {
    if (latestNavigationRequest.value == 0) return null;
    var cancelled = false;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (cancelled) return;
      unawaited(performLatestNavigation());
    });
    return () => cancelled = true;
  }, [latestNavigationRequest.value]);

  return scrollToLatest;
}
