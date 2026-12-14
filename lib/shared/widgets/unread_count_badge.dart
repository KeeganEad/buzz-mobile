import 'package:flutter/material.dart';

import '../theme/theme.dart';

class UnreadCountBadge extends StatelessWidget {
  const UnreadCountBadge({super.key, required this.count});
  final int count;

  @override
  Widget build(BuildContext context) {
    final label = MaterialLocalizations.of(context).formatDecimal(count);
    return Container(
      constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
      padding: const EdgeInsets.symmetric(
        horizontal: Grid.xxs,
        vertical: Grid.quarter,
      ),
      decoration: ShapeDecoration(
        shape: const StadiumBorder(),
        color: context.colors.primary,
      ),
      child: Center(
        widthFactor: 1,
        heightFactor: 1,
        child: Text(
          label,
          maxLines: 1,
          semanticsLabel: '$label unread ${count == 1 ? 'update' : 'updates'}',
          style: navigationChatTitleTextStyle.copyWith(
            color: context.colors.onPrimary,
            fontSize: 13,
            height: 1,
            fontWeight: FontWeight.w600,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ),
    );
  }
}
