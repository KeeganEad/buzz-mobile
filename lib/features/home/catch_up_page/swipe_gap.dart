part of '../catch_up_page.dart';

/// A swipe that just marked a card read, until the feed update it caused.
class _SwipedCard {
  const _SwipedCard({required this.id, required this.height});
  final String id;
  final double height;
}

/// A null follower places the gap after the list, or above the caught-up view.
class _SwipeGap {
  const _SwipeGap({required this.below, required this.height});
  final String? below;
  final double height;
}

/// The card has already left horizontally. Fade only its confirmation as
/// the remaining cards (or the caught-up heading) slide up into its place.
class _ClosingSwipe extends StatelessWidget {
  const _ClosingSwipe({required this.height, required this.closing});

  final double height;
  final Animation<double> closing;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: closing,
    child: ExcludeSemantics(
      child: IgnorePointer(child: InboxReadSwipe.completedRead(context)),
    ),
    builder: (context, child) {
      final t = closing.value;
      if (t == 1) return const SizedBox.shrink();
      return SizedBox(
        height: height * (1 - UnreadExit.collapseCurve.transform(t)),
        child: Opacity(
          opacity: 1 - UnreadExit.fadeCurve.transform(t),
          child: Padding(
            padding: const EdgeInsetsDirectional.only(
              end: Grid.sm,
              bottom: Grid.half,
            ),
            child: Align(
              alignment: AlignmentDirectional.centerEnd,
              child: child,
            ),
          ),
        ),
      );
    },
  );
}
