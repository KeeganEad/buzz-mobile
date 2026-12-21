import 'dart:async';

import 'package:buzz/shared/relay/native_media_bytes.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a finished request lets go of its cancel handle', () async {
    final pending = <String, Completer<Uint8List>>{};
    final cancelled = <String>[];
    final mediaBytes = NativeMediaBytes(
      lookup: (_) => null,
      isSaved: (_) async => false,
      load: (url, cancel) {
        // The media loader keeps the download, and its bytes, attached to
        // this handle until it completes.
        unawaited(cancel.then((_) => cancelled.add(url)));
        return (pending[url] = Completer<Uint8List>()).future;
      },
    );
    Future<Object?> request(int id, String url) =>
        mediaBytes.handle(MethodCall('mediaBytes', {'id': id, 'url': url}))!;
    const done = 'https://relay.example/media/done.png';
    const slow = 'https://relay.example/media/slow.png';
    final finished = request(1, done);
    final running = request(2, slow);
    await Future<void>.delayed(Duration.zero);
    pending[done]!.complete(Uint8List(1));
    await finished;
    mediaBytes.close();
    await Future<void>.delayed(Duration.zero);
    expect(cancelled, [slow]);
    pending[slow]!.completeError(StateError('cancelled'));
    await expectLater(running, throwsStateError);
  });

  test('a request cancelled while checking the disk never loads', () async {
    final checking = Completer<bool>();
    final loaded = <String>[];
    final mediaBytes = NativeMediaBytes(
      lookup: (_) => null,
      isSaved: (_) => checking.future,
      load: (url, _) async {
        loaded.add(url);
        return Uint8List(1);
      },
    );
    final request = mediaBytes.handle(
      const MethodCall('mediaBytes', {
        'id': 1,
        'url': 'https://relay.example/media/gone.png',
      }),
    )!;
    await mediaBytes.handle(const MethodCall('cancelMediaBytes', 1));
    checking.complete(true);
    await expectLater(request, throwsStateError);
    expect(loaded, isEmpty);
  });

  test('answers only media bytes calls', () {
    final mediaBytes = NativeMediaBytes(
      lookup: (_) => Uint8List(1),
      isSaved: (_) async => true,
      load: (_, _) => throw UnimplementedError(),
    );
    expect(mediaBytes.handle(const MethodCall('toggleReaction')), isNull);
  });
}
