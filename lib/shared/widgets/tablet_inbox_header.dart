import 'dart:ui' show ImageFilter;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show StandardMessageCodec;
import 'package:flutter_hooks/flutter_hooks.dart';

import '../theme/theme.dart';
import 'filter_chip_bar.dart';
import 'fixed_during_inbox_swipe.dart';
import 'ios_navigation_bar.dart';
import 'reduce_motion.dart';
import 'top_level_page_header.dart';

part 'tablet_inbox_header/header_delegate.dart';
part 'tablet_inbox_header/toolbar_material_fade.dart';

/// Shared by the pinned date's backing and the lower edge of the toolbar.
const inboxDateOverlap = Grid.gutter;

class TabletInboxHeader extends StatelessWidget {
  const TabletInboxHeader({
    super.key,
    required this.toolbar,
    required this.segments,
    required this.surface,
    this.hasDates = false,
    this.isUpdates = false,
  });
  final bool hasDates;
  final bool isUpdates;
  final Widget toolbar;
  final Widget? segments;
  final Color surface;

  // Keep part of the first heading's spacing with the floating tabs so a
  // pinned date clears the underline when the tabs return mid-list.
  double get dateGap => hasDates && segments != null ? Grid.gutter : 0;

  @override
  Widget build(BuildContext context) {
    return SliverPersistentHeader(
      pinned: true,
      floating: true,
      delegate: _TabletHeaderDelegate(
        this,
        phoneFilterToolbarHeight(context),
        segments == null
            ? 0
            : Grid.half + FilterChipBar.slidingFilterHeight(context),
      ),
    );
  }
}
