part of '../channel_detail_page.dart';

// The reversed timeline grows upward. Correct during viewport layout so even
// the first spring frame paints the opening at the original screen position.
class _DetailsScrollPhysics extends ScrollPhysics {
  const _DetailsScrollPhysics(this.growth, {super.parent});
  final double Function() growth;

  @override
  _DetailsScrollPhysics applyTo(ScrollPhysics? ancestor) =>
      _DetailsScrollPhysics(growth, parent: buildParent(ancestor));

  @override
  double adjustPositionForNewDimensions({
    required ScrollMetrics oldPosition,
    required ScrollMetrics newPosition,
    required bool isScrolling,
    required double velocity,
  }) {
    final delta = growth();
    if (!isScrolling && delta != 0) {
      return (newPosition.pixels + delta).clamp(
        newPosition.minScrollExtent,
        newPosition.maxScrollExtent,
      );
    }
    return super.adjustPositionForNewDimensions(
      oldPosition: oldPosition,
      newPosition: newPosition,
      isScrolling: isScrolling,
      velocity: velocity,
    );
  }
}

// The loader's integer key cannot collide with a message id.
class _TimelineRowKeys {
  _TimelineRowKeys(this.entries)
    : indices = {
        for (var i = 0; i < entries.length; i++)
          entries[i].first.message.id: entries.length - 1 - i,
      };
  final List<List<MainTimelineEntry>> entries;
  final Map<String, int> indices;
  Key keyAt(int index) {
    final chron = entries.length - 1 - index;
    return chron < 0
        ? const ValueKey<int>(0)
        : ValueKey<String>(entries[chron].first.message.id);
  }

  int? indexOf(Key key, bool hasLoader) {
    if (key == const ValueKey<int>(0)) return hasLoader ? entries.length : null;
    return key is ValueKey<String> ? indices[key.value] : null;
  }
}

Widget _withTimelineInset(
  ValueListenable<double>? dock,
  double Function() bottom,
  Widget Function(double) builder,
) => HookBuilder(
  builder: (_) {
    useListenable(dock);
    return builder(bottom());
  },
);
