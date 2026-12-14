part of '../channel_detail_page.dart';

void Function({String? targetMessageId, bool afterArrival}) _useScrollToLatest(
  BuildContext context, {
  required ItemScrollController itemScrollController,
  required ObjectRef<bool> isAutoScrolling,
  required int? Function(String?) reversedIndexOf,
  required double Function() latestAlignment,
  required VoidCallback onStart,
  required ValueChanged<int> onArrived,
}) {
  final latestNavigationRequest = useState(0);
  final latestNavigationTargetId = useRef<String?>(null);

  Future<void> performLatestNavigation() async {
    if (!context.mounted || !itemScrollController.isAttached) {
      isAutoScrolling.value = false;
      return;
    }
    try {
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
        alignment: latestAlignment(),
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
      // Let the new row report its position before using the same scroll
      // path. The next frame needn't rebuild the list to run this callback.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.mounted) unawaited(latestNavigation.value());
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
