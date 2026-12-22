import 'dart:async';

import 'package:buzz/shared/widgets/onboarding_loading_page.dart';
import 'package:buzz/features/onboarding/self_hosted_entry_sheet.dart';
import 'package:buzz/shared/auth/auth.dart';
import 'package:buzz/shared/hosted/device_identity_source.dart';
import 'package:buzz/shared/hosted/self_hosted_entry.dart';
import 'package:buzz/shared/widgets/ios_navigation_bar.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/widget_helpers.dart';

class _Entry extends SelfHostedEntry {
  @override
  Future<({List<DeviceIdentityChoice> choices, bool complete})>
  choices() async => (choices: const <DeviceIdentityChoice>[], complete: true);

  @override
  Future<Community> prepare({
    required String relay,
    required String name,
    String? nsec,
    String? savedPubkey,
    bool create = false,
    required bool Function() isCurrent,
  }) async => Community.create(
    name: name,
    relayUrl: relay,
    pubkey: 'a' * 64,
    nsec: null,
  );
}

class _Auth extends AuthNotifier {
  @override
  Future<AuthState> build() async =>
      const AuthState(status: AuthStatus.unauthenticated);

  @override
  Future<void> authenticateWithCommunity(
    Community community, {
    bool Function()? shouldContinue,
    bool activate = true,
  }) async {}
}

class _HeldAuth extends _Auth {
  _HeldAuth(this.admission);
  final Completer<void> admission;

  @override
  Future<void> authenticateWithCommunity(
    Community community, {
    bool Function()? shouldContinue,
    bool activate = true,
  }) => admission.future;
}

void main() {
  testWidgets('a joined full-screen entry leaves on its loading page', (
    tester,
  ) async {
    FlutterSecureStorage.setMockInitialValues({});
    final messenger = tester.binding.defaultBinaryMessenger;
    final bars = <int>[];
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
      call,
    ) async {
      if (call.method == 'create') {
        final args = call.arguments as Map;
        final id = args['id'] as int;
        messenger.setMockMethodCallHandler(
          MethodChannel('${args['viewType']}/$id'),
          (_) async => null,
        );
        if (args['viewType'] == IosNavigationBar.viewType) bars.add(id);
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(
        SystemChannels.platform_views,
        null,
      ),
    );
    bool? joined;
    await tester.pumpWidget(
      WidgetHelpers.testable(
        overrides: [
          selfHostedEntryProvider.overrideWithValue(_Entry()),
          authProvider.overrideWith(_Auth.new),
        ],
        child: Builder(
          builder: (context) => TextButton(
            onPressed: () async => joined = await showSelfHostedEntry(
              context,
              relay: 'wss://example.com',
              name: 'Example',
              fullScreen: true,
            ),
            child: const Text('Open join'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open join'));
    await tester.pumpAndSettle();
    final formBars = bars.length;
    await tester.tap(find.text('Create an identity and join').hitTestable());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(joined, isTrue);
    expect(find.byType(OnboardingLoadingPage), findsOneWidget);
    await tester.pumpAndSettle();
    expect(find.byType(SelfHostedEntrySheet), findsNothing);
    // Rebuilding the form on its way out would create another native bar
    // while the page underneath is being revealed.
    expect(bars, hasLength(formBars));
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets(
    'a join finishing under a dialog closes the entry, not the dialog',
    (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      final admission = Completer<void>();
      late BuildContext root;
      bool? joined;
      await tester.pumpWidget(
        WidgetHelpers.testable(
          overrides: [
            selfHostedEntryProvider.overrideWithValue(_Entry()),
            authProvider.overrideWith(() => _HeldAuth(admission)),
          ],
          child: Builder(
            builder: (context) {
              root = context;
              return TextButton(
                onPressed: () async => joined = await showSelfHostedEntry(
                  context,
                  relay: 'wss://example.com',
                  name: 'Example',
                ),
                child: const Text('Open join'),
              );
            },
          ),
        ),
      );
      await tester.tap(find.text('Open join'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Create an identity and join').hitTestable());
      await tester.pump();
      // A deep link's warning lands on the root navigator while admission runs.
      unawaited(
        showDialog<void>(
          context: root,
          builder: (_) =>
              const AlertDialog(title: Text('Community unavailable')),
        ),
      );
      await tester.pumpAndSettle();
      admission.complete();
      await tester.pumpAndSettle();
      expect(joined, isTrue);
      expect(find.byType(SelfHostedEntrySheet), findsNothing);
      expect(find.text('Community unavailable'), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
}
