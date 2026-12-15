import 'package:buzz/shared/widgets/native_text_runs.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Chip extends StatelessWidget implements NativeTextChipSource {
  const _Chip(this.label);

  final String label;

  @override
  NativeTextChip nativeChip(BuildContext context) => NativeTextChip(
    label: '@$label',
    semanticsLabel: 'Mention: $label',
    ink: Colors.blue,
    fill: Colors.blue.withValues(alpha: 0.16),
    cornerRadius: 999,
  );

  @override
  Widget build(BuildContext context) => const SizedBox();
}

void main() {
  const base = TextStyle(fontSize: 16, color: Colors.black);
  const hidden = TextStyle(color: Colors.transparent, fontSize: 0.01);

  Future<NativeStyledText> convert(
    WidgetTester tester,
    TextSpan span, {
    TextScaler scaler = TextScaler.noScaling,
  }) async {
    late NativeStyledText styled;
    await tester.pumpWidget(
      Builder(
        builder: (context) {
          styled = nativeStyledText(context, span, scaler: scaler);
          return const SizedBox();
        },
      ),
    );
    return styled;
  }

  testWidgets('lists only what a span changes from the base style, in text '
      'order, and speaks the visible text', (tester) async {
    final styled = await convert(
      tester,
      const TextSpan(
        style: base,
        children: [
          TextSpan(text: 'plain '),
          TextSpan(text: '**', style: hidden),
          TextSpan(
            text: 'bold',
            style: TextStyle(fontWeight: FontWeight.w700),
          ),
          TextSpan(text: '**', style: hidden),
          TextSpan(
            text: ' it',
            style: TextStyle(
              fontStyle: FontStyle.italic,
              decoration: TextDecoration.lineThrough,
            ),
          ),
          TextSpan(
            text: ' code',
            style: TextStyle(
              fontFamily: 'GeistMono',
              backgroundColor: Colors.grey,
            ),
          ),
        ],
      ),
    );

    expect(styled.length, 'plain **bold** it code'.length);
    expect(styled.runs, [
      {'start': 6, 'end': 8, 'size': 0.01, 'color': 0},
      {'start': 8, 'end': 12, 'weight': 700},
      {'start': 12, 'end': 14, 'size': 0.01, 'color': 0},
      {'start': 14, 'end': 17, 'italic': true, 'strike': true},
      {
        'start': 17,
        'end': 22,
        'family': 'GeistMono',
        'background': Colors.grey.toARGB32(),
      },
    ]);
  });

  testWidgets('a chip takes one character, its hidden source follows, and a '
      'reader speaks the chip alone', (tester) async {
    final styled = await convert(
      tester,
      TextSpan(
        style: base,
        children: [
          const TextSpan(text: 'hi '),
          const WidgetSpan(child: _Chip('Sam')),
          const TextSpan(text: 'Sam', style: hidden, semanticsLabel: ''),
          const TextSpan(text: ' there'),
        ],
      ),
      scaler: const TextScaler.linear(2),
    );

    expect(styled.length, 'hi @Sam there'.length);
    expect(styled.spoken, 'hi Mention: Sam there');
    expect(styled.runs, hasLength(2));
    final chip = styled.runs.first;
    expect(chip['start'], 3);
    expect(chip['end'], 4);
    expect(chip['chip'], containsPair('label', '@Sam'));
    expect(chip['chip'], containsPair('size', 32.0));
    expect(styled.runs.last, {'start': 4, 'end': 7, 'size': 0.02, 'color': 0});
  });
}
