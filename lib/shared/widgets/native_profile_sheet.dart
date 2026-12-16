import 'dart:async';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../theme/utility_surface_theme.dart';
import 'profile_sheet_bottom_inset.dart';

const _channel = MethodChannel('buzz/profile_sheet');
int _nextId = 0;
final _sessions =
    <
      int,
      ({
        void Function({bool interactive}) dismiss,
        Future<void> closed,
        ValueNotifier<bool> expanded,
        ValueNotifier<double> compactVisibility,
        ValueNotifier<double> offset,
      })
    >{};

/// External navigation must land on the full-screen app after UIKit restores it.
Future<void>? dismissNativeProfilesForNavigation() {
  if (_sessions.isEmpty) return null;
  final sessions = _sessions.values.toList();
  for (final session in sessions.reversed) {
    session.dismiss();
  }
  return Future.wait(sessions.map((s) => s.closed));
}

class NativeProfileSheet extends InheritedWidget {
  const NativeProfileSheet({
    required this.id,
    required this.expanded,
    required this.offset,
    this.rosterKey,
    this.compactVisibility,
    this.focused = true,
    this.bottomInset = 0,
    required super.child,
    super.key,
  });

  final ValueNotifier<double>? compactVisibility;
  final bool focused;
  final double bottomInset;
  final int id;
  final GlobalKey? rosterKey;
  final bool expanded;
  final ValueNotifier<double> offset;

  static NativeProfileSheet? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<NativeProfileSheet>();

  Future<void> setPhotoOpen(bool open) =>
      _channel.invokeMethod('photo', {'id': id, 'open': open});

  Future<void> resetScroll() =>
      _channel.invokeMethod('resetScroll', {'id': id});

  Future<void> expand() => _channel.invokeMethod('expand', {'id': id});

  Future<void> setDimensions(
    double height,
    double document,
    bool active, {
    required bool showGrabber,
    Rect? roster,
  }) => _channel.invokeMethod('height', {
    'id': id,
    'height': height + bottomInset,
    'fitsVisibleSheet': bottomInset > 0,
    'document': document + bottomInset,
    'active': active,
    'roster': roster == null
        ? null
        : [roster.left, roster.top, roster.width, roster.height],
    'showGrabber': showGrabber,
  });

  @override
  bool updateShouldNotify(NativeProfileSheet oldWidget) =>
      oldWidget.focused != focused ||
      oldWidget.bottomInset != bottomInset ||
      oldWidget.expanded != expanded ||
      oldWidget.id != id;
}

// A profile owns its overlaid menus and dialogs. A page pushed above them
// (for example a notification destination) has its own navigation lifetime.
class _ProfileRoute<T> extends PageRouteBuilder<T> {
  _ProfileRoute({required super.pageBuilder})
    : super(
        transitionDuration: Duration.zero,
        reverseTransitionDuration: Duration.zero,
      );

  Route<dynamic>? _next;

  @override
  void didChangeNext(Route<dynamic>? nextRoute) {
    super.didChangeNext(nextRoute);
    _next = nextRoute;
  }

  void removeFrom(NavigatorState navigator) {
    if (!isActive) return;
    var next = _next;
    while (next is PopupRoute && next.isActive) {
      navigator.removeRoute(next);
      next = _next;
    }
    navigator.removeRoute(this);
  }
}

Future<T?> showNativeProfileSheet<T>({
  required BuildContext context,
  bool initiallyExpanded = false,
  required WidgetBuilder builder,
  required Future<T?> Function() fallback,
}) async {
  final navigator = Navigator.of(context, rootNavigator: true);
  final id = ++_nextId;
  final rosterKey = GlobalKey();
  final offset = ValueNotifier(0.0);
  final expanded = ValueNotifier(initiallyExpanded);
  final compactVisibility = ValueNotifier(initiallyExpanded ? 0.0 : 1.0);
  final route = _ProfileRoute<T>(
    pageBuilder: (_, _, _) => ValueListenableBuilder<bool>(
      valueListenable: expanded,
      builder: (routeContext, large, child) => NativeProfileSheet(
        id: id,
        bottomInset: ProfileSheetBottomInset.of(routeContext),
        expanded: large,
        compactVisibility: compactVisibility,
        offset: offset,
        rosterKey: rosterKey,
        child: Material(
          color: utilitySurfaceThemeData(
            Theme.of(routeContext),
          ).scaffoldBackgroundColor,
          child: child,
        ),
      ),
      child: Builder(builder: builder),
    ),
  );
  _channel.setMethodCallHandler((call) async {
    final args = call.arguments as Map;
    final session = _sessions[args['id']];
    if (call.method == 'dismissed') session?.dismiss(interactive: true);
    if (call.method == 'compactVisibility') {
      session?.compactVisibility.value = (args['value'] as num).toDouble();
    }
    if (call.method == 'scroll') {
      session?.offset.value = (args['offset'] as num).toDouble();
    }
    if (call.method == 'expanded') {
      session?.expanded.value = args['expanded'] == true;
    }
  });
  var cancelled = false;
  var interactiveDismissal = false;
  final restored = Completer<void>();
  _sessions[id] = (
    closed: restored.future,
    dismiss: ({bool interactive = false}) {
      interactiveDismissal |= interactive;
      cancelled = true;
      route.removeFrom(navigator);
    },
    expanded: expanded,
    compactVisibility: compactVisibility,
    offset: offset,
  );
  var presented = false;
  try {
    try {
      presented =
          await _channel.invokeMethod<bool>('prepare', {
            'id': id,
            'expanded': initiallyExpanded,
          }) ??
          false;
    } on MissingPluginException {
      presented = false;
    }
    if (cancelled || !context.mounted || !navigator.mounted) return null;
    if (presented) {
      final closed = navigator.push(route);
      if (!route.isActive) return await closed;
      var shown = false;
      try {
        shown =
            await _channel.invokeMethod<bool>('present', {'id': id}) ?? false;
      } on PlatformException {
        // UIKit can reject presentation while another controller is transitioning.
      }
      if (shown || !route.isActive) return await closed;
    }
  } finally {
    route.removeFrom(navigator);
    try {
      if (presented) {
        // Submit the destination before reattaching Flutter at full-window size.
        if (interactiveDismissal) await WidgetsBinding.instance.endOfFrame;
        final needsFrame = await _channel.invokeMethod<bool>('dismiss', {
          'id': id,
        });
        if (needsFrame == true) {
          try {
            final binding = WidgetsBinding.instance;
            await binding.endOfFrame;
            if (interactiveDismissal) {
              // A one-pixel offscreen draw queues behind the submitted chat on
              // Flutter's raster runner, without waiting for batched telemetry.
              final recorder = ui.PictureRecorder();
              final canvas = Canvas(recorder);
              canvas.drawColor(Colors.black, BlendMode.src);
              final picture = recorder.endRecording();
              try {
                (await picture.toImage(1, 1)).dispose();
              } finally {
                picture.dispose();
              }
              await binding.endOfFrame;
            }
          } finally {
            await _channel.invokeMethod<void>('reveal', {'id': id});
          }
        }
      }
    } finally {
      _sessions.remove(id);
      restored.complete();
    }
    compactVisibility.dispose();
    expanded.dispose();
    offset.dispose();
  }
  return !cancelled && context.mounted ? await fallback() : null;
}
