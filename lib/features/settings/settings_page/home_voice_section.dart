part of '../settings_page.dart';

class _HomeVoiceSection extends HookConsumerWidget {
  const _HomeVoiceSection({this.showTitle = false});

  final bool showTitle;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final key = ref.watch(homeNovaKeyProvider);
    final status = ref.watch(homeNovaConfiguredProvider);
    final input = useTextEditingController(keys: [key]);
    useListenable(input);
    final busy = useState(false);
    final feedback = useState<String?>(null);
    final playback = useMemoized(HomeSpeechPlayback.new);
    useEffect(
      () =>
          () => unawaited(playback.stop()),
      [playback, key],
    );

    Future<void> testVoice() async {
      if (key == null || busy.value) return;
      busy.value = true;
      feedback.value = 'Playing Nova…';
      try {
        final ok = await playback.speak(
          'Nova is ready in Buzz Home.',
          nova: key.speak,
        );
        if (context.mounted) {
          feedback.value = ok
              ? 'Voice test complete.'
              : 'Couldn’t play Nova. Check your key and internet connection.';
        }
      } finally {
        if (context.mounted) busy.value = false;
      }
    }

    Future<void> update({required bool remove}) async {
      if (key == null || busy.value) return;
      final value = input.text.trim();
      if (!remove &&
          (!value.startsWith('sk-') ||
              value.length < 20 ||
              RegExp(r'\s').hasMatch(value))) {
        feedback.value = 'Enter a valid OpenAI API key.';
        return;
      }
      busy.value = true;
      feedback.value = null;
      try {
        if (remove) {
          await key.remove();
        } else {
          await key.save(value);
        }
        if (!context.mounted) return;
        input.clear();
        ref.invalidate(homeNovaConfiguredProvider);
        feedback.value = remove ? 'Key removed.' : 'Key saved on this iPhone.';
      } catch (_) {
        if (context.mounted) feedback.value = 'Couldn’t update the Keychain.';
      } finally {
        if (context.mounted) busy.value = false;
      }
    }

    return AppListCard(
      verticalPadding: Grid.twelve,
      children: [
        Padding(
          padding: const EdgeInsets.all(Grid.gutter),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (showTitle) ...[
                Text('Home voice', style: context.textTheme.titleMedium),
                const SizedBox(height: Grid.xs),
              ],
              const Text(
                'Buzz sends your transcribed request and the type of screen you’re on to OpenAI to interpret in-app navigation. It sends the spoken reply to play Nova. '
                'Your key is saved in Keychain on this iPhone.',
              ),
              const SizedBox(height: Grid.sm),
              TextField(
                controller: input,
                decoration: InputDecoration(
                  labelText: status.value == true
                      ? 'Replace OpenAI API key'
                      : 'OpenAI API key',
                ),
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                enableIMEPersonalizedLearning: false,
                enabled: key != null && !busy.value,
              ),
              const SizedBox(height: Grid.xs),
              if (feedback.value case final message?)
                Semantics(liveRegion: true, child: Text(message)),
              Wrap(
                spacing: Grid.xs,
                children: [
                  if (status.value == true)
                    TextButton(
                      onPressed: busy.value ? null : testVoice,
                      child: const Text('Test Nova'),
                    ),
                  if (status.value == true)
                    TextButton(
                      onPressed: busy.value ? null : () => update(remove: true),
                      child: const Text('Remove key'),
                    ),
                  FilledButton(
                    onPressed:
                        busy.value || key == null || input.text.trim().isEmpty
                        ? null
                        : () => update(remove: false),
                    child: const Text('Save key'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}
