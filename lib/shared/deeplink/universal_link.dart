part of 'deep_link.dart';

/// Only iOS web activities use this entry point. Keep the host attached
/// until navigation, including across cold launch and community switches.
BuzzDeepLink? parseUniversalLink(
  Uri uri, {
  required BuilderlabDistribution? distribution,
  required List<String> domains,
}) {
  if (uri.scheme != 'https' ||
      uri.host.isEmpty ||
      uri.host.startsWith('.') ||
      uri.host.contains('..') ||
      uri.userInfo.isNotEmpty ||
      uri.hasPort ||
      uri.hasFragment ||
      uri.host.endsWith('.')) {
    return null;
  }
  final allowed = switch (distribution) {
    BuilderlabDistribution.internal => domains.contains(uri.host),
    BuilderlabDistribution.public => domains.any(
      (d) => uri.host.endsWith('.$d'),
    ),
    null => false,
  };
  if (!allowed) return null;
  try {
    if (uri.path == '/open/message') {
      return parseMessageDeepLink(
        Uri(scheme: 'buzz', host: 'message', query: uri.query),
        universalHost: uri.host,
      );
    }
    if (uri.path.startsWith('/open/channel/') && !uri.hasQuery) {
      return parseChannelDeepLink(
        Uri(
          scheme: 'buzz',
          host: 'channel',
          path: uri.path.substring('/open/channel'.length),
        ),
        universalHost: uri.host,
      );
    }
  } on FormatException {
    // A malformed percent-encoded path or query cannot identify a conversation.
    return null;
  }
  return null;
}
