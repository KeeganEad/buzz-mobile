part of '../profile_details.dart';

class _LocationCard extends HookWidget {
  const _LocationCard({
    required this.details,
    required this.avatarUrl,
    this.flat = false,
    this.followsBio = false,
  });
  final bool flat, followsBio;
  final ProfileDetails details;
  final String? avatarUrl;

  @override
  Widget build(BuildContext context) {
    final pinKey = useMemoized(() => GlobalKey());
    final globeId = useRef<int?>(null);
    final now = _useClock();
    final zone = _locations[details.timeZone];
    final local = zone == null ? null : tz.TZDateTime.from(now, zone);
    final city = _displayLocation(details.city);
    final coords =
        details.coordinates ?? _directoryCentres[city?.toLowerCase()];
    final placeLabel =
        city ??
        (details.city?.trim().isNotEmpty == true ? details.city!.trim() : null);
    final mapQuery =
        city ??
        (coords == null ? null : '${coords.latitude},${coords.longitude}');
    final useGlobe = !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;
    final colors = context.colors;
    final dark = colors.brightness == Brightness.dark;
    final water = colors.surfaceContainerLowest;
    final land = Color.alphaBlend(
      colors.onSurfaceVariant.withValues(alpha: dark ? .35 : .28),
      water,
    );
    final androidOffice =
        flat &&
        Theme.of(context).platform == TargetPlatform.android &&
        (coords != null || (city != null && !isProfileCountry(city)));
    final children = <Widget>[
      if (!flat || androidOffice)
        _ProfileRow(
          icon: Icons.public,
          label:
              placeLabel ?? (local != null ? 'Local time' : 'Office location'),
          value: local == null
              ? ''
              : '${TimeOfDay.fromDateTime(local).format(context)} ${local.timeZoneName}',
          onOpen: mapQuery == null
              ? null
              : () => launchUrl(
                  Uri.https('maps.apple.com', '/', {'q': mapQuery}),
                ),
        ),
      if (coords != null)
        Semantics(
          label: city == null
              ? 'Office location map'
              : 'Map highlighting $city',
          image: true,
          child: ClipRect(
            child: AspectRatio(
              aspectRatio: flat && !androidOffice ? 1 : 160 / 60,
              child: LayoutBuilder(
                builder: (context, box) {
                  final width = box.maxWidth;
                  final height = box.maxHeight;
                  final scale = width / _mapLongitudeSpan;
                  final centerLat = coords.latitude;
                  return ColoredBox(
                    color: water,
                    child: Stack(
                      children: [
                        if (useGlobe)
                          Positioned.fill(
                            child: UiKitView(
                              key: ValueKey((coords, dark)),
                              hitTestBehavior:
                                  PlatformViewHitTestBehavior.transparent,
                              viewType: 'buzz/profile_globe',
                              // This view draws beneath Flutter tap targets. Let the native sheet pan.
                              gestureBlockingPolicy:
                                  UiKitViewGestureBlockingPolicy
                                      .doNotBlockGesture,
                              onPlatformViewCreated: (id) => globeId.value = id,
                              creationParamsCodec: const StandardMessageCodec(),
                              creationParams: {
                                'officePreview': flat,
                                'latitude': coords.latitude,
                                'longitude': coords.longitude,
                                'dark': dark,
                              },
                            ),
                          )
                        else ...[
                          for (final wrap in [-360, 0, 360])
                            Positioned(
                              left:
                                  width / 2 +
                                  (wrap - coords.longitude - 180) * scale,
                              top: height / 2 + (centerLat - 90) * scale,
                              width: 360 * scale,
                              height: 180 * scale,
                              child: SvgPicture.asset(
                                'assets/images/profile-world.svg',
                                colorFilter: ColorFilter.mode(
                                  land,
                                  BlendMode.srcIn,
                                ),
                              ),
                            ),
                          Positioned.fill(
                            child: CustomPaint(
                              painter: _NightShade(
                                now,
                                coords.longitude,
                                centerLat.toDouble(),
                                mask: colors.scrim.withValues(
                                  alpha: dark ? .60 : .16,
                                ),
                                stroke: colors.onSurface.withValues(
                                  alpha: dark ? .52 : .24,
                                ),
                              ),
                            ),
                          ),
                        ],
                        Positioned(
                          left: width * (flat ? .68 : .5) - 22,
                          top: height / 2 - (useGlobe ? 26 : 52),
                          child: IgnorePointer(
                            ignoring: useGlobe,
                            child: GestureDetector(
                              onTap: () => launchUrl(
                                Uri.https('maps.apple.com', '/', {
                                  'q': mapQuery,
                                }),
                              ),
                              child: RepaintBoundary(
                                key: pinKey,
                                child: PhysicalShape(
                                  clipper: const _MapPin(),
                                  color: useGlobe
                                      ? Colors.white
                                      : dark
                                      ? colors.surface
                                      : colors.surfaceContainerLow,
                                  elevation: dark ? 3 : 1,
                                  shadowColor: Colors.black54,
                                  child: SizedBox(
                                    width: 44,
                                    height: 52,
                                    child: Align(
                                      alignment: Alignment.topCenter,
                                      child: Padding(
                                        padding: const EdgeInsets.all(4),
                                        child: ClipOval(
                                          child: SizedBox.square(
                                            dimension: 36,
                                            child: AvatarImageContent(
                                              imageUrl: avatarUrl,
                                              preferThumbnail: true,
                                              fallback: const Icon(
                                                Icons.location_on,
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                        if (useGlobe)
                          Positioned.fill(
                            child: Semantics(
                              button: true,
                              label: 'Open interactive map',
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: () async {
                                  final id = globeId.value;
                                  if (id == null) return;
                                  final boundary =
                                      pinKey.currentContext?.findRenderObject()
                                          as RenderRepaintBoundary?;
                                  final image = await boundary?.toImage(
                                    pixelRatio: MediaQuery.devicePixelRatioOf(
                                      context,
                                    ),
                                  );
                                  try {
                                    final data = await image?.toByteData(
                                      format: ui.ImageByteFormat.png,
                                    );
                                    if (context.mounted &&
                                        globeId.value == id) {
                                      await MethodChannel(
                                        'buzz/profile_globe/$id',
                                      ).invokeMethod<void>(
                                        'open',
                                        data?.buffer.asUint8List(),
                                      );
                                    }
                                  } finally {
                                    image?.dispose();
                                  }
                                },
                              ),
                            ),
                          ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ),
        ),
    ];
    if (androidOffice) return Column(children: children);
    if (flat) {
      final differenceLabel = local == null
          ? ''
          : _relativeClockLabel(
              local.timeZoneOffset - now.toLocal().timeZoneOffset,
            );
      final location = placeLabel ?? '';
      final comma = location.lastIndexOf(',');
      final place = comma > 0 ? location.substring(0, comma).trim() : location;
      final country = comma > 0 ? location.substring(comma + 1).trim() : '';
      final clock = local == null
          ? ''
          : TimeOfDay.fromDateTime(local).format(context);
      final caption = [
        clock,
        if (differenceLabel.isNotEmpty) differenceLabel,
      ].join(' · ');
      if (coords == null && (city == null || isProfileCountry(city))) {
        final remote = details.city?.toLowerCase().contains('remote') ?? false;
        final region = switch (zone?.name) {
          'US/Eastern' || 'America/New_York' => 'East Coast',
          'America/Detroit' || 'America/Toronto' => 'Eastern Time',
          'US/Central' || 'America/Chicago' => 'Central Time',
          'US/Mountain' || 'America/Denver' => 'Mountain Time',
          'US/Pacific' || 'America/Los_Angeles' => 'West Coast',
          'America/Vancouver' => 'Pacific Time',
          _ => zone?.name.replaceAll('_', ' '),
        };
        final label = [
          ?region,
          if (city != null && (!remote || region == null)) city,
          if (remote) 'Remote',
        ].join(' · ');
        return Column(
          children: [
            _aboutIconRow(
              context,
              BuzzIcons.world,
              region == null ? 'Location' : 'Time zone',
              label,
              afterBio: followsBio,
            ),
            if (local != null) ...[
              _aboutDivider(context),
              _aboutIconRow(context, BuzzIcons.clock, 'Local time', caption),
            ],
          ],
        );
      }
      if (coords == null) {
        return _FactRows(
          fields: [
            if (location.isNotEmpty) (label: 'Location', value: location),
            if (local != null) (label: 'Local time', value: caption),
          ],
        );
      }
      return ClipRSuperellipse(
        borderRadius: BorderRadius.circular(22),
        child: Stack(
          alignment: Alignment.bottomLeft,
          children: [
            Positioned.fill(
              child: children.isEmpty
                  ? ColoredBox(color: water)
                  : children.first,
            ),
            Positioned.fill(
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: const BoxDecoration(
                    gradient: RadialGradient(
                      center: Alignment.bottomLeft,
                      radius: 1.4,
                      colors: [
                        Color(0xAA000000),
                        Color(0x65000000),
                        Colors.transparent,
                      ],
                      stops: [0, .5, 1],
                    ),
                  ),
                ),
              ),
            ),
            ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 148),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 22, 16, 16),
                child: Align(
                  alignment: Alignment.bottomLeft,
                  heightFactor: 1,
                  child: GestureDetector(
                    onTap: mapQuery == null
                        ? null
                        : () => launchUrl(
                            Uri.https('maps.apple.com', '/', {'q': mapQuery}),
                          ),
                    child: DefaultTextStyle(
                      style: context.textTheme.bodySmall!.copyWith(
                        color: Colors.white,
                        height: 1.1,
                      ),
                      textAlign: TextAlign.left,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 4,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            place.isEmpty ? 'Office location' : place,
                            style: context.textTheme.titleMedium?.copyWith(
                              color: Colors.white,
                              height: 1.1,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          if (country.isNotEmpty) Text(country),
                          if (caption.isNotEmpty) Text(caption),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    }
    return AppListCard(
      outlined: true,
      iconColumnWidth: Grid.md,
      horizontalPadding: 0,
      labelOverArtwork: true,
      label: 'Location',
      children: children,
    );
  }
}

// Approximate the solar terminator using the seasonal declination and UTC hour.
