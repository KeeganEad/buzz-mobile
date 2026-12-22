part of '../user_profile_sheet.dart';

class _ThoughtBubble extends StatelessWidget {
  const _ThoughtBubble({
    required this.newMentions,
    required this.text,
    required this.color,
    required this.tags,
  });
  final Color color;
  final List<List<String>> tags;
  final List<String> Function(Set<String>) newMentions;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.center,
        children: [
          DecoratedBox(
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(26),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x18000000),
                  blurRadius: 8,
                  offset: Offset(0, 2),
                ),
              ],
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              child: _StatusTicker(
                newMentions: newMentions,
                text: text,
                tags: tags,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
