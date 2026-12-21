import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'buzz_tokens.dart';
import 'radii.dart';
import 'theme_extensions.dart';

// Allow 56dp for a hint-only field with a 20dp body line.
// Labeled fields already reserve an extra line for the floating label.
InputDecoration editorField(String? hint, {Widget? prefixIcon}) =>
    InputDecoration(
      hintText: hint,
      prefixIcon: prefixIcon,
      contentPadding: expressiveAndroid
          ? const EdgeInsets.symmetric(horizontal: 16, vertical: 18)
          : null,
    );

Color? lightHeaderFill(BuildContext context) =>
    expressiveAndroid && Theme.of(context).brightness == Brightness.light
    ? context
              .dependOnInheritedWidgetOfExactType<ConversationHeaderSurface>()
              ?.buttonColor ??
          context.buzz.affordanceSubtle
    : null;

BorderSide headerButtonStroke(BuildContext context, {Color? fill}) {
  if (expressiveAndroid &&
      (fill != null ||
          Theme.of(context).brightness == Brightness.dark ||
          context
                  .dependOnInheritedWidgetOfExactType<
                    ConversationHeaderSurface
                  >() !=
              null)) {
    return BorderSide.none;
  }
  return context.navigationControlStroke;
}

bool get expressiveAndroid =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

const expressiveMenuShape = RoundedRectangleBorder(
  borderRadius: BorderRadius.all(Radius.circular(Radii.dialog)),
);

// A non-outline border keeps the floating label inside the fill. BorderSide.none
// suppresses Flutter's baseline indicator for every interaction state.
const filledFieldShape = UnderlineInputBorder(
  borderSide: BorderSide.none,
  borderRadius: BorderRadius.all(Radius.circular(Radii.row)),
);

InputDecoration connectedField(InputDecoration field, {required bool first}) {
  const outside = Radius.circular(Radii.row);
  const inside = Radius.circular(Radii.xs);
  final shape = filledFieldShape.copyWith(
    borderRadius: BorderRadius.vertical(
      top: first ? outside : inside,
      bottom: first ? inside : outside,
    ),
  );
  return field.copyWith(
    border: shape,
    enabledBorder: shape,
    focusedBorder: shape,
    disabledBorder: shape,
    errorBorder: shape,
    focusedErrorBorder: shape,
  );
}

/// Match the form fill in custom controls that paint their own container.
Color fieldSurface(BuildContext context) {
  final theme = Theme.of(context);
  return WidgetStateProperty.resolveAs<Color>(
    theme.inputDecorationTheme.fillColor ??
        theme.colorScheme.surfaceContainerHigh,
    const {},
  );
}

class ConversationHeaderSurface extends InheritedWidget {
  const ConversationHeaderSurface({
    super.key,
    required this.buttonColor,
    required super.child,
  });
  final Color buttonColor;
  @override
  bool updateShouldNotify(ConversationHeaderSurface oldWidget) =>
      buttonColor != oldWidget.buttonColor;
}
