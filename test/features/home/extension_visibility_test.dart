import 'dart:async';

import 'package:buzz/features/home/home_page.dart';
import 'package:buzz/features/home/messages_navigation_bar.dart';
import 'package:buzz/features/settings/settings_page.dart';
import 'package:buzz/shared/extensions/extension_destination_button.dart';
import 'package:buzz/shared/extensions/extension_registry.dart';
import 'package:buzz/shared/extensions/extension_visibility.dart';
import 'package:buzz_extension_api/buzz_extension_api.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'extension_home_support.dart';

/// Showing and hiding extension destinations from Settings.
void main() {
  testWidgets('Settings shows or hides each extension destination', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(top: 47, bottom: 34);
    addTearDown(tester.view.reset);
    PackageInfo.setMockInitialValues(
      appName: 'Buzz',
      packageName: 'xyz.block.buzz',
      version: '0.0.0',
      buildNumber: '',
      buildSignature: '',
    );
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    const board = 'extension-destination-example.shy-board';
    const drafts = 'extension-destination-example.shy-drafts';
    const boardSwitch = 'extension-visibility-example.shy-board';
    const draftsSwitch = 'extension-visibility-example.shy-drafts';
    Future<void> openSettings() async {
      Navigator.of(
        tester.element(find.byType(HomePage, skipOffstage: false)),
      ).push(
        MaterialPageRoute<void>(
          builder: (_) => SettingsPage(
            profileHeader: const SizedBox.shrink(),
            identityRecoveryPageBuilder: (_) => const SizedBox.shrink(),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    // The switches sit one level below Settings, behind an Extensions row.
    Future<void> openExtensions() async {
      final row = find.byKey(const Key('settings-extensions'));
      await tester.ensureVisible(row);
      await tester.pumpAndSettle();
      await tester.tap(row);
      await tester.pumpAndSettle();
    }

    Future<void> leaveExtensions() async {
      await tester.tap(find.byTooltip('Back'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('settings-extensions')), findsOneWidget);
    }

    Future<void> closeSettings() async {
      Navigator.of(tester.element(find.byType(SettingsPage))).pop();
      await tester.pumpAndSettle();
    }

    // With no extensions, Settings has no Extensions section.
    await tester.pumpWidget(await extensionHome(const [], prefs: prefs));
    await tester.pumpAndSettle();
    await openSettings();
    expect(find.text('Sign out'), findsOneWidget);
    expect(find.text('Extensions'), findsNothing);
    expect(
      find.bySemanticsIdentifier(RegExp('^extension-visibility-')),
      findsNothing,
    );
    await closeSettings();

    // A destination shows unless it asks to start hidden, in the bar and in
    // the community menu.
    await tester.pumpWidget(
      await extensionHome(const [_ShyExtension()], prefs: prefs),
    );
    await tester.pumpAndSettle();
    expect(find.bySemanticsIdentifier(board), findsOneWidget);
    expect(find.bySemanticsIdentifier(drafts), findsNothing);
    expect(_menuDestinations(tester), ['Board']);

    // Settings lists both with their label, icon and current state.
    await tester.tap(find.bySemanticsIdentifier(board));
    await tester.pumpAndSettle();
    expect(find.text('Board page'), findsOneWidget);
    await openSettings();
    expect(find.bySemanticsIdentifier(draftsSwitch), findsNothing);
    expect(
      tester.getSemantics(find.byKey(const Key('settings-extensions'))),
      isSemantics(label: 'Extensions', isButton: true, hasTapAction: true),
    );
    await openExtensions();
    final section = find.bySemanticsIdentifier(draftsSwitch);
    await tester.ensureVisible(section);
    await tester.pumpAndSettle();
    expect(find.text('Extensions'), findsOneWidget);
    for (final (id, label, icon, on) in [
      (boardSwitch, 'Board', Icons.dashboard_outlined, true),
      (draftsSwitch, 'Drafts', Icons.edit_note, false),
    ]) {
      final row = find.bySemanticsIdentifier(id);
      expect(
        find.descendant(of: row, matching: find.byIcon(icon)),
        findsOneWidget,
      );
      expect(
        tester.getSemantics(row),
        isSemantics(
          identifier: id,
          label: label,
          hasToggledState: true,
          isToggled: on,
        ),
      );
    }

    // Turning one on and the other off takes effect at once, and the page of
    // the one turned off closes even under Settings, leaving Home.
    // As UI automation sees it: the merged row has the switch's identifier.
    tester.semantics.tap(
      find.semantics.byPredicate(
        (node) =>
            !node.isMergedIntoParent &&
            node.getSemanticsData().identifier == draftsSwitch,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsIdentifier(boardSwitch));
    await tester.pumpAndSettle();
    expect(
      tester.getSemantics(find.bySemanticsIdentifier(draftsSwitch)),
      isSemantics(isToggled: true),
    );
    await leaveExtensions();
    await closeSettings();
    expect(find.text('Board page'), findsNothing);
    expect(find.byType(MessagesNavigationBar).hitTestable(), findsOneWidget);
    expect(find.bySemanticsIdentifier(board), findsNothing);
    expect(find.bySemanticsIdentifier(drafts), findsOneWidget);
    expect(_menuDestinations(tester), ['Drafts']);

    // Settings still lists the hidden one, so it can be turned back on.
    await openSettings();
    await openExtensions();
    await tester.ensureVisible(find.bySemanticsIdentifier(boardSwitch));
    expect(find.bySemanticsIdentifier(boardSwitch), findsOneWidget);
    expect(find.bySemanticsIdentifier(draftsSwitch), findsOneWidget);

    // Widening the window with the page open keeps its Back, which returns to
    // the split Settings.
    tester.view.physicalSize = const Size(1000, 800);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Back').hitTestable());
    await tester.pumpAndSettle();
    expect(find.byTooltip('Close settings').hitTestable(), findsOneWidget);
    await closeSettings();
    tester.view.physicalSize = const Size(402, 874);
    await tester.pumpAndSettle();

    // The choices outlast the app.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(
      await extensionHome(const [_ShyExtension()], prefs: prefs),
    );
    await tester.pumpAndSettle();
    expect(find.bySemanticsIdentifier(board), findsNothing);
    expect(find.bySemanticsIdentifier(drafts), findsOneWidget);
    expect(_menuDestinations(tester), ['Drafts']);

    // Hiding the destination that's open closes it.
    await tester.tap(find.bySemanticsIdentifier(drafts));
    await tester.pumpAndSettle();
    expect(find.text('Drafts page'), findsOneWidget);
    final container = ProviderScope.containerOf(
      tester.element(find.text('Drafts page')),
    );
    await container
        .read(extensionDestinationShownProvider.notifier)
        .setShown(
          container
              .read(extensionDestinationsProvider)
              .firstWhere((hosted) => hosted.semanticsIdentifier == drafts),
          false,
        );
    await tester.pumpAndSettle();
    expect(find.text('Drafts page'), findsNothing);
    expect(find.byType(MessagesNavigationBar).hitTestable(), findsOneWidget);
    expect(find.byType(ExtensionDestinationButton), findsNothing);
    expect(_menuDestinations(tester), isEmpty);
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets('a page over an extension destination does not rebuild it', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(402, 874);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(top: 47, bottom: 34);
    addTearDown(tester.view.reset);
    final builds = <int>[0];
    await tester.pumpWidget(await extensionHome([_CountingExtension(builds)]));
    await tester.pumpAndSettle();
    await tester.tap(
      find.bySemanticsIdentifier('extension-destination-example.counting-page'),
    );
    await tester.pumpAndSettle();
    expect(find.text('Counted page'), findsOneWidget);
    final opened = builds.single;

    // Opening Settings over it, and coming back, leaves the page alone.
    final navigator = Navigator.of(tester.element(find.text('Counted page')));
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(builder: (_) => const Text('Over it')),
      ),
    );
    await tester.pumpAndSettle();
    navigator.pop();
    await tester.pumpAndSettle();
    expect(find.text('Counted page'), findsOneWidget);
    expect(builds.single, opened);
  });
}

/// The labels of the extension destinations in the community menu.
List<String> _menuDestinations(WidgetTester tester) => [
  for (final action in communityMenuActions(tester))
    if (action.symbol == 'puzzlepiece') action.label,
];

/// A fictional extension with one destination people opt in to.
final class _ShyExtension extends BuzzExtension {
  const _ShyExtension();

  @override
  String get id => 'example.shy';

  @override
  List<ExtensionDestination> destinations(ExtensionHost host) => [
    ExtensionDestination(
      id: 'board',
      label: 'Board',
      icon: Icons.dashboard_outlined,
      builder: (_) => const Text('Board page'),
    ),
    ExtensionDestination(
      id: 'drafts',
      label: 'Drafts',
      icon: Icons.edit_note,
      visibleByDefault: false,
      builder: (_) => const Text('Drafts page'),
    ),
  ];
}

/// A fictional extension that counts how often its page is built.
final class _CountingExtension extends BuzzExtension {
  const _CountingExtension(this.builds);

  /// One element, raised on each build of the page.
  final List<int> builds;

  @override
  String get id => 'example.counting';

  @override
  List<ExtensionDestination> destinations(ExtensionHost host) => [
    ExtensionDestination(
      id: 'page',
      label: 'Counted',
      icon: Icons.numbers,
      builder: (_) {
        builds[0]++;
        return const Text('Counted page');
      },
    ),
  ];
}
