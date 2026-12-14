import 'package:buzz/features/agents/agent_creation_draft.dart';
import 'package:buzz/features/agents/agents_page.dart';
import 'package:buzz/shared/deeplink/deep_link.dart';
import 'package:buzz/shared/hosted/browser_auth.dart';
import 'package:buzz/shared/hosted/builderlab_account.dart';
import 'package:buzz/shared/hosted/hosted_relay_auth.dart';
import 'package:buzz/shared/hosted/organization_environment.dart';
import 'package:buzz/shared/hosted/organization_sign_in.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:hooks_riverpod/misc.dart';
import 'package:http/testing.dart';

import 'agents_harness.dart';

/// Fakes the organization's browser sign-in, which reports a failure in its
/// status instead of throwing.
class _OrganizationSignIn extends OrganizationSignIn {
  _OrganizationSignIn(BuilderlabAccountClient account)
    : super(
        account: account,
        browser: BrowserAuth(origin: account.accountOrigin),
        reconnect: () async {},
      ) {
    status = OrganizationSessionStatus.signedOut;
  }

  int starts = 0;
  String? code;

  /// Whether [signIn] fails before any frame can see it running.
  bool failAtOnce = false;

  @override
  String? get failureCode => code;

  @override
  Future<void> signIn() async {
    starts++;
    status = OrganizationSessionStatus.signingIn;
    notifyListeners();
    if (failAtOnce) fail('browser-unavailable');
  }

  void fail(String failure) {
    code = failure;
    status = OrganizationSessionStatus.signedOut;
    notifyListeners();
  }
}

/// Runs as an internal build, for example:
/// `--dart-define=BUZZ_DISTRIBUTION=internal`
/// `--dart-define=BUZZ_BUILDERLAB_URL=https://id.example.org`
/// `--dart-define=BUZZ_BUILDERLAB_RELAYS=buzz.example.org`
void main() {
  final skip = !OrganizationEnvironment.enabled;
  final relay = 'wss://${OrganizationEnvironment.relayHosts.firstOrNull}';

  Future<(AgentsHarness, _OrganizationSignIn)> open(
    WidgetTester tester, {
    Widget? home,
    bool createOnOpen = false,
    bool failAtOnce = false,
    bool settle = true,
    List<Override> overrides = const [],
  }) async {
    final h = await AgentsHarness.create(relayUrl: relay);
    h.registry.signedIn = false;
    final signIn = _OrganizationSignIn(h.registry)..failAtOnce = failAtOnce;
    addTearDown(signIn.dispose);
    await h.open(
      tester,
      directory: const [],
      home: home,
      createOnOpen: createOnOpen,
      settle: settle,
      overrides: [
        organizationAccountProvider.overrideWithValue(h.registry),
        organizationSignInProvider.overrideWithValue(signIn),
        ...overrides,
      ],
    );
    return (h, signIn);
  }

  testWidgets('an agent card link is dropped at once, before any sign-in', (
    tester,
  ) async {
    var cardFetches = 0;
    final (_, signIn) = await open(
      tester,
      overrides: [
        agentCardClientProvider.overrideWithValue(
          () => MockClient((_) async {
            cardFetches++;
            return http.Response('{}', 404);
          }),
        ),
      ],
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () => showAgents(
              context,
              draft: const AgentCreationDeepLink('av_card'),
            ),
            child: const Text('Open link'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open link'));
    await tester.pumpAndSettle();
    expect(signIn.starts, 0);
    expect(cardFetches, 0);
    expect(
      find.text('Agent cards aren’t available in this build.'),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox());
  }, skip: skip);

  testWidgets(
    'Bestie creation reports an organization sign-in that fails at once',
    (tester) async {
      final (_, signIn) = await open(
        tester,
        createOnOpen: true,
        failAtOnce: true,
      );
      expect(signIn.starts, 1);
      expect(
        find.text(
          'Builderlab sign-in failed (browser-unavailable). Reopen Agents.',
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
    skip: skip,
  );

  testWidgets('Bestie creation reports a later organization sign-in failure', (
    tester,
  ) async {
    // The progress indicator stays active while the browser owns sign-in.
    final (_, signIn) = await open(tester, createOnOpen: true, settle: false);
    expect(signIn.starts, 1);
    await tester.pump();
    expect(
      find.text('Builderlab sign-in failed', findRichText: true),
      findsNothing,
    );
    signIn.fail('account-unavailable');
    await tester.pumpAndSettle();
    expect(
      find.text(
        'Builderlab sign-in failed (account-unavailable). Reopen Agents.',
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  }, skip: skip);
}
