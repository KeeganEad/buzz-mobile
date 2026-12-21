import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:buzz/features/profile/profile_details.dart';
import 'package:buzz/features/profile/profile_country_codes.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/theme/buzz_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

void main() {
  test('abbreviates the country suffix of profile locations', () {
    expect(compactProfileCity('London, United Kingdom'), 'London, UK');
    expect(compactProfileCity('New York, United States'), 'New York, USA');
    expect(compactProfileCity('Toronto, Canada'), 'Toronto, CA');
    expect(compactProfileCity('Paris, France'), 'Paris, FR');
    expect(compactProfileCity('Remote'), 'Remote');
  });
  testWidgets('a username without LDAP appears only on Android', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: AppTheme.light(),
          home: const Scaffold(
            body: ProfileDetailsCards(
              avatarUrl: null,
              about: 'About me',
              username: '@alex',
              details: ProfileDetails(),
            ),
          ),
        ),
      ),
    );
    expect(find.text('About me'), findsOneWidget);
    expect(
      find.text('alex'),
      defaultTargetPlatform == TargetPlatform.android
          ? findsOneWidget
          : findsNothing,
    );
  }, variant: TargetPlatformVariant.mobile());

  testWidgets('maps named regions and shows remote clocks under About', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      SystemChannels.platform_views,
      (_) async => null,
    );
    addTearDown(
      () => messenger.setMockMethodCallHandler(
        SystemChannels.platform_views,
        null,
      ),
    );
    for (final (city, label, latitude) in [
      ('London, GB', 'London', 51.51),
      ('San Francisco (Remote), US', 'San Francisco', 37.7749),
      ('Denver Metro (Remote), US', 'Denver Metro', 39.7392),
      ('NYC Metro (Remote), US', 'NYC Metro', 40.7128),
      ('Southern CA (Remote), US', 'Southern CA', 34.0),
      (null, 'East Coast', null),
      ('Remote, US', 'East Coast · Remote', null),
    ]) {
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light(),
            home: Scaffold(
              body: SingleChildScrollView(
                child: ProfileDetailsCards(
                  avatarUrl: null,
                  about: '',
                  username: null,
                  details: ProfileDetails(city: city, timeZone: 'US/Eastern'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text(label), findsOneWidget);
      final globe = find.byWidgetPredicate(
        (w) => w is UiKitView && w.viewType == 'buzz/profile_globe',
      );
      if (latitude == null) {
        expect(globe, findsNothing);
        expect(find.text('Time zone'), findsNothing);
        expect(find.text('Local time'), findsNothing);
        expect(find.byIcon(BuzzIcons.world), findsOneWidget);
        expect(find.byType(Divider), findsOneWidget);
        expect(find.bySemanticsLabel('Time zone'), findsOneWidget);
        expect(find.bySemanticsLabel('Local time'), findsOneWidget);
        expect(find.byIcon(BuzzIcons.clock), findsOneWidget);
        expect(
          tester.getTopLeft(find.text('About')).dy,
          lessThan(tester.getTopLeft(find.text(label)).dy),
        );
        expect(find.text('Office Location'), findsNothing);
        expect(find.text('Current time'), findsNothing);
      } else {
        expect(
          (tester.widget<UiKitView>(globe).creationParams as Map)['latitude'],
          latitude,
        );
      }
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  final phones = TargetPlatformVariant({
    TargetPlatform.iOS,
    TargetPlatform.android,
  });
  testWidgets('About updates in place when directory data arrives', (
    tester,
  ) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform_views,
      (_) async => null,
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform_views,
        null,
      ),
    );
    for (final use24HourClock in [false, true]) {
      for (final city in [null, 'Remote, US', 'London, GB', null]) {
        final mapped = city == 'London, GB';
        final details = ProfileDetails(
          city: city,
          timeZone: 'Europe/London',
          personal: [
            if (city != null) ...[
              (label: 'Email', value: 'alex@example.org'),
              (label: 'Pronouns', value: 'they/them'),
            ],
          ],
          team: [if (city != null) (label: 'Team', value: 'Design')],
        );
        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: Scaffold(
                body: MediaQuery(
                  data: MediaQueryData(alwaysUse24HourFormat: use24HourClock),
                  child: SingleChildScrollView(
                    child: Column(
                      children: [
                        ProfileHeaderClock(
                          city: city,
                          zoneName: details.timeZone,
                        ),
                        ProfileDetailsCards(
                          about: 'Bio',
                          avatarUrl: null,
                          username: 'alex',
                          ldap: 'alex',
                          details: details,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.text('About'), findsOneWidget);
        expect(find.text('Contact'), findsNothing);
        expect(find.text('Pronouns'), findsNothing);
        expect(find.text('alex'), findsOneWidget);
        expect(
          find.text('alex@example.org'),
          city == null ? findsNothing : findsOneWidget,
        );
        expect(find.text('Team'), city == null ? findsNothing : findsOneWidget);
        expect(
          find.text('Office Location'),
          mapped ? findsOneWidget : findsNothing,
        );
        expect(
          find.byType(UiKitView),
          mapped && defaultTargetPlatform == TargetPlatform.iOS
              ? findsOneWidget
              : findsNothing,
        );
        expect(
          find.byIcon(BuzzIcons.world),
          mapped ? findsNothing : findsOneWidget,
        );
        expect(
          find.byIcon(BuzzIcons.clock),
          mapped ? findsNothing : findsOneWidget,
        );
        final clocks = find.textContaining(RegExp(r'\d{1,2}:\d{2}'));
        expect(clocks, findsNWidgets(2));
        for (final label in tester.widgetList<Text>(clocks)) {
          expect(RegExp('AM|PM').hasMatch(label.data!), !use24HourClock);
        }
        final dividers = find.byType(Divider);
        expect(dividers, findsNWidgets(city != null && !mapped ? 4 : 2));
        for (final divider in dividers.evaluate()) {
          expect(
            tester.getTopLeft(find.byWidget(divider.widget)).dx,
            tester.getTopLeft(find.text('alex')).dx,
          );
        }
        if (city != null && !mapped) {
          expect(
            tester.getTopLeft(find.text('they/them')).dy,
            greaterThan(tester.getTopLeft(clocks.last).dy),
          );
        }
      }
    }
  }, variant: phones);

  testWidgets('iOS globe tracks appearance and lets the profile scroll', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      SystemChannels.platform_views,
      (_) async => null,
    );
    addTearDown(
      () => messenger.setMockMethodCallHandler(
        SystemChannels.platform_views,
        null,
      ),
    );
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    for (final dark in [false, true]) {
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            themeAnimationDuration: Duration.zero,
            theme: dark ? AppTheme.dark() : AppTheme.light(),
            home: Scaffold(
              body: SingleChildScrollView(
                controller: scroll,
                child: Column(
                  children: [
                    const ProfileDetailsCards(
                      avatarUrl: null,
                      about: 'Profile bio',
                      username: null,
                      details: ProfileDetails(
                        city: 'London',
                        coordinates: (latitude: 51.51, longitude: -0.13),
                      ),
                    ),
                    const SizedBox(height: 800),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final globe = find.byWidgetPredicate(
        (w) => w is UiKitView && w.viewType == 'buzz/profile_globe',
      );
      final labels = find.byWidgetPredicate(
        (w) => w is UiKitView && w.viewType == 'buzz/profile_vibrant_label',
      );
      expect(labels, findsNothing);
      expect(find.text('Profile bio'), findsOneWidget);
      for (final view in [
        tester.widget<UiKitView>(globe),
        ...tester.widgetList<UiKitView>(labels),
      ]) {
        expect(
          view.gestureBlockingPolicy,
          UiKitViewGestureBlockingPolicy.doNotBlockGesture,
        );
      }
      expect(
        tester.getSize(globe).width,
        tester.getSize(find.byType(Scaffold)).width,
      );
      expect(tester.widget<UiKitView>(globe).creationParams, {
        'officePreview': true,
        'latitude': 51.51,
        'longitude': -0.13,
        'dark': dark,
      });
      await tester.dragFrom(
        tester.getTopLeft(globe) + const Offset(48, 65),
        const Offset(0, -80),
      );
      await tester.pumpAndSettle();
      expect(scroll.offset, greaterThan(0));
      expect(
        tester.getCenter(
          find.descendant(
            of: find.bySemanticsLabel('Map highlighting London'),
            matching: find.byType(PhysicalShape),
          ),
        ),
        tester.getTopLeft(globe) +
            Offset(
              tester.getSize(globe).width * .68,
              tester.getSize(globe).height / 2,
            ),
      );
      scroll.jumpTo(0);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  for (final width in [264.0, 360.0, 420.0]) {
    testWidgets('iOS orders About, Office Location and Team at width $width', (
      tester,
    ) async {
      ProfileLead? opened;
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.dark().copyWith(platform: TargetPlatform.iOS),
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: width,
                  child: SingleChildScrollView(
                    child: ProfileDetailsCards(
                      onLead: (lead) => opened = lead,
                      details: const ProfileDetails(
                        city: 'London',
                        timeZone: 'Europe/London',
                        team: [
                          (label: 'Team', value: 'Design'),
                          (label: 'Role', value: 'Product designer'),
                          (label: 'Function', value: 'Design practice'),
                          (label: 'Org', value: 'Research and development'),
                        ],
                        lead: (name: 'Alex', pubkey: null, avatarUrl: null),
                        teammates: [
                          (name: 'Zoe', pubkey: null, avatarUrl: null),
                          (name: 'Bea', pubkey: 'peer-key', avatarUrl: null),
                        ],
                        personal: [
                          (label: 'Pronouns', value: 'they/them'),
                          (label: 'Pronunciation', value: 'AL-eks'),
                          (label: 'Email', value: 'alex@example.org'),
                        ],
                        talkToMeAbout: 'Maps and travel',
                        tenure: (label: 'Tenure', value: '2 years'),
                      ),
                      avatarUrl: null,
                      about: width == 264 ? '  ' : 'Profile biography',
                      username: 'alex',
                      ldap: 'alex',
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      final team = tester.getTopLeft(find.text('Team'));
      final tenure = tester.getTopLeft(find.text('Tenure'));
      expect(find.text('Public key'), findsNothing);
      expect(find.text('Team'), findsOneWidget);
      expect(find.text('Design'), findsOneWidget);
      expect(find.text('Org'), findsNothing);
      expect(find.text('alex'), findsOneWidget);
      final address = find.text('alex@example.org');
      expect(tester.widget<Text>(address).maxLines, isNull);
      expect(find.text('Contact'), findsNothing);
      expect(find.text('Email'), findsNothing);
      expect(find.text('Pronouns'), findsNothing);
      expect(find.text('Pronunciation'), findsNothing);
      expect(find.byIcon(BuzzIcons.mail), findsOneWidget);
      expect(find.byIcon(BuzzIcons.atSign), findsOneWidget);
      expect(find.byIcon(Icons.graphic_eq), findsOneWidget);
      expect(find.byIcon(Icons.format_quote), findsOneWidget);
      final ldap = tester.getTopLeft(find.text('alex'));
      final email = tester.getTopLeft(address);
      final pronunciation = tester.getTopLeft(find.text('AL-eks'));
      final pronouns = tester.getTopLeft(find.text('they/them'));
      expect(email.dx, ldap.dx);
      expect(pronouns.dx, ldap.dx);
      expect(email.dy, greaterThan(tester.getTopLeft(find.text('About')).dy));
      expect(ldap.dy, greaterThan(email.dy));
      expect(pronunciation.dy, greaterThan(ldap.dy));
      expect(pronouns.dy, greaterThan(pronunciation.dy));
      expect(pronouns.dy, lessThan(team.dy));
      final card = find.bySemanticsLabel('Alex, Lead');
      expect(
        tester.getTopLeft(find.text('Alex')).dx,
        lessThan(tester.getTopLeft(find.text('Bea')).dx),
      );
      expect(
        tester.getTopLeft(find.text('Bea')).dx,
        lessThan(tester.getTopLeft(find.text('Zoe')).dx),
      );
      final role = tester.getTopLeft(find.text('Role'));
      expect(tester.getTopLeft(card).dy, greaterThan(tenure.dy));
      final group = tester.getTopLeft(find.text('Group'));
      final function = tester.getTopLeft(find.text('Function'));
      expect(group.dy, lessThan(role.dy));
      expect(function.dy, greaterThan(role.dy));
      expect(tenure.dy, greaterThan(function.dy));
      expect(ldap.dy, lessThan(team.dy));
      final office = tester.getTopLeft(find.text('Office Location'));
      expect(office.dy, greaterThan(pronouns.dy));
      expect(office.dy, lessThan(team.dy));
      await tester.ensureVisible(card);
      await tester.tap(card);
      expect(opened?.name, 'Alex');
      await tester.tap(find.text('Bea'));
      expect(opened?.pubkey, 'peer-key');
      expect(find.byIcon(Icons.public), findsNothing);
      expect(tenure.dy, greaterThan(team.dy));

      expect(
        tester
            .getSize(
              find.text(width == 264 ? 'Maps and travel' : 'Profile biography'),
            )
            .width,
        width,
      );
      expect(find.text('Talk to me about'), findsNothing);
      if (width != 264) expect(find.text('Maps and travel'), findsNothing);
    });
  }
  for (final coordinates in [null, (latitude: 51.51, longitude: -0.13)]) {
    testWidgets('city and local time with coordinates $coordinates', (
      tester,
    ) async {
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light(),
            home: Scaffold(
              body: SingleChildScrollView(
                child: ProfileDetailsCards(
                  avatarUrl: null,
                  about: 'About me',
                  username: 'someone',
                  details: ProfileDetails(
                    tenure: (label: 'Time at Example', value: '2 years'),
                    city: 'London',
                    timeZone: 'Europe/London',
                    coordinates: coordinates,
                    lead: (name: 'Alex', pubkey: null, avatarUrl: null),
                    team: const [(label: 'Team', value: 'Design systems')],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('London'), findsOneWidget);
      expect(find.textContaining(RegExp(r'(GMT|BST)$')), findsOneWidget);
      if (coordinates != null) {
        final map = find.bySemanticsLabel('Map highlighting London');
        expect(tester.getSize(map).aspectRatio, closeTo(160 / 60, 0.001));
      }
      final teamValue = tester.getTopLeft(find.text('Design systems'));
      final leadValue = tester.getTopLeft(find.text('Alex'));
      expect(find.text('someone'), findsOneWidget);
      expect(find.text('Personal info'), findsNothing);
      final office = tester.getTopLeft(find.text('Office Location'));
      expect(tester.getTopLeft(find.text('About')).dy, lessThan(office.dy));
      expect(office.dy, lessThan(tester.getTopLeft(find.text('Team')).dy));
      expect(teamValue.dy, lessThan(leadValue.dy));
      expect(
        tester.getTopLeft(find.text('Time at Example')).dy,
        lessThan(leadValue.dy),
      );
      expect(find.text('2 years'), findsOneWidget);
      expect(
        find.bySemanticsLabel('Map highlighting London'),
        coordinates == null ? findsNothing : findsOneWidget,
      );
    });
  }
}
