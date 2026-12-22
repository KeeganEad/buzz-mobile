import 'dart:async';
import 'dart:ui' as ui;
import 'package:flutter/rendering.dart';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:timezone/data/latest.dart' as zones;
import 'package:timezone/timezone.dart' as tz;
import 'package:url_launcher/url_launcher.dart';

import '../../shared/profile/user_cache_provider.dart';
import '../../shared/animated_avatar.dart';
import '../../shared/theme/theme.dart';
import '../../shared/theme/buzz_icons.dart';
import 'package:flutter/services.dart';
import '../../shared/widgets/buzz_toast.dart';
import '../../shared/widgets/avatar_image.dart';
import '../../shared/widgets/agent_artwork_panel.dart' show teamPortraitSize;
import 'profile_country_codes.dart';
import '../../shared/widgets/native_profile_sheet.dart';
import '../../shared/widgets/app_list.dart';
import '../../shared/widgets/app_list_card.dart';

part 'profile_details/team_strip.dart';
part 'profile_details/fact_rows.dart';
part 'profile_details/profile_header_clock.dart';
part 'profile_details/location_card.dart';
part 'profile_details/map_artwork.dart';

// Midpoint in zoom levels between the global and regional previews.
const _mapLongitudeSpan = 164.0;

final _profileBodyTextStyle = messageBodyTextStyle.copyWith(height: 22 / 17);

typedef ProfileField = ({String label, String value});

typedef ProfileLead = ({String name, String? avatarUrl, String? pubkey});

String? profilePortraitUrl(String? buzz, String? directory) {
  if (buzz != null && buzz.trim().isNotEmpty) return buzz;
  return directory == null || directory.trim().isEmpty ? null : directory;
}

class ProfileDetails {
  const ProfileDetails({
    this.directoryAvatarUrl,
    this.talkToMeAbout,
    this.personal = const [],
    this.team = const [],
    this.tenure,
    this.city,
    this.timeZone,
    this.coordinates,
    this.lead,
    this.teammates = const [],
  });

  ProfileDetails withSharedTimeZone(String? zone) {
    if (zone == null || !_locations.containsKey(zone) || zone == timeZone) {
      return this;
    }
    return ProfileDetails(
      directoryAvatarUrl: directoryAvatarUrl,
      talkToMeAbout: talkToMeAbout,
      personal: personal,
      team: team,
      tenure: tenure,
      city: city,
      timeZone: zone,
      coordinates: coordinates,
      lead: lead,
      teammates: teammates,
    );
  }

  final String? directoryAvatarUrl;
  final String? talkToMeAbout;
  final List<ProfileField> personal;
  final List<ProfileField> team;
  final ProfileField? tenure;
  final ProfileLead? lead;
  final List<ProfileLead> teammates;
  final String? city;
  final String? timeZone;
  final ({double latitude, double longitude})? coordinates;
}

String profilePublicKeyLabel(String npub) => npub.length <= 10
    ? npub
    : '${npub.substring(0, 5)}…${npub.substring(npub.length - 5)}';

class ProfileDetailsCards extends StatelessWidget {
  const ProfileDetailsCards({
    super.key,
    required this.details,
    required this.avatarUrl,
    required this.about,
    required this.username,
    this.horizontalInset = 0,
    this.ldap,
    this.nip05,
    this.publicKey,
    this.onCopyKey,
    this.onLead,
    this.copied = false,
  });
  final ProfileDetails details;
  final String? avatarUrl;
  final String about;
  final double horizontalInset;
  final String? username, ldap, nip05;
  final String? publicKey;
  final VoidCallback? onCopyKey;
  final ValueChanged<ProfileLead>? onLead;
  final bool copied;

  @override
  Widget build(BuildContext context) {
    final address = nip05?.trim() ?? '';
    final npub = publicKey;
    final keyRow = npub == null
        ? null
        : Semantics(
            button: onCopyKey != null,
            label: onCopyKey == null
                ? 'Public key unavailable'
                : copied
                ? 'Copied public key'
                : 'Copy public key',
            value: npub,
            onTap: onCopyKey,
            excludeSemantics: true,
            child: _ArtworkFact(
              label: 'Public key',
              value: onCopyKey == null ? npub : profilePublicKeyLabel(npub),
              onTap: onCopyKey,
              copied: copied,
            ),
          );
    final hasPlace =
        (details.city?.trim().isNotEmpty ?? false) ||
        details.coordinates != null;
    final hasLocation = hasPlace || _locations.containsKey(details.timeZone);
    final description = about.trim().isNotEmpty
        ? about.trim()
        : details.talkToMeAbout?.trim() ?? '';
    final platform = Theme.of(context).platform;
    if (platform == TargetPlatform.iOS || platform == TargetPlatform.android) {
      final city = _displayLocation(details.city);
      final showOffice =
          details.coordinates != null ||
          (city != null && !isProfileCountry(city));
      final personal = {
        for (final field in details.personal)
          if (field.value.trim().isNotEmpty) field.label: field,
      };
      final email = personal.remove('Email');
      final account = platform == TargetPlatform.android
          ? ldap ?? username
          : ldap;
      final handle = (account?.trim() ?? '').replaceFirst(RegExp(r'^@+'), '');
      final pronunciation = personal.remove('Pronunciation');
      final pronouns = personal.remove('Pronouns');
      final rows = <Widget>[];
      void addRow(IconData icon, ProfileField field, {bool copyable = false}) {
        rows.add(
          _aboutIconRow(
            context,
            icon,
            field.label,
            field.value,
            afterBio: rows.isEmpty && description.isNotEmpty,
            onTap: copyable
                ? () async {
                    await Clipboard.setData(ClipboardData(text: field.value));
                    if (context.mounted) {
                      showBuzzToast(context, '${field.label} copied');
                    }
                  }
                : null,
          ),
        );
      }

      if (email != null) addRow(BuzzIcons.mail, email, copyable: true);
      if (handle.isNotEmpty) {
        addRow(BuzzIcons.atSign, (
          label: 'LDAP',
          value: handle,
        ), copyable: true);
      }
      if (pronunciation != null) addRow(Icons.graphic_eq, pronunciation);
      if (hasLocation && !showOffice) {
        rows.add(
          _LocationCard(
            details: details,
            avatarUrl: avatarUrl,
            followsBio: rows.isEmpty && description.isNotEmpty,
            flat: true,
          ),
        );
      }
      if (personal.isNotEmpty) {
        rows.add(_FactRows(fields: personal.values.toList()));
      }
      if (pronouns != null) addRow(Icons.format_quote, pronouns);
      final hasAbout = description.isNotEmpty || rows.isNotEmpty;
      final hasRoster = details.lead != null || details.teammates.isNotEmpty;
      final teamName = details.team
          .where((f) => f.label == 'Team' && f.value.trim().isNotEmpty)
          .firstOrNull
          ?.value;
      final teamFacts = [
        if (teamName != null) (label: 'Group', value: teamName),
        ...details.team.where(
          (f) =>
              f.label != 'Team' &&
              f.label != 'Org' &&
              f.value.trim().isNotEmpty,
        ),
        ?details.tenure,
      ];
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children:
            [
                  if (hasAbout) ...[
                    const ProfileSectionLabel(
                      label: 'About',
                      title: true,
                      opaqueTitle: true,
                    ),
                    const SizedBox(height: 8),
                    if (description.isNotEmpty)
                      ProfileSectionLabel(
                        label: description,
                        messageTypography: true,
                        body: true,
                        textStyle: _profileBodyTextStyle,
                      ),
                    for (final (index, row) in rows.indexed) ...[
                      if (row is _FactRows &&
                          (index > 0 || description.isNotEmpty))
                        const SizedBox(height: 32)
                      else if (index > 0)
                        _aboutDivider(context),
                      row,
                    ],
                    const SizedBox(height: 30),
                  ],
                  if (address.isNotEmpty) ...[
                    _ArtworkFact(label: 'NIP-05', value: address),
                    const SizedBox(height: 30),
                  ],
                  if (showOffice) ...[
                    const ProfileSectionLabel(
                      label: 'Office Location',
                      title: true,
                      opaqueTitle: true,
                    ),
                    const SizedBox(height: 8),
                    _LocationCard(
                      details: details,
                      avatarUrl: avatarUrl,
                      flat: true,
                    ),
                    const SizedBox(height: 30),
                  ],
                  if (hasRoster || teamFacts.isNotEmpty) ...[
                    const ProfileSectionLabel(
                      label: 'Team',
                      title: true,
                      opaqueTitle: true,
                    ),
                    const SizedBox(height: Grid.twelve),
                    if (teamFacts.isNotEmpty) _FactRows(fields: teamFacts),
                    if (hasRoster && teamFacts.isNotEmpty)
                      const SizedBox(height: 30),
                    if (hasRoster)
                      _TeamStrip(
                        key: NativeProfileSheet.maybeOf(context)?.rosterKey,
                        horizontalInset: horizontalInset,
                        details: details,
                        onOpen: onLead,
                      ),
                    const SizedBox(height: 32),
                  ],
                  ?keyRow,
                ]
                .map(
                  (child) => child is _TeamStrip || horizontalInset == 0
                      ? child
                      : Padding(
                          padding: EdgeInsets.symmetric(
                            horizontal: horizontalInset,
                          ),
                          child: child,
                        ),
                )
                .toList(),
      );
    }
    final sections = {
      'Personal info': [
        if (description.isNotEmpty) (label: 'About', value: description),
        if (username != null)
          (
            label: 'Username',
            value: username!.startsWith('@') ? username! : '@${username!}',
          ),
        if (address.isNotEmpty) (label: 'NIP-05', value: address),
        ...details.personal,
      ],
      'Team': details.team,
    };
    return Column(
      children: [
        for (final section in sections.entries)
          if (section.value.isNotEmpty ||
              (section.key == 'Team' &&
                  (details.lead != null || details.tenure != null)))
            AppListCard(
              outlined: true,
              iconColumnWidth: Grid.md,
              horizontalPadding: 0,
              labelOverArtwork: true,
              label: section.key,

              children: [
                for (final field in section.value)
                  _ProfileRow(
                    label: field.label,
                    value: field.value,
                    icon: switch (field.label) {
                      'Username' => BuzzIcons.atSign,
                      'Email' => BuzzIcons.mail,
                      'Team' => BuzzIcons.users,
                      _ => BuzzIcons.userCircle,
                    },
                    onCopy: field.label == 'Email'
                        ? () async {
                            await Clipboard.setData(
                              ClipboardData(text: field.value),
                            );
                            if (context.mounted) {
                              showBuzzToast(context, 'Email copied');
                            }
                          }
                        : null,
                  ),
                if (section.key == 'Team')
                  if (details.lead case final lead?)
                    _ProfileRow(
                      icon: BuzzIcons.user,
                      label: 'Led by',
                      value: lead.name,
                      portrait: ClipOval(
                        child: _TeamPortrait(
                          person: lead,
                          fallback: Center(
                            child: Text(lead.name.characters.first),
                          ),
                        ),
                      ),
                      onOpen: onLead == null ? null : () => onLead!(lead),
                    ),
                if (section.key == 'Team' && details.tenure != null)
                  _ProfileRow(
                    icon: BuzzIcons.clock,
                    label: details.tenure!.label,
                    value: details.tenure!.value,
                  ),
              ],
            ),
        if (hasLocation) _LocationCard(details: details, avatarUrl: avatarUrl),
        if (keyRow != null)
          Align(alignment: AlignmentDirectional.centerStart, child: keyRow),
      ],
    );
  }
}

String? _displayLocation(String? raw) {
  final parts = raw
      ?.split(',')
      .map(
        (part) => part
            .replaceAll(RegExp(r'\s*\(remote\)\s*$', caseSensitive: false), '')
            .trim(),
      )
      .where((part) => part.isNotEmpty && part.toLowerCase() != 'remote');
  final location = parts?.join(', ');
  return location == null || location.isEmpty ? null : location;
}

// Representative centres for named directory regions without supplied coordinates.
const _directoryCentres = {
  'london, gb': (latitude: 51.51, longitude: -0.13),
  'san francisco, us': (latitude: 37.7749, longitude: -122.4194),
  'denver metro, us': (latitude: 39.7392, longitude: -104.9903),
  'nyc metro, us': (latitude: 40.7128, longitude: -74.0060),
  'southern ca, us': (latitude: 34.0, longitude: -117.5),
};

String _relativeClockLabel(Duration difference) {
  final minutes = difference.inMinutes.abs();
  if (minutes == 0) return '';
  final hours = minutes ~/ 60;
  final remainder = minutes % 60;
  final amount = [
    if (hours > 0) '$hours ${hours == 1 ? "hour" : "hours"}',
    if (remainder > 0) '$remainder min',
  ].join(' ');
  return '$amount ${difference.isNegative ? "behind" : "ahead"}';
}

DateTime _useClock() {
  final now = useState(DateTime.now().toUtc());
  useEffect(() {
    final timer = Timer.periodic(
      const Duration(minutes: 1),
      (_) => now.value = DateTime.now().toUtc(),
    );
    return timer.cancel;
  }, const []);
  return now.value;
}

final _locations = (() {
  zones.initializeTimeZones();
  final zonesByName = tz.timeZoneDatabase.locations;
  return {
    ...zonesByName,
    'US/Eastern': zonesByName['America/New_York']!,
    'US/Central': zonesByName['America/Chicago']!,
    'US/Mountain': zonesByName['America/Denver']!,
    'US/Pacific': zonesByName['America/Los_Angeles']!,
  };
})();
