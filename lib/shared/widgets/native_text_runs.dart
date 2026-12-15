import 'package:flutter/material.dart';

/// A widget a [WidgetSpan] draws in place of source text, described for a
/// native text view that cannot host Flutter widgets.
///
/// The span keeps its source characters (one placeholder for the span, the
/// rest as hidden text), so the native view draws the chip over the first
/// character and keeps every offset equal to the controller's.
abstract interface class NativeTextChipSource {
  NativeTextChip nativeChip(BuildContext context);
}

/// How a native text view draws one chip.
class NativeTextChip {
  const NativeTextChip({
    required this.label,
    required this.semanticsLabel,
    required this.ink,
    required this.fill,
    required this.cornerRadius,
    this.border,
    this.fontWeight = 500,
    this.iconCodePoint,
    this.iconFontFamily,
  });

  final String label;
  final String semanticsLabel;
  final Color ink;
  final Color fill;
  final Color? border;
  final double cornerRadius;
  final int fontWeight;

  /// A glyph drawn before [label] from the bundled icon font [iconFontFamily].
  final int? iconCodePoint;
  final String? iconFontFamily;
}

/// The styling of a text span tree as ranges over the controller's text, for
/// a native text view to apply as attributes.
class NativeStyledText {
  const NativeStyledText({
    required this.runs,
    required this.spoken,
    required this.length,
  });

  /// Maps of `start`, `end` and the attributes that differ from the base
  /// style, in text order.
  final List<Map<String, Object?>> runs;

  /// What a screen reader should speak: the text with each chip replaced by
  /// its semantics label and hidden source left out.
  final String spoken;

  /// UTF-16 length the walk covered. Equals the controller's text length when
  /// the span tree keeps one character per source character.
  final int length;
}

/// Flattens [root] into [NativeStyledText].
///
/// [root]'s own style is the base style the native view already shows, so a
/// run lists only what a span changes: family, size, weight, italic, color,
/// background, underline, strike-through and letter spacing. A [WidgetSpan]
/// whose child is a [NativeTextChipSource] becomes a run with a `chip`.
NativeStyledText nativeStyledText(
  BuildContext context,
  InlineSpan root, {
  required TextScaler scaler,
}) {
  assert(root is TextSpan && root.style != null, 'The root span needs a style');
  final base = (root as TextSpan).style!;
  final runs = <Map<String, Object?>>[];
  final spoken = StringBuffer();
  var offset = 0;

  void add(int start, int end, Map<String, Object?> attributes) {
    if (attributes.isEmpty || start >= end) return;
    if (runs.isNotEmpty) {
      final last = runs.last;
      if (last['end'] == start && _sameAttributes(last, attributes)) {
        last['end'] = end;
        return;
      }
    }
    runs.add({'start': start, 'end': end, ...attributes});
  }

  void walk(InlineSpan span, TextStyle inherited) {
    final style = span.style == null ? inherited : inherited.merge(span.style);
    if (span is TextSpan) {
      final text = span.text;
      if (text != null && text.isNotEmpty) {
        add(offset, offset + text.length, _attributes(style, base, scaler));
        spoken.write(span.semanticsLabel ?? text);
        offset += text.length;
      }
      for (final child in span.children ?? const <InlineSpan>[]) {
        walk(child, style);
      }
    } else if (span is WidgetSpan) {
      final child = span.child;
      if (child is NativeTextChipSource) {
        // A chip widget is not a subtype of NativeTextChipSource's Widget bound,
        // so the check does not promote.
        final chip = (child as NativeTextChipSource).nativeChip(context);
        add(offset, offset + 1, {
          ..._attributes(style, base, scaler),
          'chip': {
            'label': chip.label,
            'ink': chip.ink.toARGB32(),
            'fill': chip.fill.toARGB32(),
            if (chip.border != null) 'border': chip.border!.toARGB32(),
            'radius': chip.cornerRadius,
            'weight': chip.fontWeight,
            'size': scaler.scale(style.fontSize ?? 14),
            if (chip.iconCodePoint != null) 'icon': chip.iconCodePoint,
            if (chip.iconFontFamily != null) 'iconFont': chip.iconFontFamily,
          },
        });
        spoken.write(chip.semanticsLabel);
      }
      offset += 1;
    }
  }

  walk(root, const TextStyle());
  return NativeStyledText(
    runs: runs,
    spoken: spoken.toString(),
    length: offset,
  );
}

bool _sameAttributes(Map<String, Object?> run, Map<String, Object?> other) {
  if (run.containsKey('chip') || other.containsKey('chip')) return false;
  if (run.length - 2 != other.length) return false;
  for (final entry in other.entries) {
    if (run[entry.key] != entry.value) return false;
  }
  return true;
}

Map<String, Object?> _attributes(
  TextStyle style,
  TextStyle base,
  TextScaler scaler,
) {
  final decoration = style.decoration;
  final underline = decoration?.contains(TextDecoration.underline) ?? false;
  final strike = decoration?.contains(TextDecoration.lineThrough) ?? false;
  return {
    if (style.fontFamily != base.fontFamily) 'family': style.fontFamily,
    if (style.fontSize != base.fontSize)
      'size': scaler.scale(style.fontSize ?? 14),
    if (style.fontWeight != base.fontWeight)
      'weight': (style.fontWeight ?? FontWeight.w400).value,
    if (style.fontStyle == FontStyle.italic &&
        base.fontStyle != FontStyle.italic)
      'italic': true,
    if (style.color != base.color && style.color != null)
      'color': style.color!.toARGB32(),
    if (style.backgroundColor != null)
      'background': style.backgroundColor!.toARGB32(),
    if (underline) 'underline': true,
    if (strike) 'strike': true,
    if (style.letterSpacing != base.letterSpacing)
      'spacing': style.letterSpacing ?? 0,
  };
}
