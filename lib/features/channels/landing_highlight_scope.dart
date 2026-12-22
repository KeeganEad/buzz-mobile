import 'package:flutter/widgets.dart';

/// Gives highlighted rows the page's landing tint.
class LandingHighlightScope extends InheritedWidget {
  const LandingHighlightScope({
    super.key,
    required this.tint,
    required super.child,
  });

  final Animation<Decoration> tint;

  // Rows read the tint only when their highlight flag changes, which
  // rebuilds them anyway, so nothing depends on this widget.
  @override
  bool updateShouldNotify(LandingHighlightScope oldWidget) => false;
}
