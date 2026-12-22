import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// Supplies whether vertical content has moved beneath a frosted app bar.
class FrostedScrollUnderScope extends InheritedWidget {
  const FrostedScrollUnderScope({
    super.key,
    required this.isScrolledUnder,
    this.bottomDepth,
    required super.child,
  });

  final bool isScrolledUnder;

  /// How far the conversation extends under its floating composer.
  /// Only the backdrop follows this value while scrolling.
  final ValueListenable<double>? bottomDepth;

  static FrostedScrollUnderScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<FrostedScrollUnderScope>();

  @override
  bool updateShouldNotify(FrostedScrollUnderScope oldWidget) =>
      isScrolledUnder != oldWidget.isScrolledUnder ||
      bottomDepth != oldWidget.bottomDepth;
}
