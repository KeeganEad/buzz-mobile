import 'package:flutter/material.dart';

import '../theme/theme.dart';
import 'ios_scroll_to_top.dart';

class TabletInboxScaffold extends StatelessWidget {
  const TabletInboxScaffold({
    super.key,
    required this.body,
    this.backgroundColor,
  });
  final Widget body;
  final Color? backgroundColor;
  @override
  Widget build(BuildContext context) => IosScrollToTop(
    child: Scaffold(
      backgroundColor: backgroundColor ?? context.colors.surface,
      body: body,
    ),
  );
}
