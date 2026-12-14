import 'package:flutter/material.dart';

import '../../../shared/theme/theme.dart';
import '../../../shared/theme/buzz_icons.dart';
import '../../../shared/widgets/app_list.dart';
import '../../../shared/widgets/app_list_card.dart';

/// The current Solo chat's name and workspace, using standard settings rows.
class MeChatSettings extends StatelessWidget {
  const MeChatSettings({
    super.key,
    required this.workspaceName,
    this.renameRow,
    this.onWorkspaceTap,
  });

  final Widget? renameRow;
  final String workspaceName;
  final VoidCallback? onWorkspaceTap;

  @override
  Widget build(BuildContext context) {
    final workspace = AppListRowRaw(
      leading: SizedBox.square(
        dimension: 32,
        child: Icon(
          BuzzIcons.folder,
          size: 22,
          color: context.colors.onSurfaceVariant,
        ),
      ),
      title: Text(
        renameRow == null ? 'Workspace' : workspaceName,
        style: context.textTheme.bodyLarge,
      ),
      subtitle: renameRow != null
          ? null
          : Text(
              workspaceName,
              style: context.textTheme.bodySmall?.copyWith(
                color: context.colors.onSurfaceVariant,
              ),
            ),
      trailing: Icon(
        BuzzIcons.chevronRight,
        size: 18,
        color: context.colors.onSurfaceVariant,
      ),
      onTap: onWorkspaceTap,
    );
    AppListCard section(List<Widget> rows) => AppListCard(
      verticalPadding: Grid.twelve,
      dividerIndent: Grid.xs + Grid.md + Grid.xs,
      iconColumnWidth: Grid.md,
      children: rows,
    );
    final rename = renameRow;
    // Agents are chosen in the composer's stack, not here.
    return section([?rename, workspace]);
  }
}
