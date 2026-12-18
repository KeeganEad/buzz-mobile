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
      // One request at a time per relay connection: a caller that asks while
      // one is pending (settings during profile discovery) shares it. A
      // reconnect starts fresh rather than waiting on the old connection's.
      Future<Object?>? pending;
      ref.listen(relaySessionProvider.select((session) => session.status), (
        _,
        status,
      ) {
        if (status != SessionStatus.connected) pending = null;
      });
      return () {
        final shared = pending;
        if (shared != null) return shared;
        late final Future<Object?> request;
        request = fetchNip11Document(client, uri).whenComplete(() {
          if (identical(pending, request)) pending = null;
        });
        return pending = request;
      };
    });
