import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../relay/relay.dart';
import '../theme/theme.dart';
import 'avatar_image.dart';
import 'duo_toolbar.dart';
import 'native_route_controls.dart';

/// The width of a native glass chip showing [label]: the room a plain chip
/// keeps around its label, plus, for a menu chip, native's 8pt image padding
/// and the chevron.
double nativeGlassChipWidth(
  BuildContext context,
  String label, {
  bool menu = false,
  TextStyle? labelStyle,
}) =>
    (TextPainter(
      text: TextSpan(
        text: label,
        style:
            labelStyle ??
            filterChipTextStyle.copyWith(fontWeight: FontWeight.w600),
      ),
      textScaler: MediaQuery.textScalerOf(context),
      textDirection: Directionality.of(context),
    )..layout()).width +
    28 +
    (menu ? Grid.xxs + Grid.menuChevronSize : 0);

/// The four desktop creation destinations, presented by UIKit on iOS.
class IosMessageCreateButton extends HookConsumerWidget {
  const IosMessageCreateButton({
    super.key,
    required this.actions,
    this.label,
    this.labelFontSize,
    this.labelFontWeight = FontWeight.w600,
    this.avatarUrl,
    this.avatarInitial,
    this.dividerBefore = const {},
    this.destructiveIndices = const {},
    this.sectionTitles = const {},
    this.icon = 'plus',
    this.iconSize,
    this.trailingIconSlotWidth,
    this.foregroundColor,
    this.accessibilityLabel = 'Create',
    this.width = 64,
    this.height = 48,
    this.plain = true,
    this.keepVisibleBehindSheet = false,
    this.fillWidth = false,
    this.enabled = true,
    this.selectedIndex,
    this.selected = false,
    this.tintsSelection = true,
    this.eagerGestures = true,
    this.consumeOutsideTap = false,
    this.deferMenuActions = true,
    this.showIconWithLabel = false,
    this.onMenuVisibilityChanged,
    this.mergingNavigation = false,
    this.navigationAxis = Axis.horizontal,
  });

  final bool keepVisibleBehindSheet;
  final Set<int> dividerBefore;
  final Set<int> destructiveIndices;
  final Map<int, String> sectionTitles;
  final String? label;
  final double? labelFontSize;
  final FontWeight labelFontWeight;
  final String? avatarUrl, avatarInitial;
  final String icon;
  final double? iconSize;

  /// Right-aligned visual slot inside the unchanged full-width hit target.
  final double? trailingIconSlotWidth;
  final Color? foregroundColor;
  final String accessibilityLabel;
  final double width, height;
  final bool plain;
  final bool fillWidth;

  /// Whether the native trigger and its actions are interactive.
  final bool enabled;

  /// Option marked with the native menu selection checkmark.
  final int? selectedIndex;

  /// Shows the control's selected fill, as a selected filter chip does.
  final bool selected;

  /// Disable native tint when Flutter paints the selected background.
  final bool tintsSelection;

  /// Capture gestures immediately; disable for rows inside a scroll view.
  final bool eagerGestures;
  final bool consumeOutsideTap;

  /// Wait for menu dismissal before actions that navigate to another route.
  final bool deferMenuActions;
  final bool showIconWithLabel;
  final ValueChanged<bool>? onMenuVisibilityChanged;

  /// Hosts the Search/New/Bestie glass surfaces in one native container.
  final bool mergingNavigation;

  /// Direction of the merged navigation surfaces.
  final Axis navigationAxis;

  final List<({String label, String symbol, VoidCallback? onPressed})> actions;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final nativeControlsVisible = useNativeRouteControlsVisible(context);

    // Only an avatar trigger fetches media, so only it depends on the relay.
    final media = avatarInitial == null
        ? null
        : (
            auth: ref.watch(mediaGetAuthServiceProvider),
            client: ref.watch(mediaHttpClientProvider),
            diskCache: ref.watch(mediaDiskCacheProvider),
          );
    final avatarFuture = useMemoized(
      () => avatarInitial == null
          ? null
          : nativeAvatarImage(
              url: avatarUrl,
              initial: avatarInitial!,
              circular: true,
              background: context.colors.primaryContainer,
              foreground: context.colors.onPrimaryContainer,
              networkImages: (url) => smallMediaImageProviders(
                url: url,
                auth: media!.auth,
                client: media.client,
                diskCache: media.diskCache,
              ),
            ),
      [
        avatarUrl,
        media,
        avatarInitial,
        context.colors.primaryContainer,
        context.colors.onPrimaryContainer,
      ],
    );
    final avatar = useFuture(avatarFuture, preserveState: false).data;
    // Under a covering route the native control goes offstage, holding its
    // place: unpainted, its view leaves the screen but stays alive.
    // Re-creating it as the route pops can empty iOS's accessibility tree.
    return SizedBox(
      width: width,
      height: height,
      child: Offstage(
        offstage: !nativeControlsVisible && !keepVisibleBehindSheet,
        child: HookBuilder(builder: (context) => _buildNative(context, avatar)),
      ),
    );
  }

  Widget _buildNative(BuildContext context, Uint8List? avatar) {
    final brightness = context.theme.brightness;
    final foreground = (foregroundColor ?? context.colors.onSurface).toARGB32();
    final channel = useState<MethodChannel?>(null);
    final latest = useRef(actions)..value = actions;
    final latestVisibility = useRef(onMenuVisibilityChanged)
      ..value = onMenuVisibilityChanged;
    final latestEnabled = useRef(enabled)..value = enabled;
    final menu = [
      for (var i = 0; i < actions.length; i++)
        {
          'id': i,
          'dividerBefore': dividerBefore.contains(i),
          'destructive': destructiveIndices.contains(i),
          'sectionTitle': ?sectionTitles[i],
          'label': actions[i].label,
          'symbol': actions[i].symbol,
          'enabled': enabled && actions[i].onPressed != null,
          'checked': i == selectedIndex,
        },
    ];
    final content = <String, Object>{
      'icon': icon,
      'iconSize': ?iconSize,
      'imageBytes': ?avatar,
      'label': ?label,
      'labelFontSize': ?labelFontSize,
      'labelFontWeight': labelFontWeight.value,
      'showIconWithLabel': showIconWithLabel,
      'accessibilityLabel': accessibilityLabel,
      'menu': menu,
      'fixedMenuOrder': mergingNavigation,
      'deferMenuActions': deferMenuActions,
    };
    // Keep one handler per channel. Replacing this effect on enabled changes
    // would let the old hook cleanup clear the newly installed handler.
    useEffect(() {
      final current = channel.value;
      if (current == null) return null;
      current.setMethodCallHandler((call) async {
        if (call.method == 'menuVisibilityChanged') {
          latestVisibility.value?.call(call.arguments as bool);
          return;
        }
        if (call.method != 'menuAction') return;
        final index = call.arguments as int;
        if (index >= 0 && index < latest.value.length) {
          if (latestEnabled.value) latest.value[index].onPressed?.call();
        }
      });
      return () => current.setMethodCallHandler(null);
    }, [channel.value]);
    useEffect(
      () {
        final current = channel.value;
        if (current != null) {
          unawaited(current.invokeMethod<void>('setContent', content));
          unawaited(
            current.invokeMethod<void>('setAppearance', {
              'brightness': brightness.name,
              'foregroundColor': foreground,
              'enabled': enabled,
              'selected': selected,
              'tintsSelection': tintsSelection,
            }),
          );
        }
        return null;
      },
      [
        channel.value,
        avatar,
        icon,
        iconSize,
        label,
        labelFontSize,
        labelFontWeight,
        accessibilityLabel,
        enabled,
        selectedIndex,
        deferMenuActions,
        showIconWithLabel,
        ...dividerBefore,
        ...destructiveIndices,
        ...sectionTitles.entries.expand((e) => [e.key, e.value]),
        ...actions.expand((a) => [a.label, a.symbol, a.onPressed != null]),
        brightness,
        foreground,
        selected,
        tintsSelection,
      ],
    );
    return SizedBox(
      width: width,
      height: height,
      child: UiKitView(
        key: mergingNavigation
            ? ValueKey((navigationAxis, width, height))
            : null,
        viewType: 'buzz/navigation_glass',
        gestureRecognizers: {
          if (eagerGestures)
            Factory<EagerGestureRecognizer>(EagerGestureRecognizer.new),
        },
        creationParams: {
          ...content,
          'plain': plain,
          'consumeOutsideTap': consumeOutsideTap,
          'fillWidth': fillWidth,
          'buttonCenterX': trailingIconSlotWidth == null
              ? width / 2
              : width - trailingIconSlotWidth! / 2,
          'controlWidth': mergingNavigation && navigationAxis == Axis.horizontal
              ? 112.0
              : trailingIconSlotWidth ?? width,
          'mergingNavigation': mergingNavigation,
          'menuAbove':
              mergingNavigation &&
              navigationAxis == Axis.horizontal &&
              DuoToolbarScope.maybeOf(context)?.strip != null,
          'verticalNavigation': navigationAxis == Axis.vertical,
          'controlSize': mergingNavigation && navigationAxis == Axis.vertical
              ? width
              : height,
          'hitTargetWidth': width,
          'hitTargetHeight': height,
          'brightness': brightness.name,
          'foregroundColor': foreground,
          'enabled': enabled,
          'selected': selected,
          'tintsSelection': tintsSelection,
        },
        creationParamsCodec: const StandardMessageCodec(),
        onPlatformViewCreated: (id) =>
            channel.value = MethodChannel('buzz/navigation_glass/$id'),
      ),
    );
  }
}
