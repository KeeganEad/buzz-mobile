import 'dart:async';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import '../theme/utility_surface_theme.dart';
import 'profile_sheet_bottom_inset.dart';
import 'profile_workspace.dart';
import 'duo_toolbar.dart';

const _channel = MethodChannel('buzz/profile_sheet');
int _nextId = 0;
final _frames = <(int, bool), Completer<void>>{};
final _sessions =
    <
      int,
      ({
        void Function({bool interactive}) dismiss,
        VoidCallback closeFromRail,
        ValueNotifier<bool> inRail,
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

/// Hides the live portrait only while UIKit moves its snapshot into place.
class ProfileAvatarFlight extends ValueNotifier<bool> {
  ProfileAvatarFlight(this._id, this._sourceUrl) : super(true);
  String? _profileUrl;
  final int _id;
  final String? _sourceUrl;
  Rect? _openingRect;
  bool _invalidated = false;

  // The native background patch and image both belong to the opening frame.
  // A later status, directory photo or relayout can make either one stale.
  void checkReturn(String? imageUrl) {
    _profileUrl = imageUrl;
    if (_openingRect == null || _invalidated) return;
    if (imageUrl == _sourceUrl && _bounds == _openingRect) return;
    _invalidated = true;
    unawaited(
      _channel.invokeMethod<void>('invalidateAvatarReturn', {'id': _id}),
    );
  }

  final portraitKey = GlobalKey();

  Rect? get _bounds {
    final box = portraitKey.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return null;
    return box.localToGlobal(Offset.zero) & box.size;
  }

  List<double>? begin() {
    final rect = _openingRect = _bounds;
    if (rect == null) return null;
    checkReturn(_profileUrl);
    return [rect.left, rect.top, rect.width, rect.height];
  }
}

class NativeProfileSheet extends InheritedWidget {
  const NativeProfileSheet({
    required this.id,
    required this.expanded,
    required this.offset,
    this.rosterKey,
    this.avatarFlight,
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
  final ProfileAvatarFlight? avatarFlight;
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
  ({Rect rect, GlobalKey key, String? imageUrl})? avatarOrigin,
  bool initiallyExpanded = false,
  bool centered = false,
  bool allowRailClose = false,
  bool initiallyInRail = false,
  required WidgetBuilder builder,
  required Future<T?> Function() fallback,
}) async {
  final navigator = Navigator.of(context, rootNavigator: true);
  final id = ++_nextId;
  final flight = avatarOrigin == null
      ? null
      : ProfileAvatarFlight(id, avatarOrigin.imageUrl);
  final rosterKey = GlobalKey();
  final offset = ValueNotifier(0.0);
  final inRail = ValueNotifier(allowRailClose && initiallyInRail);
  final expanded = ValueNotifier(initiallyExpanded);
  final compactVisibility = ValueNotifier(initiallyExpanded ? 0.0 : 1.0);
  final page = ValueListenableBuilder<bool>(
    valueListenable: expanded,
    builder: (routeContext, large, child) => NativeProfileSheet(
      id: id,
      bottomInset: ProfileSheetBottomInset.of(routeContext),
      expanded: large,
      compactVisibility: compactVisibility,
      offset: offset,
      rosterKey: rosterKey,
      avatarFlight: flight,
      child: Material(
        color: utilitySurfaceThemeData(
          Theme.of(routeContext),
        ).scaffoldBackgroundColor,
        child: child,
      ),
    ),
    child: ValueListenableBuilder<bool>(
      valueListenable: inRail,
      builder: (_, rail, child) =>
          DuoSheetCloseScope(inRail: rail, child: child!),
      child: Builder(builder: builder),
    ),
  );
  final route = _ProfileRoute<T>(
    pageBuilder: (_, _, _) =>
        centered ? ProfileWorkspace.viewport<T>(page) : page,
  );
  _channel.setMethodCallHandler((call) async {
    final args = call.arguments as Map;
    if (call.method == 'frame') {
      _frames.remove((
        args['id'] as int,
        args['restoring'] as bool,
      ))?.complete();
      return;
    }
    final session = _sessions[args['id']];
    if (call.method == 'railOwnership') {
      session?.inRail.value = args['inRail'] == true;
    }
    if (call.method == 'railClose') session?.closeFromRail();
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
    inRail: inRail,
    closeFromRail: () {
      if (route.isCurrent) navigator.pop();
    },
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
  var shown = false;
  String? marker;
  var pushed = false;
  try {
    try {
      final boundary = avatarOrigin?.key.currentContext?.findRenderObject();
      Uint8List? artwork;
      if (boundary is RenderRepaintBoundary && boundary.attached) {
        try {
          final image = await boundary.toImage(
            pixelRatio: View.of(context).devicePixelRatio,
          );
          try {
            artwork = (await image.toByteData(
              format: ui.ImageByteFormat.png,
            ))?.buffer.asUint8List();
          } finally {
            image.dispose();
          }
        } catch (_) {
          // An unpainted avatar should never prevent profile presentation.
        }
        if (!context.mounted || !navigator.mounted || cancelled) return null;
      }
      final response = await _channel.invokeMethod<Object>('prepare', {
        'avatarImage': ?artwork,
        'id': id,
        'expanded': initiallyExpanded,
        if (avatarOrigin != null) ...{
          'avatarBackground': utilitySurfaceThemeData(
            Theme.of(context),
          ).scaffoldBackgroundColor.toARGB32(),
          'avatarOrigin': [
            avatarOrigin.rect.left,
            avatarOrigin.rect.top,
            avatarOrigin.rect.width,
            avatarOrigin.rect.height,
          ],
        },
        if (centered) 'centered': true,
        if (allowRailClose) 'allowRailClose': true,
      });
      if (response is String) marker = response;
      presented = marker != null || response == true;
    } on MissingPluginException {
      presented = false;
    }
    if (cancelled || !context.mounted || !navigator.mounted) return null;
    if (presented) {
      if (centered) ProfileWorkspace.hold(id, navigator.context);
      final closed = navigator.push(route);
      pushed = true;
      // Insert the marker in the push build so it rides the profile's first
      // frame instead of adding a frame before presentation. Marker creation
      // starts a frame earlier, so the platform view can still compose after
      // the profile's first build. The deadline waits for that first frame.
      final composed = marker == null
          ? Future.value(true)
          : _waitForComposition(
              navigator,
              id,
              marker,
              cancelled: closed.then((_) {}),
            );
      await WidgetsBinding.instance.endOfFrame;
      if (!route.isActive) return await closed;
      final ready = await composed;
      if (!route.isActive) return await closed;
      try {
        if (ready) {
          shown =
              await _channel.invokeMethod<bool>('present', {
                'id': id,
                if (flight != null) 'avatarDestination': flight.begin(),
              }) ??
              false;
        }
      } on PlatformException {
        // UIKit can reject presentation while another controller is transitioning.
      }
      flight?.value = false;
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
        // Reattach first. A fold or rotation may have changed the window
        // while UIKit was presenting the sheet. Render that size under cover.
        ProfileWorkspace.release(id);
        if (needsFrame == true) {
          try {
            final binding = WidgetsBinding.instance;
            await binding.endOfFrame;
            if (!shown && pushed && marker != null) {
              await _waitForComposition(navigator, id, marker);
            } else if (interactiveDismissal || centered) {
              await _waitForRaster();
              await binding.endOfFrame;
            }
          } finally {
            await _channel.invokeMethod<void>('reveal', {'id': id});
          }
        }
      }
    } finally {
      ProfileWorkspace.release(id);
      _sessions.remove(id);
      restored.complete();
    }
    flight?.dispose();
    compactVisibility.dispose();
    inRail.dispose();
    expanded.dispose();
    offset.dispose();
  }
  return !cancelled && context.mounted ? await fallback() : null;
}

// Insert in the same build as the route change, or after it. A queued chat
// frame cannot contain this platform view. UIKit acknowledges it on the
// display refresh after attachment, even when sheet animation is disabled.
Future<bool> _waitForComposition(
  NavigatorState navigator,
  int id,
  String viewType, {
  Future<void>? cancelled,
}) async {
  final overlay = navigator.overlay;
  if (overlay == null || !overlay.mounted) return false;
  final restoring = cancelled == null;
  final key = (id, restoring);
  final frame = _frames[key] = Completer<void>();
  final entry = OverlayEntry(
    builder: (_) => Positioned(
      top: 0,
      left: 0,
      width: 1,
      height: 1,
      child: IgnorePointer(
        child: ExcludeSemantics(
          child: UiKitView(
            viewType: viewType,
            creationParams: {'id': id, 'restoring': restoring},
            creationParamsCodec: const StandardMessageCodec(),
          ),
        ),
      ),
    ),
  );
  overlay.insert(entry);
  try {
    if (cancelled != null) {
      // Start the deadline after a profile frame drawn with frames enabled. A
      // frame requested before the app paused can still draw while paused, and
      // must not start it. A frame drawn while inactive on the way into the
      // background does start it, as before.
      var closed = false;
      unawaited(cancelled.then((_) => closed = true));
      do {
        await Future.any([WidgetsBinding.instance.endOfFrame, cancelled]);
      } while (!closed && !WidgetsBinding.instance.framesEnabled);
    }
    // A detached window may never display the marker. Release the cover
    // and let the ordinary fallback handle a failed presentation.
    return await Future.any([
      frame.future.then((_) => true),
      if (cancelled != null) cancelled.then((_) => false),
    ]).timeout(const Duration(seconds: 2), onTimeout: () => false);
  } finally {
    _frames.remove(key);
    entry.remove();
    entry.dispose();
  }
}

Future<void> _waitForRaster() async {
  // A one-pixel offscreen draw queues behind the submitted frame on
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
}
