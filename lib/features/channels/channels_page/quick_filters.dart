part of '../channels_page.dart';

enum _QuickFilter {
  all('All'),
  unreads('Unreads'),
  favorites('Favorites'),
  project('Workspace');

  const _QuickFilter(this.label);
  final String label;
}

/// Messages' quick filters in the page header, over [quick] and [project],
/// which the list below reads.
class _MessagesQuickFilters extends HookConsumerWidget {
  const _MessagesQuickFilters({
    required this.quick,
    required this.project,
    required this.includeSolo,
  });

  final bool includeSolo;
  final ValueNotifier<_QuickFilter> quick;
  final ValueNotifier<String?> project;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final layout = ref.watch(sidebarLayoutProvider);
    final orderKey = ref.watch(mobileSectionOrderKeyProvider);
    final saved = orderKey == null
        ? const <String>[]
        : ref.watch(mobileSectionOrderProvider(orderKey)).value ??
              const <String>[];
    final stars = ref.watch(
      channelStarsProvider.select((state) => state.store.channels),
    );
    final soloIds = ref.watch(
      meGroupsProvider.select((g) => g.value?.channels ?? const <String>[]),
    );
    final hasFavorites = ref.watch(
      channelsProvider.select(
        (state) =>
            state.value?.any(
              (c) =>
                  c.isMember &&
                  !c.isArchived &&
                  (c.isStream || c.isDm) &&
                  stars[c.id]?.starred == true &&
                  (includeSolo || !c.isSoloChat(soloIds)),
            ) ??
            false,
      ),
    );
    final selected = useValueListenable(quick);
    useEffect(() {
      if (!hasFavorites && selected == _QuickFilter.favorites) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (context.mounted && quick.value == _QuickFilter.favorites) {
            quick.value = _QuickFilter.all;
          }
        });
      }
      return null;
    }, [selected, hasFavorites]);
    final projectKey = useValueListenable(project);
    return _QuickFilterBar(
      hasFavorites: hasFavorites,
      selected: selected,
      // The list's saved section order.
      projects: {
        for (final key in resolveMobileSectionOrder(layout.sectionKeys, saved))
          if (key.startsWith('group:'))
            if (layout.section(key.substring(6)) case final section?)
              key: section.name,
      },
      project: projectKey,
      onSelected: (filter, key) {
        if (filter != selected || (key != null && key != projectKey)) {
          unawaited(HapticFeedback.selectionClick());
        }
        quick.value = filter;
        if (key != null) project.value = key;
      },
    );
  }
}

/// Messages' quick filters.
class _QuickFilterBar extends StatelessWidget {
  const _QuickFilterBar({
    required this.hasFavorites,
    required this.selected,
    required this.projects,
    required this.project,
    required this.onSelected,
  });

  final bool hasFavorites;
  final _QuickFilter selected;

  /// Project section keys to their names, in list order.
  final Map<String, String> projects;
  final String? project;
  final void Function(_QuickFilter filter, String? project) onSelected;

  @override
  Widget build(BuildContext context) {
    final projectName = selected == _QuickFilter.project
        ? projects[project]
        : null;
    return FilterChipBar<_QuickFilter>(
      sliding: defaultTargetPlatform == TargetPlatform.iOS,
      horizontalPadding: Grid.gutter,
      // iOS paints its capsule a half step inside a taller touch target, so
      // its padding is trimmed by that step to put the painted edge where
      // Material's is.
      barVerticalPadding: defaultTargetPlatform == TargetPlatform.iOS
          ? Grid.half
          : Grid.xxs,
      selected: selected,
      items: [
        for (final filter in _QuickFilter.values.where(
          (f) => f != _QuickFilter.favorites || hasFavorites,
        ))
          if (filter != _QuickFilter.project)
            FilterChipItem(id: filter, label: filter.label)
          else if (projects.isNotEmpty)
            FilterChipItem(
              id: filter,
              label: projectName ?? filter.label,
              menuCheckedIndex: projectName == null
                  ? null
                  : projects.keys.toList().indexOf(project!),
              menu: [
                for (final entry in projects.entries)
                  (
                    label: entry.value,
                    onPressed: () => onSelected(filter, entry.key),
                  ),
              ],
            ),
      ],
      onSelected: (filter) => onSelected(filter, null),
    );
  }
}
