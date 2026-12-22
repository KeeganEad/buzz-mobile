part of '../settings_page.dart';

class _StatusSection extends StatelessWidget {
  const _StatusSection({this.onSetStatus});

  final void Function(BuildContext context)? onSetStatus;

  @override
  Widget build(BuildContext context) {
    return AppListCard(
      key: const ValueKey('status-identity-options'),
      verticalPadding: Grid.twelve,
      children: [
        Semantics(
          button: true,
          child: AppListRow(
            key: const ValueKey('settings-set-status'),
            icon: BuzzIcons.smilePlus,
            title: 'Set status',
            trailing: const _RowChevron(),
            onTap: () {
              unawaited(HapticFeedback.selectionClick());
              onSetStatus?.call(context);
            },
          ),
        ),
      ],
    );
  }
}
