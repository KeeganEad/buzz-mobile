import 'package:buzz/shared/theme/app_theme.dart';
import 'package:buzz/shared/theme/expressive.dart';
import 'package:buzz/shared/widgets/buzz_switch.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

final _before = FocusNode(debugLabel: 'Before');
final _after = FocusNode(debugLabel: 'After');

void main() {
  testWidgets(
    'Android switches show state icons and retain native interactions',
    (tester) async {
      for (final theme in [AppTheme.light(), AppTheme.dark()]) {
        var value = false;
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) => Column(
                  children: [
                    BuzzSwitch(
                      value: value,
                      onChanged: (next) => setState(() => value = next),
                    ),
                    const SwitchListTile.adaptive(
                      value: true,
                      onChanged: null,
                      title: Text('Disabled'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final control = find.byType(BuzzSwitch);
        expect(tester.getSize(control).height, greaterThanOrEqualTo(48));
        final style = SwitchTheme.of(tester.element(control));
        if (expressiveAndroid) {
          expect(style.thumbIcon!.resolve({})!.icon, Icons.close_rounded);
          expect(
            style.thumbIcon!.resolve({WidgetState.selected})!.icon,
            Icons.check_rounded,
          );
          expect(
            style.trackOutlineColor!.resolve({}),
            theme.colorScheme.onSurfaceVariant,
          );
          expect(style.thumbColor!.resolve({WidgetState.disabled}), isNull);
        }
        await tester.tap(control);
        await tester.pumpAndSettle();
        expect(value, isTrue);
        await tester.drag(control, const Offset(-60, 0));
        await tester.pumpAndSettle();
        expect(value, isFalse);
        expect(
          tester.widget<Switch>(find.byType(Switch).last).onChanged,
          isNull,
        );
      }
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
  final ios = TargetPlatformVariant.only(TargetPlatform.iOS);

  testWidgets('keyboard focus skips the UIKit view and shows the ring', (
    tester,
  ) async {
    final updates = _mockSwitchViews(tester);
    await tester.pumpWidget(_host(value: false, onChanged: (_) {}));
    await tester.pump();
    expect(find.byType(UiKitView), findsOneWidget);

    _before.requestFocus();
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(_switchHasFocus(tester), isTrue);
    expect(updates.last['focused'], isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(_after.hasPrimaryFocus, isTrue);
    expect(updates.last['focused'], isFalse);
  }, variant: ios);

  testWidgets('a drag near the top edge of the row still toggles', (
    tester,
  ) async {
    _mockSwitchViews(tester);
    var value = true;
    await tester.pumpWidget(
      StatefulBuilder(
        builder: (context, setState) => _host(
          value: value,
          onChanged: (next) => setState(() => value = next),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(UiKitView), findsOneWidget);

    final center = tester.getCenter(find.byType(BuzzSwitch));
    await tester.dragFrom(center - const Offset(0, 23), const Offset(-60, 0));
    await tester.pumpAndSettle();
    expect(value, isFalse);
  }, variant: ios);

  testWidgets('a value change without a native handler raises no error', (
    tester,
  ) async {
    _mockSwitchViews(tester, handleUpdates: false);
    await tester.pumpWidget(_host(value: false, onChanged: (_) {}));
    await tester.pump();
    expect(find.byType(UiKitView), findsOneWidget);

    await tester.pumpWidget(_host(value: true, onChanged: (_) {}));
    await tester.pump();
    expect(tester.takeException(), isNull);
  }, variant: ios);
}

/// Mocks UIKit view creation and returns every `update` payload sent to a
/// created switch. With [handleUpdates] false, each update gets the reply of a
/// channel whose native handler is gone.
List<Map<Object?, Object?>> _mockSwitchViews(
  WidgetTester tester, {
  bool handleUpdates = true,
}) {
  final updates = <Map<Object?, Object?>>[];
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
    call,
  ) async {
    if (call.method == 'create') {
      final id = (call.arguments as Map)['id'];
      final channel = MethodChannel('buzz/switch/$id');
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (!handleUpdates) throw MissingPluginException();
        if (call.method == 'update') {
          updates.add(call.arguments as Map<Object?, Object?>);
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    }
    return null;
  });
  addTearDown(
    () =>
        messenger.setMockMethodCallHandler(SystemChannels.platform_views, null),
  );
  return updates;
}

bool _switchHasFocus(WidgetTester tester) {
  final focused = FocusManager.instance.primaryFocus?.context;
  if (focused == null) return false;
  final control = tester.element(find.byType(Switch));
  var inside = false;
  focused.visitAncestorElements((ancestor) {
    inside = ancestor == control;
    return !inside;
  });
  return inside;
}

/// A settings-height row holding the switch between two other focusables.
Widget _host({required bool value, required ValueChanged<bool> onChanged}) {
  return MaterialApp(
    home: Scaffold(
      body: Column(
        children: [
          TextButton(
            focusNode: _before,
            onPressed: () {},
            child: const Text('Before'),
          ),
          SizedBox(
            height: 52,
            child: Align(
              alignment: Alignment.centerRight,
              child: BuzzSwitch(value: value, onChanged: onChanged),
            ),
          ),
          TextButton(
            focusNode: _after,
            onPressed: () {},
            child: const Text('After'),
          ),
        ],
      ),
    ),
  );
}
