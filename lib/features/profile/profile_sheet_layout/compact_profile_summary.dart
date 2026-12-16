part of '../profile_sheet_layout.dart';

/// A summary repeated in the details below the expanded profile header.
class CompactProfileSummary extends StatelessWidget {
  const CompactProfileSummary({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final scope = context
        .dependOnInheritedWidgetOfExactType<_CompactProfileScope>();
    final native = NativeProfileSheet.maybeOf(context);
    if (native?.compactVisibility case final visibility?) {
      return ValueListenableBuilder<double>(
        valueListenable: visibility,
        child: child,
        builder: (_, value, content) => _fade(value, content!),
      );
    }
    if (scope == null && native == null) return child;
    return _fade(scope?.visibility ?? (native!.expanded ? 0 : 1), child);
  }

  Widget _fade(double visibility, Widget content) => ClipRect(
    child: Align(
      heightFactor: visibility,
      child: Opacity(opacity: visibility, child: content),
    ),
  );
}
