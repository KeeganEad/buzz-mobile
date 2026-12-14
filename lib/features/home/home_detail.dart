import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:uuid/uuid.dart';

import '../../shared/deeplink/deep_link.dart';
import 'home_navigation_agent.dart';

/// Private structured data. Only validated Buzz links are actionable.
class HomeDetail {
  HomeDetail._(this.id, this.title, this.blocks);
  final String id, title;
  final List<Map<String, dynamic>> blocks;

  Map<String, Object> toJson() => {'id': id, 'title': title, 'blocks': blocks};

  static HomeDetail? parse(String source, HomeDetail? previous) {
    if (utf8.encode(source).length > 2048) return null;
    final Object? data;
    try {
      data = jsonDecode(source);
    } on FormatException {
      return null;
    }
    if (data is! Map<String, dynamic>) return null;
    final title = data['title'], blocks = data['blocks'], id = data['id'];
    if (title is! String ||
        title.trim().isEmpty ||
        title.length > 120 ||
        blocks is! List ||
        blocks.isEmpty ||
        blocks.length > 12 ||
        (id != null && id != previous?.id)) {
      return null;
    }
    final rows = <Map<String, dynamic>>[];
    for (final block in blocks) {
      if (block is! Map<String, dynamic>) return null;
      final type = block['type'], text = block['text'], value = block['value'];
      final channel = block['channel'],
          message = block['message'],
          url = block['url'];
      if (text is! String ||
          text.trim().isEmpty ||
          text.length > 400 ||
          !const {'bar', 'stat', 'message', 'text', 'image'}.contains(type) ||
          block.keys.any(
            (k) => !const {
              'type',
              'text',
              'value',
              'channel',
              'message',
              'url',
            }.contains(k),
          )) {
        return null;
      }
      if (type == 'bar' || type == 'stat') {
        if (value is! num || !value.isFinite || value < 0) return null;
      } else if (value != null) {
        return null;
      }
      if (type == 'image') {
        final uri = url is String ? Uri.tryParse(url) : null;
        if (uri == null ||
            uri.scheme != 'https' ||
            uri.host.isEmpty ||
            uri.userInfo.isNotEmpty) {
          return null;
        }
      } else if (url != null) {
        return null;
      }
      if (channel != null &&
          (message != null ||
              channel is! String ||
              parseChannelDeepLink(
                    Uri(
                      scheme: 'buzz',
                      host: 'channel',
                      pathSegments: [channel],
                    ),
                  ) ==
                  null)) {
        return null;
      }
      if (message != null) {
        final uri = message is String ? Uri.tryParse(message) : null;
        if (uri == null || parseMessageDeepLink(uri) == null) return null;
      }
      rows.add(block);
    }
    return HomeDetail._(
      previous != null && id != null ? previous.id : const Uuid().v4(),
      title,
      rows,
    );
  }
}

/// Retained across docking the bee, scoped to this account, community and Bestie.
class HomePhoneMemory {
  bool? supportsContext;
  HomeDetail? _detail;
  DateTime? _shownAt;
  Map<String, String>? _opened;
  DateTime? _openedAt;

  bool _recent(DateTime? time) =>
      time != null &&
      clock.now().difference(time) < const Duration(minutes: 10);
  HomeDetail? get recent => _recent(_shownAt) ? _detail : null;

  void shown(HomeDetail detail) {
    _shownAt = clock.now();
    _detail = detail;
  }

  void opened(String destination, String? target, String status) {
    _openedAt = clock.now();
    _opened = {'destination': destination, 'target': ?target, 'status': status};
  }

  String snapshot({
    required String screen,
    required String underlying,
    required String? channel,
    required HomeDetail? visible,
    required String device,
  }) {
    final data = <String, Object?>{
      'device': device,
      'screen': screen,
      if (screen == 'canvas') 'underlying': underlying,
      'channel': ?channel,
      'sections': {
        for (final section in HomeDestination.sections.values)
          section.name: section.guide,
      },
      if (_recent(_openedAt)) 'lastOpen': _opened,
      if (visible != null)
        'sheet': visible
      else if (recent != null)
        'recentSheet': recent,
    };
    return jsonEncode(data);
  }
}
