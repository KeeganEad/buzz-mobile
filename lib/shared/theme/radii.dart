/// Border radius constants matching desktop shadcn "New York" style.
/// Desktop uses --radius: 0.625rem (10px) as base:
///   lg = 10px, md = 8px, sm = 6px
class Radii {
  /// Current desktop --corner-control (1.25rem at the default scale).
  static const double control = 20.0;

  /// Material extra-large corners on dialogs, sheets and detached rows.
  static const double extraLarge = 28.0;

  /// Capsule radius for 56-point navigation controls.
  static const double navigationCapsule = extraLarge;

  /// Desktop --radius-chip: filter and quick-choice chips.
  static const double chip = 12.0;

  /// Desktop --corner-row: navigation and list rows.
  static const double row = 16.0;

  /// Small radius for compact UI elements.
  static const double xs = 4.0;
  static const double lg = 10.0;
  static const double md = 8.0;
  static const double sm = 6.0;

  /// Shared strong radius for grouped rows, fields, and utility containers.
  static const double container = 22.0;
  static const double card = container; // Backwards-compatible card alias.
  static const double popover = container;
  static const double dialog = 24.0; // desktop uses rounded-3xl for dialogs

  /// Fully rounds pills, circles, and other capsule shapes.
  static const double full = 999.0;
}
