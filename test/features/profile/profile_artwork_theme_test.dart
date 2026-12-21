import 'package:buzz/features/profile/profile_artwork_theme.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/theme/profile_contrast.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;

void main() {
  test('agent labels retain small-text contrast in both appearances', () {
    for (final ambient in [AppTheme.light(), AppTheme.dark()]) {
      for (final color in [
        Colors.white,
        Colors.black,
        const Color(0xff999999),
        const Color(0xffc85569),
      ]) {
        final theme = profileThemeForSample(
          ambient,
          color,
          personProfile: false,
        );
        expect(
          profileContrast(
            theme.colorScheme.onSurfaceVariant,
            theme.colorScheme.surface,
          ),
          greaterThanOrEqualTo(4.5),
        );
        expect(
          profileContrast(
            theme.colorScheme.onSurface,
            theme.colorScheme.surface,
          ),
          greaterThanOrEqualTo(4.5),
        );
      }
    }
  });
  for (final rgb in [0xffeee3b8, 0xff20132b, 0xff9665bc]) {
    testWidgets(
      'Mobile adapts text to bottom-edge colour $rgb',
      (tester) async {
        final url = 'https://example.org/portrait-$rgb.png';
        final portrait = img.Image(width: 32, height: 32);
        for (final pixel in portrait) {
          final color = pixel.y < 25 ? 0xffff0000 : rgb;
          pixel.setRgb((color >> 16) & 255, (color >> 8) & 255, color & 255);
        }
        final client = MockClient(
          (_) async => http.Response.bytes(img.encodePng(portrait), 200),
        );
        late ThemeData profile;
        await tester.runAsync(() async {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [mediaHttpClientProvider.overrideWithValue(client)],
              child: MaterialApp(
                theme: AppTheme.light(),
                home: HookConsumer(
                  builder: (context, ref, _) {
                    profile = useProfileArtworkTheme(context, ref, url);
                    return const SizedBox();
                  },
                ),
              ),
            ),
          );
          final deadline = DateTime.now().add(const Duration(seconds: 5));
          while (profile.scaffoldBackgroundColor ==
                  utilitySurfaceThemeData(
                    AppTheme.light(),
                  ).scaffoldBackgroundColor &&
              DateTime.now().isBefore(deadline)) {
            await tester.binding.endOfFrame.timeout(
              const Duration(milliseconds: 20),
              onTimeout: () {},
            );
            await tester.pump();
          }
          final actual = profile.scaffoldBackgroundColor;
          final expected = Color(rgb);
          // Resampling the portrait can mix a few pixels at the band boundary.
          expect(actual.r, closeTo(expected.r, 4 / 255));
          expect(actual.g, closeTo(expected.g, 4 / 255));
          expect(actual.b, closeTo(expected.b, 4 / 255));
          expect(profile.colorScheme.surface, actual);
          final ink = profile.colorScheme.onSurface;
          if (rgb == 0xffeee3b8) {
            expect(ink, Colors.black);
            final body = profile.colorScheme.onSurfaceVariant;
            expect(body, profileDarkInk(actual));
            expect(body, isNot(Colors.black));
            expect(
              (actual.computeLuminance() + .05) /
                  (body.computeLuminance() + .05),
              greaterThanOrEqualTo(4.5),
            );
          } else {
            expect(ink, rgb == 0xff20132b ? Colors.white : Colors.black);
          }
          expect(
            profile.brightness,
            rgb == 0xff20132b ? Brightness.dark : Brightness.light,
          );
        });
      },
      variant: TargetPlatformVariant({
        TargetPlatform.android,
        TargetPlatform.iOS,
      }),
    );
  }
}
