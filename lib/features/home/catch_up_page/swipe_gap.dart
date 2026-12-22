part of '../catch_up_page.dart';

/// A swipe that just marked a card read, until the feed update it caused.
class _SwipedCard {
  const _SwipedCard({required this.id, required this.height});
  final String id;
  final double height;
}

/// The space a swiped card left above the card that followed it.
class _SwipeGap {
  const _SwipeGap({required this.below, required this.height});
  final String below;
  final double height;
}

/// Pads [child] by what is left of [gap] while the feed's [closing] runs, so
/// the cards below a removed card slide up. Rows without a gap listen to
/// nothing, and keep the same shape so a card is not remounted.
class _SwipeGapAbove extends StatelessWidget {
  const _SwipeGapAbove({
    required super.key,
    required this.gap,
    required this.closing,
    required this.child,
  });
  final _SwipeGap? gap;
  final Animation<double> closing;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final gap = this.gap;
    return AnimatedBuilder(
      animation: gap == null ? kAlwaysCompleteAnimation : closing,
      child: child,
      builder: (context, child) => Padding(
        padding: EdgeInsets.only(
          top: gap == null
              ? 0
              : gap.height *
                    (1 - Curves.easeInOutCubic.transform(closing.value)),
        ),
        child: child,
      ),
    );
  }
}
