import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/widgets/inbox_read_swipe.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('a short card fills a narrow row', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 320,
              child: InboxReadSwipe(
                id: 'short',
                onAction: () {},
                child: const Card(
                  key: ValueKey('card'),
                  margin: EdgeInsets.zero,
                  child: Text('ok'),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    expect(tester.getSize(find.byKey(const ValueKey('card'))).width, 320);
  });
}
