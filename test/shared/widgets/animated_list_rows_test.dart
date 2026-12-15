import 'package:buzz/shared/widgets/animated_list_rows.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:flutter_test/flutter_test.dart';

/// Shows [rows] through [useAnimatedRows], one row per id.
class _Rows extends HookWidget {
  const _Rows(this.rows);

  final List<String> rows;

  @override
  Widget build(BuildContext context) {
    final shown = useAnimatedRows(rows, (id) => id);
    return Column(
      children: [
        for (final (:row, :motion) in shown)
          AnimatedListRow(
            key: AnimatedRowKey(row),
            motion: motion,
            child: SizedBox(height: 40, child: Text(row)),
          ),
      ],
    );
  }
}

/// Rows mid-motion: only a moving row clips and aligns its child.
final _moving = find.descendant(
  of: find.byType(_Rows),
  matching: find.byType(ClipRect),
);

void main() {
  Future<void> show(WidgetTester tester, List<String> rows) =>
      tester.pumpWidget(MaterialApp(home: Scaffold(body: _Rows(rows))));

  testWidgets('the first build appears without motion, and a first row '
      'joining a list empty from then on grows in', (tester) async {
    await show(tester, const ['a']);
    expect(_moving, findsNothing);
    expect(find.text('a'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await show(tester, const []);
    await show(tester, const ['a']);
    expect(_moving, findsOneWidget);
    await tester.pump(const Duration(milliseconds: 300));
    expect(_moving, findsNothing);
  });

  testWidgets('the last row leaves with motion, and coming back mid-exit '
      'shows it once', (tester) async {
    await show(tester, const ['a']);
    await show(tester, const []);
    await tester.pump(const Duration(milliseconds: 100));
    // Still collapsing.
    expect(find.text('a'), findsOneWidget);
    expect(_moving, findsOneWidget);

    await show(tester, const ['a']);
    expect(tester.takeException(), isNull);
    expect(find.text('a'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('a'), findsOneWidget);
    expect(_moving, findsNothing);
  });

  testWidgets('a departed last row is gone once its exit ends', (tester) async {
    await show(tester, const ['a']);
    await show(tester, const []);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('a'), findsNothing);
  });

  testWidgets('a row keeps its state through rest, moving and rest', (
    tester,
  ) async {
    Future<void> row(RowMotion motion) => tester.pumpWidget(
      MaterialApp(
        home: AnimatedListRow(
          key: const AnimatedRowKey('a'),
          motion: motion,
          child: const _Stateful(),
        ),
      ),
    );
    await row(RowMotion.none);
    final state = tester.state(find.byType(_Stateful));
    await row(RowMotion.entering);
    expect(find.byType(ClipRect), findsOneWidget);
    expect(tester.state(find.byType(_Stateful)), same(state));
    await tester.pump(const Duration(milliseconds: 300));
    await row(RowMotion.none);
    expect(find.byType(ClipRect), findsNothing);
    expect(tester.state(find.byType(_Stateful)), same(state));
  });

  testWidgets('a resting row adds no controller or wrapper', (tester) async {
    await show(tester, const ['a']);
    await show(tester, const ['a', 'b']);
    await tester.pump(const Duration(milliseconds: 300));
    expect(_moving, findsNothing);
    expect(
      find.descendant(
        of: find.byType(_Rows),
        matching: find.byType(AnimatedBuilder),
      ),
      findsNothing,
    );
  });
}

class _Stateful extends StatefulWidget {
  const _Stateful();

  @override
  State<_Stateful> createState() => _StatefulState();
}

class _StatefulState extends State<_Stateful> {
  @override
  Widget build(BuildContext context) => const SizedBox(height: 40);
}
