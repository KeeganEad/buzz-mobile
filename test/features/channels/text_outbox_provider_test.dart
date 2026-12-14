import 'package:buzz/features/channels/text_outbox_provider.dart';
import 'package:buzz/shared/mentions/mention_tags.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('verifyImplicitSoloAgents', () {
    final cases =
        <
          ({
            String name,
            List<String> agents,
            Set<String> owned,
            bool current,
            Matcher outcome,
            List<String> checked,
          })
        >[
          (
            name: 'nothing implicit sends without a check',
            agents: const [],
            owned: const {},
            current: true,
            outcome: completes,
            checked: const [],
          ),
          (
            name: 'every stack agent still owned sends',
            agents: ['a', 'b', 'a'],
            owned: {'a', 'b'},
            current: true,
            outcome: completes,
            checked: ['a', 'b'],
          ),
          (
            name: 'one agent no longer owned stops the send',
            agents: ['a', 'b', 'c'],
            owned: {'a', 'c'},
            current: true,
            outcome: throwsA(
              isA<MentionTagException>().having(
                (error) => error.error,
                'error',
                MentionTagError.notMember,
              ),
            ),
            checked: ['a', 'b', 'c'],
          ),
          (
            name: 'a send that went stale while checking is not delivered',
            agents: ['a'],
            owned: {'a'},
            current: false,
            outcome: throwsA(isA<ActiveCommunityChangedError>()),
            checked: ['a'],
          ),
        ];
    for (final c in cases) {
      test(c.name, () async {
        final checked = <String>[];
        await expectLater(
          verifyImplicitSoloAgents(
            c.agents,
            owns: (agent) async {
              checked.add(agent);
              return c.owned.contains(agent);
            },
            isCurrent: () => c.current,
          ),
          c.outcome,
        );
        expect(checked, c.checked);
      });
    }
  });
}
