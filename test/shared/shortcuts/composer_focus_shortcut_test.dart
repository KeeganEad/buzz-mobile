import 'package:buzz/shared/shortcuts/keyboard_shortcuts.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('Mod+L skips a newer composer that cannot take focus', (
    tester,
  ) async {
    final focused = <String>[];
    final unregister = <VoidCallback>[];
    addTearDown(() {
      for (final remove in unregister) {
        remove();
      }
    });
    Widget composer(String name) => Builder(
      builder: (context) {
        unregister.add(
          registerShortcutComposer(context, () => focused.add(name)),
        );
        return const SizedBox();
      },
    );
    // A hidden tab's chat sits under ExcludeFocus and registered last. Each
    // composer sits right under its route's FocusScope, as a real one does.
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Column(
          children: [
            FocusScope(child: composer('shown')),
            ExcludeFocus(child: FocusScope(child: composer('hidden'))),
          ],
        ),
      ),
    );
    shortcutComposerFocus()!();
    expect(focused, ['shown']);
  });
}
