part of '../channels_page.dart';

enum _QuickFilter {
  all('All'),
  unreads('Unreads'),
  favorites('Favorites'),
  project('Project');

  const _QuickFilter(this.label);
  final String label;
}

/// Messages' quick filters.
class _QuickFilterBar extends StatelessWidget {
  const _QuickFilterBar({
    required this.selected,
    required this.projects,
    required this.project,
    required this.onSelected,
  });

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
      useNativeGlass: true,
      horizontalPadding: Grid.gutter,
      // iOS paints its capsule a half step inside a taller touch target, so
      // its padding is trimmed by that step to put the painted edge where
      // Material's is.
      barVerticalPadding: defaultTargetPlatform == TargetPlatform.iOS
          ? Grid.half
          : Grid.xxs,
      selected: selected,
      items: [
        for (final filter in _QuickFilter.values)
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
