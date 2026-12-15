import '../../../shared/widgets/leading_section.dart';
import '../../../shared/widgets/section_state_chevron.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../../shared/theme/theme.dart';
import '../../../shared/widgets/collapsible_section_body.dart';
import '../../../shared/widgets/animated_list_rows.dart';
import '../../../shared/widgets/collapsible_sliver_body.dart';

import '../channel_sections/section_options_button.dart';
import '../channels_page/filters.dart';

/// Whether the Solo heading is open, kept while Messages shows it, so Next
/// Unread can skip the chats a closed Solo hides.
final soloSectionExpandedProvider =
    NotifierProvider.autoDispose<SoloSectionExpanded, bool>(
      SoloSectionExpanded.new,
    );

class SoloSectionExpanded extends Notifier<bool> {
  @override
  bool build() => true;

  void toggle() => state = !state;
}

/// A project or unassigned-chat section matching the Channels list headings.
class MeSection extends HookWidget {
  const MeSection({
    super.key,
    required this.label,
    required this.children,
    this.sliver = false,
    this.compactHeaderGap = false,
    this.onFilter,
    this.expanded,
    this.onToggle,
  }) : buildBody = null;

  const MeSection.sliverBody({
    super.key,
    required this.label,
    required this.buildBody,
    this.onFilter,
    this.compactHeaderGap = false,
  }) : sliver = true,
       expanded = null,
       onToggle = null,
       children = const [];

  final String label;
  final VoidCallback? onFilter;
  final bool sliver;
  final bool compactHeaderGap;
  final List<Widget> children;
  final Widget Function(bool expanded)? buildBody;

  /// Open state kept by the caller; without it the section keeps its own.
  final bool? expanded;
  final VoidCallback? onToggle;

  @override
  Widget build(BuildContext context) {
    final own = useState(true);
    final isOpen = expanded ?? own.value;
    void toggleOpen() =>
        onToggle != null ? onToggle!() : own.value = !own.value;
    final inset = compactHeaderGap ? Grid.inventoryRowInset : Grid.xxs;
    final toggle = Semantics(
      label: label,
      excludeSemantics: true,
      onTap: toggleOpen,
      button: true,
      expanded: isOpen,
      child: InkWell(
        borderRadius: BorderRadius.circular(Radii.md),
        onTap: toggleOpen,
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            Grid.xxs,
            compactHeaderGap ? LeadingSection.topInset(context) : inset,
            Grid.xxs,
            inset,
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: compactHeaderGap ? 0 : 28),
            child: SectionHeadingLabel(label: label, expanded: isOpen),
          ),
        ),
      ),
    );
    final header = onFilter == null
        ? toggle
        : Row(
            children: [
              Expanded(child: toggle),
              Padding(
                padding: EdgeInsets.zero,
                child: SectionOptionsButton(
                  tooltip: '$label options',
                  onPressed: onFilter!,
                ),
              ),
            ],
          );
    // Chats that join or leave the section grow in or collapse out.
    final rows = [
      for (final (:row, :motion) in useAnimatedRows(children, (w) => w.key))
        row.key == null
            ? row
            : AnimatedListRow(
                key: AnimatedRowKey(row.key),
                motion: motion,
                child: row,
              ),
    ];
    if (sliver) {
      return SliverMainAxisGroup(
        slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.only(
                left: MessagesSectionOptions.leadingInset(context) - Grid.xxs,
                right: Grid.gutter - Grid.xxs,
              ),
              child: header,
            ),
          ),
          CollapsibleSliverBody(
            expanded: isOpen,
            sliver: SliverList.list(children: rows),
          ),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        header,
        CollapsibleSectionBody(
          expanded: isOpen,
          child: Column(children: rows),
        ),
      ],
    );
  }
}
