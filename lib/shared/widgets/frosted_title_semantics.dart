part of 'frosted_app_bar.dart';

Widget _pageHeading({required Widget child}) =>
    Semantics(namesRoute: true, header: true, headingLevel: 1, child: child);

// Some Flutter bars (e.g. Settings on Android) only supply a native title.
// Keep the row mounted when the visible title changes during a scroll.
Widget _titleRowSemantics(Widget row, String? fallback) {
  final needsHeading = fallback != null && fallback.isNotEmpty;
  return Semantics(
    namesRoute: needsHeading ? true : null,
    label: needsHeading ? fallback : null,
    header: needsHeading ? true : null,
    headingLevel: needsHeading ? 1 : null,
    explicitChildNodes: needsHeading,
    child: row,
  );
}
