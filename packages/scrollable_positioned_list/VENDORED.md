Vendored from https://pub.dev/packages/scrollable_positioned_list version 0.3.8
(upstream source https://github.com/google/flutter.widgets/tree/master/packages/scrollable_positioned_list,
pub.dev archive sha256 `1b54d5f1329a1e263269abc9e2543d90806131aa14fe7c6062a8054d57249287`,
BSD-3-Clause license in `LICENSE`).

## Local modifications

1. **Stable item identity (`itemKeyBuilder`, `findItemIndex`)**:
   - `RegisteredElementWidget` carries `index` explicitly instead of casting
     `widget.key as ValueKey<int>`.
   - `PositionedList` and `ScrollablePositionedList.builder` accept
     `itemKeyBuilder` and `findItemIndex` and pass `findChildIndexCallback` to
     the leading and trailing `SliverList` delegates so prepended items keep
     existing row elements mounted when their indices shift.

2. **Deferred prefetch (`cacheOffscreenItems`)**: thread entry lays out
   the first viewport of replies before filling the cache on the next
   frame. Other lists retain the default throughout.

Upstream's default 2-viewport cache extent and `_startScroll` fade behavior are
kept unchanged. Smaller cache extents and clamped fade legs were intentionally
not retained here: clamping both fade legs can produce zero-travel no-op jumps
at list edges, and a smaller cache sends nearby jumps (0.5–2 viewports) through
the cross-fade path instead of direct scrolling.
