import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:buzz/shared/http/app_http_client.dart';

import '../relay/nip11_document.dart';
import '../relay/relay.dart';

final verifiedProfileHttpClientProvider = Provider<http.Client>((ref) {
  final client = newAppHttpClient();
  ref.onDispose(client.close);
  return client;
});

final verifiedProfileDiscoveryFetchProvider =
    Provider<Future<Object?> Function()>((ref) {
      final client = ref.watch(verifiedProfileHttpClientProvider);
      final uri = Uri.parse(
        ref.watch(relayConfigProvider.select((config) => config.baseUrl)),
      );
      // One request at a time per relay: a caller that asks while one is
      // pending (settings during profile discovery) shares it.
      Future<Object?>? pending;
      return () => pending ??= fetchNip11Document(
        client,
        uri,
      ).whenComplete(() => pending = null);
    });
