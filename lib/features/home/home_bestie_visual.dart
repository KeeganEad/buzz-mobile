import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:gpt_markdown/gpt_markdown.dart';

import '../../shared/deeplink/deep_link.dart';
import '../../shared/relay/media_image.dart';
import '../../shared/theme/theme.dart';
import '../../shared/widgets/buzz_sheet_header.dart';
import '../channels/message_content/link_normalizer.dart';
import '../channels/message_media.dart';

import 'home_detail.dart';

typedef _ChartRow = ({String label, num value});

class HomeBestieReply {
  final HomeDetail? detail;
  HomeBestieReply.sheet(HomeDetail sheet) : detail = sheet, tags = const [] {
    chart = null;
    display = '';
    spoken = '';
  }
  HomeBestieReply(String content, this.tags) : detail = null {
    final block = RegExp(
      r'^\s*```buzz-chart[ \t]*\r?\n([\s\S]*?)\r?\n```[ \t]*$',
      multiLine: true,
    ).firstMatch(content);
    chart = _readChart(block?.group(1));
    final text = block == null
        ? content
        : content.replaceRange(block.start, block.end, '').trim();
    final images = parseImetaTags(tags).values.where(
      (entry) =>
          Uri.tryParse(entry.url)?.scheme == 'https' &&
          classifyMediaUrl(entry.url, imeta: entry) == MessageMediaKind.image,
    );
    display = [
      if (text.isNotEmpty) text,
      if (block != null && chart == null) 'The chart data was incomplete.',
      for (final image in images)
        if (!text.contains('](${image.url})')) '![Chart image](${image.url})',
    ].join('\n\n');
    final spokenText = text
        .split(RegExp(r'\r?\n\s*\r?\n'))
        .first
        .replaceFirst(RegExp(r'```[\s\S]*'), '')
        .replaceAll(RegExp(r'!\[[^\]]*\]\([^)]*\)'), '')
        .replaceAllMapped(
          RegExp(r'\[([^\]]+)\]\((?:https?|buzz)://[^)]*\)'),
          (match) => match[1]!,
        )
        .replaceAll(RegExp(r'(?:https?|buzz)://\S+|[`*_#]'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final sentence = spokenText.split(RegExp(r'(?<=[.!?])\s+')).first;
    final words = sentence.split(' ');
    final takeaway = words.take(18).join(' ');
    final characters = takeaway.characters;
    spoken = characters.isEmpty
        ? (hasVisual
              ? 'I’ve opened the visual.'
              : 'Your Bestie replied in Buzz.')
        : characters.length > 160
        ? '${characters.take(159)}…'
        : words.length > 18
        ? '$takeaway…'
        : takeaway;
  }

  final List<List<String>> tags;
  late final String display;
  late final String spoken;
  late final ({String title, List<_ChartRow> rows})? chart;

  /// Two citations inside one thread identify one conversation. Keep the
  /// first cited message as its scroll target.
  List<({String destination, String target})> get conversationLinks {
    final links = <(String, String?), ({String destination, String target})>{};
    final normalized = normalizeBareLinks(display);
    mapMarkdownProse(normalized, (prose) {
      for (final match in RegExp(
        r'(?<!!)\[[^\]\n]*\]\((buzz://[^\s)]+)\)',
      ).allMatches(prose)) {
        final uri = Uri.tryParse(match[1]!.replaceAll('&amp;', '&'));
        if (uri == null) continue;
        final message = parseMessageDeepLink(uri);
        final channel = parseChannelDeepLink(uri);
        if (message != null) {
          links.putIfAbsent((
            message.channelId,
            message.threadRootId ?? message.messageId,
          ), () => (destination: 'message', target: uri.toString()));
        } else if (channel != null) {
          links.putIfAbsent((
            channel.channelId,
            null,
          ), () => (destination: 'channel', target: channel.channelId));
        }
      }
      return prose;
    });
    return links.values.toList();
  }

  bool get hasVisual =>
      chart != null ||
      RegExp(r'!\[[^\]]*\]\(|^```', multiLine: true).hasMatch(display);

  static ({String title, List<_ChartRow> rows})? _readChart(String? source) {
    if (source == null || source.length > 6000) return null;
    final Object? data;
    try {
      data = jsonDecode(source);
    } on FormatException {
      return null;
    }
    if (data case {'title': final String title, 'rows': final List items}
        when title.trim().isNotEmpty &&
            title.length <= 160 &&
            items.isNotEmpty &&
            items.length <= 12) {
      final rows = <_ChartRow>[];
      for (final item in items) {
        if (item case {'label': final String label, 'value': final num value}
            when label.trim().isNotEmpty &&
                label.length <= 120 &&
                value.isFinite &&
                value >= 0) {
          rows.add((label: label, value: value));
        } else {
          return null;
        }
      }
      return (title: title, rows: rows);
    }
    return null;
  }
}

class HomeBestieVisual extends StatelessWidget {
  const HomeBestieVisual({
    required this.reply,
    required this.onClose,
    required this.onOpen,
    super.key,
  });

  final HomeBestieReply reply;
  final VoidCallback onClose;
  final void Function(String destination, String target) onOpen;

  @override
  Widget build(BuildContext context) {
    final detail = reply.detail;
    final chart = reply.chart;
    final media = parseImetaTags(reply.tags);
    final largest =
        chart?.rows.fold<num>(
          0,
          (high, row) => row.value > high ? row.value : high,
        ) ??
        0;
    return SafeArea(
      child: Column(
        children: [
          BuzzSheetHeader(
            title: detail?.title ?? chart?.title ?? 'Bestie visual',
            onClose: onClose,
          ),
          Expanded(
            child: ListView(
              key: ValueKey(detail?.id),
              padding: const EdgeInsets.fromLTRB(
                Grid.gutter,
                Grid.gutter,
                Grid.gutter,
                Grid.xxl + Grid.sm,
              ),
              children: [
                if (detail != null) ..._detailRows(context, detail, onOpen),
                if (reply.display.isNotEmpty)
                  GptMarkdown(
                    normalizeBareLinks(reply.display),
                    imageBuilder: (context, url, _, _) {
                      final uri = Uri.tryParse(url);
                      if (uri?.scheme != 'https' ||
                          uri?.host.isEmpty != false) {
                        return const Text('Couldn’t open the image.');
                      }
                      return MediaImage(
                        url: url,
                        width: double.infinity,
                        fit: BoxFit.contain,
                        semanticLabel: media[url]?.alt ?? 'Bestie image',
                        errorBuilder: (_, _, _) =>
                            const Text('Couldn’t load the image.'),
                      );
                    },
                    codeBuilder: (context, _, code, _) => SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Text(
                        code,
                        style: context.textTheme.bodyMedium?.copyWith(
                          fontFamily: 'monospace',
                        ),
                      ),
                    ),
                  ),
                for (final row in chart?.rows ?? const <_ChartRow>[])
                  Padding(
                    padding: const EdgeInsets.only(top: Grid.sm),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${row.label} · ${row.value}',
                          style: context.textTheme.titleSmall,
                        ),
                        const SizedBox(height: Grid.xxs),
                        ExcludeSemantics(
                          child: LinearProgressIndicator(
                            value: largest == 0 ? 0 : row.value / largest,
                            minHeight: Grid.xxs,
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

Iterable<Widget> _detailRows(
  BuildContext context,
  HomeDetail detail,
  void Function(String, String) onOpen,
) sync* {
  final max = detail.blocks.where((b) => b['type'] == 'bar').fold<num>(0, (
    high,
    b,
  ) {
    final value = b['value'] as num;
    return value > high ? value : high;
  });
  for (final row in detail.blocks) {
    final type = row['type'], text = row['text'] as String;
    final value = row['value'] as num?;
    final message = row['message'] as String?,
        channel = row['channel'] as String?;
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (type == 'image')
          MediaImage(
            url: row['url'] as String,
            semanticLabel: text,
            width: double.infinity,
            fit: BoxFit.contain,
            errorBuilder: (_, _, _) => Text('Couldn’t load $text.'),
          )
        else
          Text(
            value == null ? text : '$text · $value',
            style: switch (type) {
              'stat' => context.textTheme.titleLarge,
              'bar' => context.textTheme.titleSmall,
              'message' => context.textTheme.bodyMedium,
              _ => context.textTheme.bodyLarge,
            },
          ),
        if (type == 'bar') ...[
          const SizedBox(height: Grid.xxs),
          ExcludeSemantics(
            child: LinearProgressIndicator(
              value: max == 0 ? 0 : value! / max,
              minHeight: Grid.xxs,
            ),
          ),
        ],
      ],
    );
    yield Padding(
      padding: const EdgeInsets.only(bottom: Grid.sm),
      child: message == null && channel == null && type != 'bar'
          ? body
          : ListTile(
              contentPadding: EdgeInsets.zero,
              title: body,
              onTap: message != null
                  ? () => onOpen('message', message)
                  : channel != null
                  ? () => onOpen('channel', channel)
                  : null,
            ),
    );
  }
}
