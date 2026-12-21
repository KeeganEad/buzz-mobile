import 'package:buzz/shared/theme/expressive.dart';
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show PlatformViewHitTestBehavior;
import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';

import '../theme/theme.dart';
import 'buzz_navigation_metrics.dart';
import 'ios_glass_navigation_button.dart';
import 'native_route_controls.dart';

typedef NavigationProfile = ({
  String name,
  String presence,
  int presenceColor,
  Uint8List? avatar,
  VoidCallback openPresence,
  VoidCallback? appearance,
});
typedef NavigationProfileBuilder =
    Widget Function(Widget Function(NavigationProfile) child);

/// One icon control's content, for drawing it inside a
/// [NavigationButtonGroup].
@immutable
class NavigationGroupItem {
  const NavigationGroupItem({
    required this.icon,
    required this.materialIcon,
    required this.semanticLabel,
    required this.onPressed,
    this.overlay,
    this.profileBuilder,
  });

  /// The native glyph on iOS.
  final IosGlassNavigationIcon icon;

  /// The glyph on Android.
  final IconData materialIcon;
  final String semanticLabel;
  final VoidCallback? onPressed;

  /// Drawn over the glyph without taking taps, such as an unread dot.
  final Widget? overlay;
  final NavigationProfileBuilder? profileBuilder;
}

/// A header control that joins the controls beside it in one pill.
///
/// [joinNavigationButtons] joins runs of these. A control stays on its own,
/// as a circle, by not implementing this: the community avatar, Back and
/// Close, text buttons, and filled primary buttons.
abstract interface class NavigationGroupable implements Widget {
  NavigationGroupItem get groupItem;
}

/// Joins each run of two or more [NavigationGroupable] header controls into
/// one [NavigationButtonGroup], dropping the spacers between them. Anything
/// else breaks a run and is kept as it is.
List<Widget> joinNavigationButtons(List<Widget> actions) {
  final joined = <Widget>[];
  final run = <NavigationGroupable>[];
  final spacers = <Widget>[];
  void flush() {
    if (run.length > 1) {
      joined.add(
        NavigationButtonGroup(items: [for (final c in run) c.groupItem]),
      );
    } else {
      joined.addAll(run);
    }
    run.clear();
  }

  for (final action in actions) {
    if (action is NavigationGroupable) {
      if (run.isEmpty) joined.addAll(spacers);
      spacers.clear();
      run.add(action);
    } else if (run.isNotEmpty && _isSpacer(action)) {
      // Held until the next control shows whether it's inside a run.
      spacers.add(action);
    } else {
      flush();
      joined
        ..addAll(spacers)
        ..add(action);
      spacers.clear();
    }
  }
  flush();
  joined.addAll(spacers);
  return joined;
}

/// How far iOS header [actions] reach in from their edge once joined: each
/// pill its cells, each spacer its width, and anything else one round
/// control.
double iosNavigationActionsExtent(List<Widget> actions) {
  var extent = 0.0;
  for (final action in joinNavigationButtons(actions)) {
    extent += switch (action) {
      NavigationButtonGroup(:final items) =>
        items.length * buzzNavigationActionSize,
      _ when _isSpacer(action) => (action as SizedBox).width ?? 0,
      _ => buzzNavigationActionSize,
    };
  }
  return extent;
}

bool _isSpacer(Widget widget) =>
    widget is SizedBox && widget.child == null && widget.height == null;

/// Header icon controls side by side in one pill, the height of a single
/// round control, with each icon its own full-size button.
///
/// On iOS it's the native bar's glass capsule, hosted as one platform view.
/// On Android it's the round control's fill and stroke stretched to a pill,
/// and a pressed icon highlights only its own circle.
class NavigationButtonGroup extends HookWidget {
  const NavigationButtonGroup({required this.items, super.key});

  static const viewType = 'buzz/navigation_glass_group';

  final List<NavigationGroupItem> items;

  @override
  Widget build(BuildContext context) =>
      defaultTargetPlatform == TargetPlatform.iOS
      ? _buildIos(context)
      : _buildAndroid(context);

  Widget _buildAndroid(BuildContext context) {
    final style = androidNavigationButtonStyle(context).copyWith(
      backgroundColor: const WidgetStatePropertyAll(Colors.transparent),
      side: const WidgetStatePropertyAll(BorderSide.none),
    );
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: lightHeaderFill(context) ?? context.buzz.surfaceApp,
        shape: StadiumBorder(side: headerButtonStroke(context)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final item in items) _AndroidCell(item: item, style: style),
        ],
      ),
    );
  }

  Widget _buildIos(BuildContext context) {
    const size = buzzNavigationActionSize;
    final width = size * items.length;
    // Native glass can't show under a covering route, so it goes offstage
    // there: unpainted, the native view leaves the screen but stays alive.
    // Re-creating it as the route pops can empty iOS's accessibility tree.
    final index = items.indexWhere((item) => item.profileBuilder != null);
    Widget glass([NavigationProfile? profile]) => _IosGlassGroup(
      // New icons or labels need a new native view.
      key: ValueKey(
        [for (final item in items) (item.icon, item.semanticLabel)].join(),
      ),
      items: items,
      profile: profile,
      profileIndex: index,
    );
    return SizedBox(
      width: width,
      height: size,
      child: Offstage(
        offstage: !useNativeRouteControlsVisible(context),
        child: Stack(
          children: [
            Positioned.fill(
              child: index < 0 ? glass() : items[index].profileBuilder!(glass),
            ),
            for (final (index, item) in items.indexed)
              if (item.overlay case final overlay?)
                Positioned(
                  left: index * size,
                  top: 0,
                  width: size,
                  height: size,
                  child: IgnorePointer(child: overlay),
                ),
          ],
        ),
      ),
    );
  }
}

/// The native glass group and its channel. They stay mounted while a route
/// covers the header, offstage.
class _IosGlassGroup extends HookWidget {
  const _IosGlassGroup({
    required this.items,
    required this.profile,
    required this.profileIndex,
    super.key,
  });
  final NavigationProfile? profile;
  final int profileIndex;

  final List<NavigationGroupItem> items;

  @override
  Widget build(BuildContext context) {
    final nativeChannel = useState<MethodChannel?>(null);
    final profileRef = useRef(profile)..value = profile;
    final itemsRef = useRef(items)..value = items;
    final brightness = context.theme.brightness.name;
    final foreground = context.colors.onSurface.toARGB32();
    final enabled = [for (final item in items) item.onPressed != null];

    useEffect(() {
      final channel = nativeChannel.value;
      if (channel == null) return null;
      channel.setMethodCallHandler((call) async {
        if (call.method == 'openPresence') profileRef.value?.openPresence();
        if (call.method == 'appearance') profileRef.value?.appearance?.call();
        if (call.method == 'pressed' && call.arguments is int) {
          final index = call.arguments as int;
          if (index < itemsRef.value.length) {
            itemsRef.value[index].onPressed?.call();
          }
        }
      });
      return () => channel.setMethodCallHandler(null);
    }, [nativeChannel.value]);

    final appearance = <String, Object>{
      'brightness': brightness,
      'foregroundColor': foreground,
      'enabled': enabled,
      if (profile case final data?)
        'profile': {
          'index': profileIndex,
          'name': data.name,
          'presence': data.presence,
          'color': data.presenceColor,
          'appearance': data.appearance != null,
          'avatar': data.avatar,
        },
    };
    useEffect(
      () {
        final channel = nativeChannel.value;
        if (channel != null) {
          unawaited(channel.invokeMethod<void>('setAppearance', appearance));
        }
        return null;
      },
      [
        nativeChannel.value,
        brightness,
        foreground,
        profile?.name,
        profile?.presence,
        profile?.presenceColor,
        profile?.avatar,
        profile?.appearance != null,
        profileIndex,
        ...enabled,
      ],
    );

    return UiKitView(
      viewType: NavigationButtonGroup.viewType,
      hitTestBehavior: PlatformViewHitTestBehavior.opaque,
      creationParams: <String, Object>{
        'items': [
          for (final item in items)
            {'icon': item.icon.name, 'label': item.semanticLabel},
        ],
        'controlSize': buzzNavigationActionSize,
        'iconSize': buzzNavigationIconSize,
        ...appearance,
      },
      creationParamsCodec: const StandardMessageCodec(),
      onPlatformViewCreated: (viewId) {
        nativeChannel.value = MethodChannel(
          '${NavigationButtonGroup.viewType}/$viewId',
        );
      },
    );
  }
}

class _AndroidCell extends StatelessWidget {
  const _AndroidCell({required this.item, required this.style});

  final NavigationGroupItem item;
  final ButtonStyle style;

  @override
  Widget build(BuildContext context) {
    final overlay = item.overlay;
    return Stack(
      alignment: Alignment.center,
      children: [
        IconButton(
          tooltip: item.semanticLabel,
          style: style,
          icon: Icon(item.materialIcon),
          onPressed: item.onPressed,
        ),
        if (overlay != null)
          Positioned.fill(child: IgnorePointer(child: overlay)),
      ],
    );
  }
}
