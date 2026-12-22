part of '../settings_page.dart';

class _ChatSettings extends ConsumerWidget {
  const _ChatSettings();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final verified = ref.watch(chatNamePreferenceAvailableProvider);
    final full = verified && ref.watch(showFullNamesProvider);
    return Column(
      children: [
        const _FollowUpSetting(),
        if (verified)
          AppListCard(
            verticalPadding: Grid.twelve,
            children: [
              BuzzSettingMenu<bool>(
                controlKey: const ValueKey('show-people-by'),
                grouped: true,
                enabled: true,
                label: 'Show people by',
                value: full,
                valueLabel: full ? 'Full name' : 'Display name',
                options: const [
                  BuzzSettingMenuOption(label: 'Display name', value: false),
                  BuzzSettingMenuOption(label: 'Full name', value: true),
                ],
                onSelected: ref.read(showFullNamesProvider.notifier).select,
              ),
            ],
          ),
      ],
    );
  }
}

class _FollowUpSetting extends ConsumerWidget {
  const _FollowUpSetting();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final queued = ref.watch(followUpBehavior);
    return AppListCard(
      verticalPadding: Grid.twelve,
      children: [
        BuzzSettingMenu<bool>(
          controlKey: const ValueKey('follow-up-behavior'),
          grouped: true,
          enabled: true,
          label: 'Follow-up behavior',
          value: queued,
          valueLabel: queued ? 'Queue' : 'Send immediately',
          options: const [
            BuzzSettingMenuOption(label: 'Send immediately', value: false),
            BuzzSettingMenuOption(label: 'Queue', value: true),
          ],
          onSelected: ref.read(followUpBehavior.notifier).setQueued,
        ),
      ],
    );
  }
}
