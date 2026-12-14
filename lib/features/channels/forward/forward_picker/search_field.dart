part of '../forward_picker.dart';

class _SearchField extends StatelessWidget {
  const _SearchField({
    required this.controller,
    required this.focus,
    required this.picked,
    required this.onChanged,
    required this.onRemove,
  });

  final TextEditingController controller;
  final FocusNode focus;
  final List<ForwardPerson> picked;
  final ValueChanged<String> onChanged;
  final ValueChanged<ForwardPerson> onRemove;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: focus.requestFocus,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: Grid.xl),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: context.colors.surface,
            border: Border.all(color: context.colors.outlineVariant),
            borderRadius: BorderRadius.circular(Radii.container),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Grid.twelve,
              vertical: Grid.xxs,
            ),
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                for (final person in picked)
                  _Chip(person: person, onRemove: () => onRemove(person)),
                SizedBox(
                  width: picked.isEmpty ? 240 : 120,
                  child: TextField(
                    key: const Key('forward-search'),
                    controller: controller,
                    focusNode: focus,
                    autocorrect: false,
                    enableSuggestions: false,
                    onChanged: onChanged,
                    decoration: InputDecoration(
                      hintText: picked.isEmpty
                          ? 'Search conversations and people'
                          : null,
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        vertical: Grid.half,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
