import 'package:buzz/features/profile/profile_setup_avatar_editor.dart';
import 'package:buzz/features/profile/profile_setup_empty_avatar.dart';
import 'package:buzz/features/profile/profile_avatar_draft.dart';
import 'package:buzz/features/profile/profile_avatar_editor.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:image/image.dart' as image;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('buzz/profile_avatar_sheet'),
          (_) async => null,
        );
  });
  testWidgets('accepted draft can reopen and finish without reselecting', (
    tester,
  ) async {
    final draft = ProfileImageAvatarDraft(
      Uint8List.fromList(image.encodeJpg(image.Image(width: 8, height: 8))),
    );
    ProfileAvatarDraft? accepted;
    Rect? nativePreview;
    Future<void> open(ProfileAvatarDraft? initial) async {
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: ProfileSetupAvatarEditor(
              key: UniqueKey(),
              initialDraft: initial,
              onPreviewReady: (rect) async {
                nativePreview = rect;
              },
              onFinished: (value) => accepted = value,
            ),
          ),
        ),
      );
      await tester.pump();
    }

    await open(null);
    final openingEditor = tester.widget<ProfileAvatarEditor>(
      find.byType(ProfileAvatarEditor),
    );
    expect(openingEditor.draft, isNull);
    expect(find.byType(ProfileSetupEmptyAvatar), findsOneWidget);
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, 'Done'))
          .onPressed,
      isNull,
    );
    await tester.tap(find.byTooltip('Back to profile'));
    await tester.pump();
    expect(accepted, isNull);
    tester
        .widget<ProfileAvatarEditor>(find.byType(ProfileAvatarEditor))
        .onDraftChanged(draft);
    await tester.pump();
    await tester.tap(find.text('Done'));
    await tester.pump();
    expect(accepted, same(draft));
    nativePreview = null;
    await open(accepted);
    expect(nativePreview, isNotNull);
    expect(nativePreview!.width, greaterThan(0));
    accepted = null;
    expect(find.byTooltip('Back to profile'), findsOneWidget);
    await tester.tap(find.text('Done'));
    await tester.pump();
    expect(accepted, same(draft));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('discarding a new avatar crossfades to the empty circle', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: ProfileSetupAvatarEditor(
            key: UniqueKey(),
            anchoredPreview: const Rect.fromLTWH(306.5, 236.5, 187, 187),
            onFinished: (draft) => expect(draft, isNull),
          ),
        ),
      ),
    );
    Future<void> send(String method) =>
        tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          'buzz/profile_avatar_sheet',
          const StandardMethodCodec().encodeMethodCall(MethodCall(method)),
          (_) {},
        );
    await tester.pump();
    await send('reveal');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(ProfileSetupEmptyAvatar), findsOneWidget);
    expect(
      tester
          .widget<ProfileAvatarEditor>(find.byType(ProfileAvatarEditor))
          .draft,
      isNull,
    );
    await send('back');
    await tester.pump();
    double emptyOpacity() => tester
        .widget<Opacity>(
          find.byKey(const ValueKey('avatar-return-empty-opacity')),
        )
        .opacity;
    expect(emptyOpacity(), 0);
    final hiding = send('hide');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(emptyOpacity(), closeTo(0.5, 0.01));
    expect(
      tester
          .widget<Opacity>(
            find.byKey(const ValueKey('avatar-return-draft-opacity')),
          )
          .opacity,
      closeTo(0.5, 0.01),
    );
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump();
    await hiding;
    expect(emptyOpacity(), 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('avatar draft editor lays out within a full height sheet', (
    tester,
  ) async {
    for (final anchor in <Rect?>[
      null,
      const Rect.fromLTWH(290, 200, 220, 220),
    ]) {
      Rect? previewRect;
      ProfileAvatarDraft? accepted;
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: ProfileSetupAvatarEditor(
              key: ValueKey(anchor),
              anchoredPreview: anchor,
              onFinished: (draft) => accepted = draft,
              onPreviewReady: (rect) async {
                previewRect = rect;
              },
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Done'), anchor == null ? findsOneWidget : findsNothing);
      expect(previewRect, isNotNull);
      expect(previewRect!.width, greaterThan(0));
      expect(previewRect!.height, greaterThan(0));
      if (anchor != null) {
        expect(
          tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor,
          Colors.transparent,
        );
        expect(previewRect, anchor);
        expect(find.text('Cancel'), findsNothing);
        expect(find.text('Profile photo'), findsNothing);
        // UIKit owns the buttons; exercise the same channel as its Done action.
        await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          'buzz/profile_avatar_sheet',
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('reveal', {
              'x': 290.0,
              'y': 220.0,
              'width': 220.0,
              'height': 220.0,
            }),
          ),
          (_) {},
        );
        await tester.pump();
        final visibleAvatar = find.byType(ProfileSetupEmptyAvatar);
        expect(tester.getTopLeft(visibleAvatar).dy, 220);
        expect(tester.getSize(visibleAvatar), const Size.square(220));
        await tester.pump(const Duration(milliseconds: 100));
        expect(
          tester.getTopLeft(visibleAvatar).dy,
          allOf(greaterThanOrEqualTo(220), lessThanOrEqualTo(220)),
        );
        expect(tester.getSize(visibleAvatar), const Size.square(220));
        await tester.pump(const Duration(milliseconds: 100));
        expect(tester.getTopLeft(visibleAvatar).dy, closeTo(220, 0.01));
        // Empty native previews start 15% smaller, then reach editor size.
        await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          'buzz/profile_avatar_sheet',
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('reveal', {
              'x': 306.5,
              'y': 236.5,
              'width': 187.0,
              'height': 187.0,
            }),
          ),
          (_) {},
        );
        await tester.pump();
        double paintedWidth() =>
            tester.getBottomRight(visibleAvatar).dx -
            tester.getTopLeft(visibleAvatar).dx;
        expect(paintedWidth(), closeTo(187, 0.01));
        expect(tester.getTopLeft(visibleAvatar).dy, closeTo(236.5, 0.01));
        await tester.pump(const Duration(milliseconds: 100));
        expect(paintedWidth(), allOf(greaterThan(187), lessThanOrEqualTo(220)));
        await tester.pump(const Duration(milliseconds: 100));
        expect(paintedWidth(), closeTo(220, 0.01));
        // Saving returns to the full-size native avatar, without shrinking.
        var hideCompleted = false;
        final hiding = tester.binding.defaultBinaryMessenger
            .handlePlatformMessage(
              'buzz/profile_avatar_sheet',
              const StandardMethodCodec().encodeMethodCall(
                const MethodCall('hide', {
                  'x': 290.0,
                  'y': 220.0,
                  'width': 220.0,
                  'height': 220.0,
                }),
              ),
              (_) => hideCompleted = true,
            );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(paintedWidth(), closeTo(220, 0.01));
        expect(hideCompleted, isFalse);
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pump(const Duration(milliseconds: 16));
        await tester.pump();
        expect(hideCompleted, isTrue);
        await hiding;
        await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          'buzz/profile_avatar_sheet',
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('reveal'),
          ),
          (_) {},
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          'buzz/profile_avatar_sheet',
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('done'),
          ),
          (_) {},
        );
        await tester.pump();
        expect(accepted, isNull);
      }
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });
}
