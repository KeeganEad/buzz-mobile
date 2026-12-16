import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;
import 'package:image/image.dart' as image;
import 'package:image_picker/image_picker.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:buzz/shared/relay/media_auth.dart';
import 'package:buzz/shared/relay/media_upload.dart';

final _pngBytes = Uint8List.fromList([
  0x89,
  0x50,
  0x4e,
  0x47,
  0x0d,
  0x0a,
  0x1a,
  0x0a,
  0x00,
  0x00,
  0x00,
  0x0d,
  0x49,
  0x48,
  0x44,
  0x52,
]);

final _jpegBytes = Uint8List.fromList([
  0xff,
  0xd8,
  0xff,
  0xdb,
  0x00,
  0x43,
  0x00,
  0x01,
]);

final _heicBytes = Uint8List.fromList([
  0x00,
  0x00,
  0x00,
  0x18,
  0x66,
  0x74,
  0x79,
  0x70,
  0x68,
  0x65,
  0x69,
  0x63,
  0x00,
  0x00,
  0x00,
  0x00,
  0x6d,
  0x69,
  0x66,
  0x31,
  0x68,
  0x65,
  0x69,
  0x63,
]);

class _NamedXFile extends XFile {
  final String _name;

  _NamedXFile(super.bytes, this._name) : super.fromData();

  @override
  String get name => _name;
}

final _gifBytes = Uint8List.fromList([
  ...ascii.encode('GIF89a'),
  0x02,
  0x00,
  0x02,
  0x00,
  0x80,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0xff,
  0xff,
  0xff,
  0x21,
  0xfe,
  0x05,
  ...ascii.encode('hello'),
  0x00,
  0x21,
  0xff,
  0x0b,
  ...ascii.encode('NETSCAPE2.0'),
  0x03,
  0x01,
  0x00,
  0x00,
  0x00,
  0x21,
  0xf9,
  0x04,
  0x00,
  0x0a,
  0x00,
  0x00,
  0x00,
  0x2c,
  0x00,
  0x00,
  0x00,
  0x00,
  0x02,
  0x00,
  0x02,
  0x00,
  0x00,
  0x02,
  0x02,
  0x44,
  0x01,
  0x00,
  0x3b,
]);

final _apngBytes = Uint8List.fromList([
  0x89,
  0x50,
  0x4e,
  0x47,
  0x0d,
  0x0a,
  0x1a,
  0x0a,
  ..._testPngChunk('acTL', [0, 0, 0, 2, 0, 0, 0, 0]),
  ..._testPngChunk('IEND', const []),
]);

List<int> _testPngChunk(String type, List<int> payload) {
  return [
    payload.length >> 24 & 0xff,
    payload.length >> 16 & 0xff,
    payload.length >> 8 & 0xff,
    payload.length & 0xff,
    ...ascii.encode(type),
    ...payload,
    0,
    0,
    0,
    0,
  ];
}

final _staticPngWithActlPayloadBytes = Uint8List.fromList([
  0x89,
  0x50,
  0x4e,
  0x47,
  0x0d,
  0x0a,
  0x1a,
  0x0a,
  0x00,
  0x00,
  0x00,
  0x04,
  0x49,
  0x44,
  0x41,
  0x54,
  0x61,
  0x63,
  0x54,
  0x4c,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x49,
  0x45,
  0x4e,
  0x44,
  0x00,
  0x00,
  0x00,
  0x00,
]);

final _animatedWebpBytes = Uint8List.fromList([
  0x52,
  0x49,
  0x46,
  0x46,
  0x16,
  0x00,
  0x00,
  0x00,
  0x57,
  0x45,
  0x42,
  0x50,
  0x56,
  0x50,
  0x38,
  0x58,
  0x0a,
  0x00,
  0x00,
  0x00,
  0x02,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
]);

const _mediaUploadPlatformChannel = MethodChannel('buzz/media_upload');

void _setMockMediaUploadPlatformHandler(
  Future<Object?> Function(MethodCall call)? handler,
) {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(_mediaUploadPlatformChannel, handler);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    _setMockMediaUploadPlatformHandler((call) async {
      switch (call.method) {
        case 'sanitizeImageForUpload':
          final arguments = call.arguments as Map<Object?, Object?>;
          return arguments['bytes'] as Uint8List;
        case 'transcodeImageToJpeg':
          return _jpegBytes;
        default:
          return null;
      }
    });
  });

  tearDownAll(() {
    _setMockMediaUploadPlatformHandler(null);
  });

  group('MediaGetAuthService', () {
    test('signs relay media get requests with a server-scoped token', () {
      final keychain = nostr.Keys.generate();
      final service = MediaGetAuthService(
        baseUrl: 'https://Relay.Example:443',
        nsec: keychain.nsec,
        now: () => DateTime.fromMillisecondsSinceEpoch(1700000000000),
      );

      final headers = service.headersFor(
        'https://relay.example:443/media/${'a' * 64}.jpg',
      );

      final authHeader = headers['Authorization'];
      expect(authHeader, startsWith('Nostr '));
      final encoded = authHeader!.substring('Nostr '.length);
      final decoded = utf8.decode(
        base64Url.decode(base64Url.normalize(encoded)),
      );
      final authEvent = jsonDecode(decoded) as Map<String, dynamic>;
      expect(authEvent['kind'], 24242);
      expect(authEvent['pubkey'], keychain.public);
      expect(authEvent['content'], 'Get buzz-media');
      expect(authEvent['tags'], contains(equals(['t', 'get'])));
      expect(authEvent['tags'], contains(equals(['server', 'relay.example'])));
      expect(authEvent['tags'], contains(equals(['expiration', '1700000060'])));
    });

    test('does not sign non-relay or non-media URLs', () {
      final service = MediaGetAuthService(
        baseUrl: 'https://relay.example',
        nsec: nostr.Keys.generate().nsec,
      );

      expect(
        service.headersFor('https://evil.example/media/${'a' * 64}.jpg'),
        isEmpty,
      );
      expect(service.headersFor('https://relay.example/avatar.png'), isEmpty);
    });

    test('normalizes default ports and rejects path-prefix lookalikes', () {
      final service = MediaGetAuthService(
        baseUrl: 'https://Relay.Example:443',
        nsec: nostr.Keys.generate().nsec,
      );

      expect(
        service.headersFor('https://relay.example/media/${'a' * 64}.jpg'),
        isNotEmpty,
      );
      expect(
        service.headersFor('https://relay.example/media-evil/${'a' * 64}.jpg'),
        isEmpty,
      );
      expect(
        service.headersFor('ftp://relay.example/media/${'a' * 64}.jpg'),
        isEmpty,
      );
    });

    test('does not sign without a key', () {
      final service = MediaGetAuthService(
        baseUrl: 'https://relay.example',
        nsec: null,
      );

      expect(
        service.headersFor('https://relay.example/media/${'a' * 64}.jpg'),
        isEmpty,
      );
    });

    test('does not throw or sign when the stored key is invalid', () {
      final service = MediaGetAuthService(
        baseUrl: 'https://relay.example',
        nsec: 'not-an-nsec',
      );

      expect(
        service.headersFor('https://relay.example/media/${'a' * 64}.jpg'),
        isEmpty,
      );
    });
  });

  group('MediaUploadService', () {
    test('signs Blossom auth and uploads gallery image bytes', () async {
      final keychain = nostr.Keys.generate();
      final nsec = keychain.nsec;

      http.Request? capturedRequest;
      final client = http_testing.MockClient((request) async {
        capturedRequest = request;
        return http.Response(
          jsonEncode({
            'url': 'https://relay.example/media/test.png',
            'sha256':
                '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
            'size': 16,
            'type': 'image/png',
            'uploaded': 1,
            'thumb': 'https://relay.example/media/test.thumb.jpg',
          }),
          200,
        );
      });

      final service = MediaUploadService(
        baseUrl: 'https://relay.example:8443',
        nsec: nsec,
        httpClient: client,
        pickGalleryVideo: () async => null,
        pickGalleryImage: () async =>
            XFile.fromData(_pngBytes, name: 'tiny.png'),
        now: () => DateTime.fromMillisecondsSinceEpoch(1_700_000_000_000),
      );

      final descriptor = await service.pickAndUploadImage();

      expect(descriptor, isNotNull);
      expect(descriptor!.type, 'image/png');
      expect(capturedRequest, isNotNull);
      expect(
        capturedRequest!.url.toString(),
        'https://relay.example:8443/upload',
      );
      expect(capturedRequest!.headers['Content-Type'], 'image/png');
      expect(capturedRequest!.headers['X-SHA-256'], isNotEmpty);
      expect(capturedRequest!.bodyBytes, _pngBytes);

      final authHeader = capturedRequest!.headers['Authorization'];
      expect(authHeader, isNotNull);
      expect(authHeader, startsWith('Nostr '));
      final encoded = authHeader!.substring('Nostr '.length);
      final decoded = utf8.decode(
        base64Url.decode(base64Url.normalize(encoded)),
      );
      final authEvent = jsonDecode(decoded) as Map<String, dynamic>;
      final tags = (authEvent['tags'] as List<dynamic>)
          .map((tag) => (tag as List<dynamic>).cast<String>())
          .toList();

      expect(authEvent['kind'], 24242);
      expect(authEvent['pubkey'], keychain.public);
      expect(tags, anyElement(equals(<String>['t', 'upload'])));
      expect(
        tags,
        anyElement(
          equals(<String>['x', capturedRequest!.headers['X-SHA-256']!]),
        ),
      );
      expect(tags, anyElement(equals(<String>['expiration', '1700000060'])));
      expect(
        tags,
        anyElement(equals(<String>['server', 'relay.example:8443'])),
      );
      expect(tags.where((tag) => tag.first == 'usage'), isEmpty);
    });

    test(
      'signs the attachment hint only for images a dense phone reads at medium',
      () async {
        final signedUsage = <String, List<List<String>>>{};
        final client = http_testing.MockClient((request) async {
          signedUsage[request.headers['X-SHA-256']!] = _uploadAuthTags(
            request,
          ).where((tag) => tag.first == 'usage').toList();
          return http.Response(
            jsonEncode({
              'url': 'https://relay.example/media/test.png',
              'sha256': request.headers['X-SHA-256'],
              'size': request.bodyBytes.length,
              'type': 'image/png',
              'uploaded': 1,
            }),
            200,
          );
        });
        final service = MediaUploadService(
          baseUrl: 'https://relay.example',
          nsec: nostr.Keys.generate().nsec,
          httpClient: client,
          pickGalleryVideo: () async => null,
          pickGalleryImage: () async => null,
          sanitizeImageBytes: (bytes, _) async => bytes,
        );
        const attachment = [
          ['usage', 'attachment'],
        ];

        Future<List<List<String>>> usageFor(int width, int height) async {
          final png = image.encodePng(
            image.Image(width: width, height: height),
          );
          final descriptor = await service.uploadImage(
            XFile.fromData(png, name: 'image.png'),
            usage: MediaUploadUsage.attachment,
          );
          return signedUsage[descriptor.sha256]!;
        }

        // A 210 lp card at 4x reads anything narrower than 840 / 1280 (about
        // 2:3) from `.large`, so a `.medium` prebuilt at upload goes unread.
        expect(await usageFor(41, 64), isEmpty);
        expect(await usageFor(42, 64), attachment);
        expect(await usageFor(90, 160), isEmpty);
        expect(await usageFor(46, 100), isEmpty);
        expect(await usageFor(75, 100), attachment);

        // A file-picked image is sent as application/octet-stream, and only
        // its header is read for the size.
        final random = math.Random(304);
        final noise = image.Image(width: 300, height: 500);
        for (final pixel in noise) {
          pixel
            ..r = random.nextInt(256)
            ..g = random.nextInt(256)
            ..b = random.nextInt(256);
        }
        final tallFile = image.encodePng(noise);
        expect(tallFile.length, greaterThan(64 * 1024));
        final file = await service.uploadFile(
          XFile.fromData(tallFile, name: 'tall.png'),
          usage: MediaUploadUsage.attachment,
        );
        expect(signedUsage[file.sha256], isEmpty);

        // An unreadable header keeps the hint and still uploads.
        final unreadable = Uint8List.fromList([
          ..._pngBytes.take(8),
          ...List.filled(64, 0x5a),
        ]);
        final upload = await service.uploadBytes(
          unreadable,
          mimeType: 'image/png',
          usage: MediaUploadUsage.attachment,
        );
        expect(signedUsage[upload.sha256], attachment);
      },
    );

    test(
      'retries the legacy upload route when the standard route is absent',
      () async {
        final requests = <http.Request>[];
        final client = http_testing.MockClient((request) async {
          requests.add(request);
          if (request.url.path == '/upload') {
            return http.Response('not found', HttpStatus.notFound);
          }
          return http.Response(
            jsonEncode({
              'url': 'https://relay.example/media/test.png',
              'sha256': request.headers['X-SHA-256'],
              'size': _pngBytes.length,
              'type': 'image/png',
              'uploaded': 1,
            }),
            200,
          );
        });
        final service = MediaUploadService(
          baseUrl: 'https://relay.example',
          nsec: nostr.Keys.generate().nsec,
          httpClient: client,
          pickGalleryVideo: () async => null,
          pickGalleryImage: () async => null,
        );

        await service.uploadBytes(_pngBytes, mimeType: 'image/png');

        expect(requests.map((request) => request.url.path), [
          '/upload',
          '/media/upload',
        ]);
        expect(requests[1].bodyBytes, requests[0].bodyBytes);
        expect(requests[0].headers['Authorization'], startsWith('Nostr '));
        expect(requests[1].headers['Authorization'], startsWith('Nostr '));
        expect(
          requests[1].headers['X-SHA-256'],
          requests[0].headers['X-SHA-256'],
        );
      },
    );

    for (final statusCode in [
      HttpStatus.unsupportedMediaType,
      HttpStatus.unprocessableEntity,
    ]) {
      test(
        'maps $statusCode media policy responses to friendly copy',
        () async {
          final service = MediaUploadService(
            baseUrl: 'https://relay.example',
            nsec: nostr.Keys.generate().nsec,
            httpClient: http_testing.MockClient(
              (request) async => http.Response(
                '{"error":"media contains metadata"}',
                statusCode,
              ),
            ),
            pickGalleryVideo: () async => null,
            pickGalleryImage: () async => null,
          );

          await expectLater(
            service.uploadBytes(_pngBytes, mimeType: 'image/png'),
            throwsA(
              isA<MediaPolicyUploadException>().having(
                (error) => error.toString(),
                'message',
                "We couldn't prepare this image for upload.",
              ),
            ),
          );
        },
      );
    }

    test('preserves video policy response details', () async {
      final service = MediaUploadService(
        baseUrl: 'https://relay.example',
        nsec: nostr.Keys.generate().nsec,
        httpClient: http_testing.MockClient(
          (request) async => http.Response(
            '{"error":"unsupported video codec"}',
            HttpStatus.unprocessableEntity,
          ),
        ),
        pickGalleryVideo: () async => null,
        pickGalleryImage: () async => null,
      );

      await expectLater(
        service.uploadBytes(Uint8List(0), mimeType: 'video/mp4'),
        throwsA(
          isA<Exception>()
              .having(
                (error) => error,
                'type',
                isNot(isA<MediaPolicyUploadException>()),
              )
              .having(
                (error) => error.toString(),
                'message',
                contains('unsupported video codec'),
              ),
        ),
      );
    });

    test(
      'checks clipboard image availability through the platform channel',
      () async {
        final invokedMethods = <String>[];
        _setMockMediaUploadPlatformHandler((call) async {
          invokedMethods.add(call.method);
          if (call.method == 'clipboardHasImage') return true;
          return null;
        });
        addTearDown(() {
          _setMockMediaUploadPlatformHandler((call) async {
            switch (call.method) {
              case 'sanitizeImageForUpload':
                final arguments = call.arguments as Map<Object?, Object?>;
                return arguments['bytes'] as Uint8List;
              case 'transcodeImageToJpeg':
                return _jpegBytes;
              default:
                return null;
            }
          });
        });
        final service = MediaUploadService(
          baseUrl: 'https://relay.example',
          nsec: null,
          pickGalleryVideo: () async => null,
          pickGalleryImage: () async => null,
        );

        expect(await service.clipboardHasImage(), isTrue);
        expect(invokedMethods, ['clipboardHasImage']);
      },
    );

    test('reads clipboard image through the platform channel', () async {
      final invokedMethods = <String>[];
      _setMockMediaUploadPlatformHandler((call) async {
        invokedMethods.add(call.method);
        if (call.method == 'readClipboardImage') return _pngBytes;
        if (call.method == 'sanitizeImageForUpload') {
          final arguments = call.arguments as Map<Object?, Object?>;
          return arguments['bytes'] as Uint8List;
        }
        return null;
      });
      addTearDown(() {
        _setMockMediaUploadPlatformHandler((call) async {
          switch (call.method) {
            case 'sanitizeImageForUpload':
              final arguments = call.arguments as Map<Object?, Object?>;
              return arguments['bytes'] as Uint8List;
            case 'transcodeImageToJpeg':
              return _jpegBytes;
            default:
              return null;
          }
        });
      });
      final service = MediaUploadService(
        baseUrl: 'https://relay.example',
        nsec: nostr.Keys.generate().nsec,
        httpClient: http_testing.MockClient(
          (request) async => http.Response(
            jsonEncode({
              'url': 'https://relay.example/media/clipboard.png',
              'sha256':
                  '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
              'size': 16,
              'type': 'image/png',
              'uploaded': 1,
            }),
            200,
          ),
        ),
        pickGalleryVideo: () async => null,
        pickGalleryImage: () async => null,
      );

      final descriptor = await service.readAndUploadClipboardImage();

      expect(invokedMethods.first, 'readClipboardImage');
      expect(descriptor.type, 'image/png');
    });

    test('sanitizes and uploads GIF clipboard bytes', () async {
      http.Request? capturedRequest;
      final service = MediaUploadService(
        baseUrl: 'https://relay.example',
        nsec: nostr.Keys.generate().nsec,
        httpClient: http_testing.MockClient((request) async {
          capturedRequest = request;
          return http.Response(
            jsonEncode({
              'url': 'https://relay.example/media/clipboard.gif',
              'sha256':
                  '3333333333333333333333333333333333333333333333333333333333333333',
              'size': request.bodyBytes.length,
              'type': 'image/gif',
              'uploaded': 1,
            }),
            200,
          );
        }),
        pickGalleryVideo: () async => null,
        pickGalleryImage: () async => null,
        readClipboardImage: () async => _gifBytes,
      );

      final descriptor = await service.readAndUploadClipboardImage();

      expect(descriptor.type, 'image/gif');
      expect(capturedRequest, isNotNull);
      expect(capturedRequest!.headers['Content-Type'], 'image/gif');
      expect(
        ascii.decode(capturedRequest!.bodyBytes, allowInvalid: true),
        isNot(contains('hello')),
      );
    });

    test('rejects empty clipboard image bytes', () async {
      final service = MediaUploadService(
        baseUrl: 'https://relay.example',
        nsec: null,
        pickGalleryVideo: () async => null,
        pickGalleryImage: () async => null,
        readClipboardImage: () async => Uint8List(0),
      );

      expect(
        service.readAndUploadClipboardImage,
        throwsA(
          isA<Exception>().having(
            (error) => error.toString(),
            'message',
            contains('Unable to read pasted image'),
          ),
        ),
      );
    });

    test('returns null when the gallery picker is cancelled', () async {
      final service = MediaUploadService(
        baseUrl: 'https://relay.example',
        nsec: null,
        pickGalleryVideo: () async => null,
        pickGalleryImage: () async => null,
      );

      final result = await service.pickAndUploadImage();
      expect(result, isNull);
    });

    test('uses a bracketed IPv6 server tag in Blossom auth', () async {
      final keychain = nostr.Keys.generate();
      final nsec = keychain.nsec;

      http.Request? capturedRequest;
      final client = http_testing.MockClient((request) async {
        capturedRequest = request;
        return http.Response(
          jsonEncode({
            'url': 'http://[::1]:3000/media/test.png',
            'sha256':
                '2222222222222222222222222222222222222222222222222222222222222222',
            'size': 16,
            'type': 'image/png',
            'uploaded': 1,
          }),
          200,
        );
      });

      final service = MediaUploadService(
        baseUrl: 'http://[::1]:3000',
        nsec: nsec,
        httpClient: client,
        pickGalleryVideo: () async => null,
        pickGalleryImage: () async =>
            XFile.fromData(_pngBytes, name: 'tiny.png'),
      );

      await service.pickAndUploadImage();

      expect(capturedRequest, isNotNull);
      final authHeader = capturedRequest!.headers['Authorization'];
      expect(authHeader, isNotNull);
      final encoded = authHeader!.substring('Nostr '.length);
      final decoded = utf8.decode(
        base64Url.decode(base64Url.normalize(encoded)),
      );
      final authEvent = jsonDecode(decoded) as Map<String, dynamic>;
      final tags = (authEvent['tags'] as List<dynamic>)
          .map((tag) => (tag as List<dynamic>).cast<String>())
          .toList();

      expect(tags, anyElement(equals(<String>['server', '[::1]:3000'])));
    });

    test('transcodes HEIC gallery files on iOS before upload', () async {
      final keychain = nostr.Keys.generate();
      final nsec = keychain.nsec;
      final previousPlatform = debugDefaultTargetPlatformOverride;
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() {
        debugDefaultTargetPlatformOverride = previousPlatform;
      });

      Uint8List? transcodedInput;
      http.Request? capturedRequest;
      final client = http_testing.MockClient((request) async {
        capturedRequest = request;
        return http.Response(
          jsonEncode({
            'url': 'https://relay.example/media/test.jpg',
            'sha256':
                'fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210',
            'size': _jpegBytes.length,
            'type': 'image/jpeg',
            'uploaded': 1,
          }),
          200,
        );
      });

      final service = MediaUploadService(
        baseUrl: 'https://relay.example',
        nsec: nsec,
        httpClient: client,
        pickGalleryVideo: () async => null,
        pickGalleryImage: () async =>
            XFile.fromData(_heicBytes, name: 'photo.heic'),
        transcodeImageToJpeg: (bytes) async {
          transcodedInput = bytes;
          return _jpegBytes;
        },
      );

      final descriptor = await service.pickAndUploadImage();

      expect(descriptor, isNotNull);
      expect(descriptor!.type, 'image/jpeg');
      expect(transcodedInput, _heicBytes);
      expect(capturedRequest, isNotNull);
      expect(capturedRequest!.headers['Content-Type'], 'image/jpeg');
      expect(capturedRequest!.bodyBytes, _jpegBytes);
    });

    test('sanitizes iOS JPEG gallery files before upload', () async {
      final keychain = nostr.Keys.generate();
      final nsec = keychain.nsec;
      final previousPlatform = debugDefaultTargetPlatformOverride;
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() {
        debugDefaultTargetPlatformOverride = previousPlatform;
      });

      Uint8List? sanitizedInput;
      String? sanitizedMimeType;
      http.Request? capturedRequest;
      final client = http_testing.MockClient((request) async {
        capturedRequest = request;
        return http.Response(
          jsonEncode({
            'url': 'https://relay.example/media/test.jpg',
            'sha256':
                'abcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcd',
            'size': _jpegBytes.length,
            'type': 'image/jpeg',
            'uploaded': 1,
          }),
          200,
        );
      });

      final service = MediaUploadService(
        baseUrl: 'https://relay.example',
        nsec: nsec,
        httpClient: client,
        pickGalleryVideo: () async => null,
        pickGalleryImage: () async =>
            XFile.fromData(_jpegBytes, name: 'photo.jpg'),
        sanitizeImageBytes: (bytes, mimeType) async {
          sanitizedInput = bytes;
          sanitizedMimeType = mimeType;
          return _jpegBytes;
        },
      );

      final descriptor = await service.pickAndUploadImage();

      expect(descriptor, isNotNull);
      expect(descriptor!.type, 'image/jpeg');
      expect(sanitizedInput, _jpegBytes);
      expect(sanitizedMimeType, 'image/jpeg');
      expect(capturedRequest, isNotNull);
      expect(capturedRequest!.headers['Content-Type'], 'image/jpeg');
      expect(capturedRequest!.bodyBytes, _jpegBytes);
    });

    test('transcodes HEIC gallery files on Android before upload', () async {
      final keychain = nostr.Keys.generate();
      final nsec = keychain.nsec;
      final previousPlatform = debugDefaultTargetPlatformOverride;
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() {
        debugDefaultTargetPlatformOverride = previousPlatform;
      });

      Uint8List? transcodedInput;
      http.Request? capturedRequest;
      final client = http_testing.MockClient((request) async {
        capturedRequest = request;
        return http.Response(
          jsonEncode({
            'url': 'https://relay.example/media/test.jpg',
            'sha256':
                '1234512345123451234512345123451234512345123451234512345123451234',
            'size': _jpegBytes.length,
            'type': 'image/jpeg',
            'uploaded': 1,
          }),
          200,
        );
      });

      final service = MediaUploadService(
        baseUrl: 'https://relay.example',
        nsec: nsec,
        httpClient: client,
        pickGalleryVideo: () async => null,
        pickGalleryImage: () async =>
            XFile.fromData(_heicBytes, name: 'photo.heic'),
        transcodeImageToJpeg: (bytes) async {
          transcodedInput = bytes;
          return _jpegBytes;
        },
      );

      final descriptor = await service.pickAndUploadImage();

      expect(descriptor, isNotNull);
      expect(descriptor!.type, 'image/jpeg');
      expect(transcodedInput, _heicBytes);
      expect(capturedRequest, isNotNull);
      expect(capturedRequest!.headers['Content-Type'], 'image/jpeg');
      expect(capturedRequest!.bodyBytes, _jpegBytes);
    });

    test('sanitizes Android JPEG gallery files before upload', () async {
      final keychain = nostr.Keys.generate();
      final nsec = keychain.nsec;
      final previousPlatform = debugDefaultTargetPlatformOverride;
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() {
        debugDefaultTargetPlatformOverride = previousPlatform;
      });

      Uint8List? sanitizedInput;
      String? sanitizedMimeType;
      http.Request? capturedRequest;
      final client = http_testing.MockClient((request) async {
        capturedRequest = request;
        return http.Response(
          jsonEncode({
            'url': 'https://relay.example/media/test.jpg',
            'sha256':
                'abcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcd',
            'size': _jpegBytes.length,
            'type': 'image/jpeg',
            'uploaded': 1,
          }),
          200,
        );
      });

      final service = MediaUploadService(
        baseUrl: 'https://relay.example',
        nsec: nsec,
        httpClient: client,
        pickGalleryVideo: () async => null,
        pickGalleryImage: () async =>
            XFile.fromData(_jpegBytes, name: 'photo.jpg'),
        sanitizeImageBytes: (bytes, mimeType) async {
          sanitizedInput = bytes;
          sanitizedMimeType = mimeType;
          return _jpegBytes;
        },
      );

      final descriptor = await service.pickAndUploadImage();

      expect(descriptor, isNotNull);
      expect(descriptor!.type, 'image/jpeg');
      expect(sanitizedInput, _jpegBytes);
      expect(sanitizedMimeType, 'image/jpeg');
      expect(capturedRequest, isNotNull);
      expect(capturedRequest!.headers['Content-Type'], 'image/jpeg');
      expect(capturedRequest!.bodyBytes, _jpegBytes);
    });

    test('sanitizes Android PNG gallery files before upload', () async {
      final keychain = nostr.Keys.generate();
      final nsec = keychain.nsec;
      final previousPlatform = debugDefaultTargetPlatformOverride;
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() {
        debugDefaultTargetPlatformOverride = previousPlatform;
      });

      Uint8List? sanitizedInput;
      String? sanitizedMimeType;
      http.Request? capturedRequest;
      final client = http_testing.MockClient((request) async {
        capturedRequest = request;
        return http.Response(
          jsonEncode({
            'url': 'https://relay.example/media/test.png',
            'sha256':
                '9999999999999999999999999999999999999999999999999999999999999999',
            'size': _pngBytes.length,
            'type': 'image/png',
            'uploaded': 1,
          }),
          200,
        );
      });

      final service = MediaUploadService(
        baseUrl: 'https://relay.example',
        nsec: nsec,
        httpClient: client,
        pickGalleryVideo: () async => null,
        pickGalleryImage: () async =>
            XFile.fromData(_pngBytes, name: 'photo.png'),
        sanitizeImageBytes: (bytes, mimeType) async {
          sanitizedInput = bytes;
          sanitizedMimeType = mimeType;
          return _pngBytes;
        },
      );

      final descriptor = await service.pickAndUploadImage();

      expect(descriptor, isNotNull);
      expect(descriptor!.type, 'image/png');
      expect(sanitizedInput, _pngBytes);
      expect(sanitizedMimeType, 'image/png');
      expect(capturedRequest, isNotNull);
      expect(capturedRequest!.headers['Content-Type'], 'image/png');
      expect(capturedRequest!.bodyBytes, _pngBytes);
    });

    test('sanitizes and uploads GIF gallery files', () async {
      final keychain = nostr.Keys.generate();
      final nsec = keychain.nsec;
      http.Request? capturedRequest;

      final service = MediaUploadService(
        baseUrl: 'https://relay.example',
        nsec: nsec,
        httpClient: http_testing.MockClient((request) async {
          capturedRequest = request;
          return http.Response(
            jsonEncode({
              'url': 'https://relay.example/media/animated.gif',
              'sha256':
                  '4444444444444444444444444444444444444444444444444444444444444444',
              'size': request.bodyBytes.length,
              'type': 'image/gif',
              'uploaded': 1,
            }),
            200,
          );
        }),
        pickGalleryVideo: () async => null,
        pickGalleryImage: () async =>
            XFile.fromData(_gifBytes, name: 'animated.gif'),
      );

      final descriptor = await service.pickAndUploadImage();

      expect(descriptor, isNotNull);
      expect(descriptor!.type, 'image/gif');
      expect(capturedRequest!.headers['Content-Type'], 'image/gif');
      expect(
        ascii.decode(capturedRequest!.bodyBytes, allowInvalid: true),
        isNot(contains('hello')),
      );
    });

    test('sanitizes and uploads animated PNG gallery files', () async {
      final keychain = nostr.Keys.generate();
      final nsec = keychain.nsec;
      http.Request? capturedRequest;

      final service = MediaUploadService(
        baseUrl: 'https://relay.example',
        nsec: nsec,
        httpClient: http_testing.MockClient((request) async {
          capturedRequest = request;
          return http.Response(
            jsonEncode({
              'url': 'https://relay.example/media/animated.png',
              'sha256':
                  '5555555555555555555555555555555555555555555555555555555555555555',
              'size': request.bodyBytes.length,
              'type': 'image/png',
              'uploaded': 1,
            }),
            200,
          );
        }),
        pickGalleryVideo: () async => null,
        pickGalleryImage: () async =>
            XFile.fromData(_apngBytes, name: 'animated.png'),
      );

      final descriptor = await service.pickAndUploadImage();

      expect(descriptor, isNotNull);
      expect(descriptor!.type, 'image/png');
      expect(capturedRequest!.bodyBytes, _apngBytes);
    });

    test('uploads static PNG when acTL appears only in chunk payload', () async {
      final keychain = nostr.Keys.generate();
      final nsec = keychain.nsec;

      http.Request? capturedRequest;
      final client = http_testing.MockClient((request) async {
        capturedRequest = request;
        return http.Response(
          jsonEncode({
            'url': 'https://relay.example/media/static.png',
            'sha256':
                '1111111111111111111111111111111111111111111111111111111111111111',
            'size': _staticPngWithActlPayloadBytes.length,
            'type': 'image/png',
            'uploaded': 1,
          }),
          200,
        );
      });

      final service = MediaUploadService(
        baseUrl: 'https://relay.example',
        nsec: nsec,
        httpClient: client,
        pickGalleryVideo: () async => null,
        pickGalleryImage: () async =>
            XFile.fromData(_staticPngWithActlPayloadBytes, name: 'static.png'),
      );

      final descriptor = await service.pickAndUploadImage();

      expect(descriptor, isNotNull);
      expect(descriptor!.type, 'image/png');
      expect(capturedRequest, isNotNull);
      expect(capturedRequest!.headers['Content-Type'], 'image/png');
      expect(capturedRequest!.bodyBytes, _staticPngWithActlPayloadBytes);
    });

    test('sanitizes and uploads animated WebP gallery files', () async {
      final keychain = nostr.Keys.generate();
      final nsec = keychain.nsec;
      http.Request? capturedRequest;

      final service = MediaUploadService(
        baseUrl: 'https://relay.example',
        nsec: nsec,
        httpClient: http_testing.MockClient((request) async {
          capturedRequest = request;
          return http.Response(
            jsonEncode({
              'url': 'https://relay.example/media/animated.webp',
              'sha256':
                  '6666666666666666666666666666666666666666666666666666666666666666',
              'size': request.bodyBytes.length,
              'type': 'image/webp',
              'uploaded': 1,
            }),
            200,
          );
        }),
        pickGalleryVideo: () async => null,
        pickGalleryImage: () async =>
            XFile.fromData(_animatedWebpBytes, name: 'animated.webp'),
      );

      final descriptor = await service.pickAndUploadImage();

      expect(descriptor, isNotNull);
      expect(descriptor!.type, 'image/webp');
      expect(capturedRequest!.bodyBytes, _animatedWebpBytes);
    });

    test('rejects unsupported gallery files before upload', () async {
      final keychain = nostr.Keys.generate();
      final nsec = keychain.nsec;

      final service = MediaUploadService(
        baseUrl: 'https://relay.example',
        nsec: nsec,
        pickGalleryVideo: () async => null,
        pickGalleryImage: () async => XFile.fromData(
          Uint8List.fromList(utf8.encode('not an image')),
          name: 'note.txt',
        ),
      );

      expect(
        service.pickAndUploadImage(),
        throwsA(
          isA<Exception>().having(
            (error) => error.toString(),
            'message',
            contains('unsupported file type'),
          ),
        ),
      );
    });

    test('rejects empty generic file attachments before upload', () async {
      var uploadRequested = false;
      final service = MediaUploadService(
        baseUrl: 'https://relay.example',
        nsec: nostr.Keys.generate().nsec,
        httpClient: http_testing.MockClient((request) async {
          uploadRequested = true;
          return http.Response('', HttpStatus.ok);
        }),
        pickGalleryVideo: () async => null,
        pickGalleryImage: () async => null,
        pickAttachmentFile: () async =>
            XFile.fromData(Uint8List(0), name: 'empty.txt'),
      );

      await expectLater(
        service.pickAndUploadFile(),
        throwsA(
          isA<Exception>().having(
            (error) => error.toString(),
            'message',
            contains('File is empty'),
          ),
        ),
      );
      expect(uploadRequested, isFalse);
    });

    test('sends a SHA-256 header matching the large attachment body', () async {
      final bytes = Uint8List(2 * 1024 * 1024)
        ..first = 1
        ..last = 2;
      final hashEvents = <(HashChunkEvent, int)>[];
      final service = MediaUploadService(
        onHashChunk: (event, count) => hashEvents.add((event, count)),
        baseUrl: 'https://relay.example',
        nsec: nostr.Keys.generate().nsec,
        httpClient: http_testing.MockClient((request) async {
          final digest = crypto.sha256.convert(request.bodyBytes).toString();
          expect(request.headers['X-SHA-256'], digest);
          return http.Response(
            jsonEncode({
              'url': 'https://relay.example/media/attachment.bin',
              'sha256': digest,
              'size': request.bodyBytes.length,
              'type': 'application/octet-stream',
              'uploaded': 1,
            }),
            HttpStatus.ok,
          );
        }),
        pickGalleryVideo: () async => null,
        pickGalleryImage: () async => null,
      );

      final descriptor = await service.uploadFile(
        XFile.fromData(bytes, name: 'attachment.bin'),
      );
      expect(descriptor.size, bytes.length);
      expect(hashEvents, [
        (HashChunkEvent.sent, 1024 * 1024),
        (HashChunkEvent.acked, 1024 * 1024),
        (HashChunkEvent.sent, 2 * 1024 * 1024),
        (HashChunkEvent.acked, 2 * 1024 * 1024),
      ]);
    });

    group('images attached as files', () {
      final ihdr = _testPngChunk('IHDR', List.filled(13, 1));
      final idat = _testPngChunk('IDAT', [1, 2, 3, 4, 5]);
      final iend = _testPngChunk('IEND', const []);
      // Shaped like a Pixel screenshot's eXIf: no orientation entry the
      // scrub has to preserve.
      final exif = _testPngChunk('eXIf', [
        ...ascii.encode('MM'),
        0, 42, 0, 0, 0, 8, //
        0, 0, 0, 0, 0, 0,
      ]);
      final snapshot = _testPngChunk('tEXt', [
        ...ascii.encode('buzz_agent_snapshot'),
        0,
        ...ascii.encode('{"name":"agent"}'),
      ]);
      Uint8List png(List<List<int>> chunks) => Uint8List.fromList([
        ..._pngBytes.take(8),
        for (final chunk in chunks) ...chunk,
      ]);

      late List<String> sanitizerCalls;
      late List<Uint8List> uploadedBodies;
      late MediaUploadService service;

      setUp(() {
        final previousPlatform = debugDefaultTargetPlatformOverride;
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        addTearDown(() {
          debugDefaultTargetPlatformOverride = previousPlatform;
        });
        sanitizerCalls = [];
        uploadedBodies = [];
        service = MediaUploadService(
          baseUrl: 'https://relay.example',
          nsec: nostr.Keys.generate().nsec,
          httpClient: http_testing.MockClient((request) async {
            uploadedBodies.add(request.bodyBytes);
            return http.Response(
              jsonEncode({
                'url': 'https://relay.example/media/attachment',
                'sha256': crypto.sha256.convert(request.bodyBytes).toString(),
                'size': request.bodyBytes.length,
                'type': 'application/octet-stream',
                'uploaded': 1,
              }),
              HttpStatus.ok,
            );
          }),
          pickGalleryVideo: () async => null,
          pickGalleryImage: () async => null,
          sanitizeImageBytes: (bytes, mimeType) async {
            sanitizerCalls.add(mimeType);
            return bytes;
          },
        );
      });

      Future<Uint8List> upload(Uint8List bytes, String name) async {
        await service.uploadFile(XFile.fromData(bytes, name: name));
        expect(sanitizerCalls, isEmpty);
        return uploadedBodies.single;
      }

      test('uploads clean images byte-exact', () async {
        final webp = File(
          'assets/images/inbox-meditation-still.webp',
        ).readAsBytesSync();
        final cleanPng = png([ihdr, idat, iend]);
        final snapshotPng = png([ihdr, snapshot, idat, iend]);

        expect(await upload(webp, 'still.webp'), webp);
        uploadedBodies.clear();
        expect(await upload(cleanPng, 'clean.png'), cleanPng);
        uploadedBodies.clear();
        expect(await upload(snapshotPng, 'helper.agent.png'), snapshotPng);
        uploadedBodies.clear();
        expect(await upload(_jpegBytes, 'photo.jpg'), _jpegBytes);
      });

      test('strips eXIf from a PNG without touching its image data', () async {
        expect(
          await upload(png([ihdr, exif, idat, iend]), 'Screenshot.png'),
          png([ihdr, idat, iend]),
        );
      });

      test('keeps a snapshot manifest while stripping eXIf', () async {
        expect(
          await upload(
            png([ihdr, exif, snapshot, idat, iend]),
            'helper.agent.png',
          ),
          png([ihdr, snapshot, idat, iend]),
        );
      });

      test('keeps a static WebP as WebP when stripping EXIF and XMP', () async {
        final webp = File(
          'assets/images/inbox-meditation-still.webp',
        ).readAsBytesSync();
        expect(ascii.decode(webp.sublist(12, 16)), 'VP8X');
        final chunks = [
          ...webp.sublist(12, 20),
          webp[20] | 0x08 | 0x04,
          ...webp.sublist(21),
          ...ascii.encode('EXIF'), 4, 0, 0, 0, 1, 2, 3, 4, //
          ...ascii.encode('XMP '), 2, 0, 0, 0, 5, 6,
        ];
        final tagged = Uint8List.fromList([
          ...ascii.encode('RIFF'),
          ...(Uint8List(4)
            ..buffer.asByteData().setUint32(
              0,
              chunks.length + 4,
              Endian.little,
            )),
          ...ascii.encode('WEBP'),
          ...chunks,
        ]);

        expect(await upload(tagged, 'still.webp'), webp);
      });

      test('refuses a PNG with an ICC profile before uploading', () async {
        await expectLater(
          service.uploadFile(
            XFile.fromData(
              png([
                ihdr,
                _testPngChunk('iCCP', [1, 0, 0]),
                idat,
                iend,
              ]),
              name: 'p3.png',
            ),
          ),
          throwsA(isA<Exception>()),
        );
        expect(sanitizerCalls, isEmpty);
        expect(uploadedBodies, isEmpty);
      });

      test('strips mDCV and cLLI from a PNG without cICP', () async {
        final clean = png([ihdr, idat, iend]);
        final tagged = png([
          ihdr,
          _testPngChunk('mDCV', List.filled(24, 1)),
          _testPngChunk('cLLI', List.filled(8, 1)),
          idat,
          iend,
        ]);

        expect(await upload(tagged, 'mastering.png'), clean);
      });

      test('refuses a PNG with a cICP color space before uploading', () async {
        await expectLater(
          service.uploadFile(
            XFile.fromData(
              png([
                ihdr,
                _testPngChunk('cICP', [9, 16, 0, 1]),
                idat,
                iend,
              ]),
              name: 'hdr.png',
            ),
          ),
          throwsA(isA<Exception>()),
        );
        expect(sanitizerCalls, isEmpty);
        expect(uploadedBodies, isEmpty);
      });
    });

    test(
      'hashes in bounded worker chunks without copying the payload',
      () async {
        final bytes = Uint8List.fromList(
          List.generate(2 * 1024 * 1024 + 123, (i) => (i * 31 + 7) & 0xff),
        );
        final events = <(HashChunkEvent, int)>[];

        final digest = await sha256HexInWorker(
          bytes,
          onChunk: (event, count) => events.add((event, count)),
        );

        expect(digest, crypto.sha256.convert(bytes).toString());
        // Each send is followed by the worker's ack of exactly the bytes sent
        // so far, so only one chunk is ever in flight.
        expect(events, [
          (HashChunkEvent.sent, 1024 * 1024),
          (HashChunkEvent.acked, 1024 * 1024),
          (HashChunkEvent.sent, 2 * 1024 * 1024),
          (HashChunkEvent.acked, 2 * 1024 * 1024),
          (HashChunkEvent.sent, bytes.length),
          (HashChunkEvent.acked, bytes.length),
        ]);
      },
    );

    test('hashes an empty payload in the worker', () async {
      expect(
        await sha256HexInWorker(Uint8List(0)),
        crypto.sha256.convert(const <int>[]).toString(),
      );
    });

    test('sanitizes generic filenames to relay imeta constraints', () async {
      final service = MediaUploadService(
        baseUrl: 'https://relay.example',
        nsec: nostr.Keys.generate().nsec,
        httpClient: http_testing.MockClient((request) async {
          return http.Response(
            jsonEncode({
              'url': 'https://relay.example/media/test.bin',
              'sha256':
                  '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
              'size': request.bodyBytes.length,
              'type': 'application/octet-stream',
              'uploaded': 1,
            }),
            HttpStatus.ok,
          );
        }),
        pickGalleryVideo: () async => null,
        pickGalleryImage: () async => null,
        pickAttachmentFile: () async => _NamedXFile(
          Uint8List.fromList([1]),
          'folder\\draft\u0000${List.filled(200, 'é').join()}.txt',
        ),
      );

      final descriptor = await service.pickAndUploadFile();
      final filename = descriptor!.filename!;

      expect(filename, startsWith('draft'));
      expect(filename, isNot(contains('\u0000')));
      expect(filename, isNot(contains('/')));
      expect(filename, isNot(contains('\\')));
      expect(utf8.encode(filename).length, lessThanOrEqualTo(255));
    });
  });

  group('uploadVoiceNote', () {
    test('keeps ordinary audio attachments on inline audio markdown', () {
      const descriptor = BlobDescriptor(
        url: 'https://relay.example/media/meeting.m4a',
        sha256:
            '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
        size: 3,
        type: 'audio/mp4',
        uploaded: 1,
        filename: 'meeting.m4a',
      );

      expect(
        descriptor.toMarkdownImage(),
        '![audio](https://relay.example/media/meeting.m4a)',
      );
    });

    test(
      'removes generated Android package when fast-start rewrite fails',
      () async {
        final previousPlatform = debugDefaultTargetPlatformOverride;
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        final sourceDirectory = await Directory.systemTemp.createTemp(
          'voice_note_rewrite_source_',
        );
        final generatedDirectory = await Directory.systemTemp.createTemp(
          'voice_note_rewrite_generated_',
        );
        final source = File('${sourceDirectory.path}/recording.m4a');
        final generated = File('${generatedDirectory.path}/packaged.mp4');
        await source.writeAsBytes(const [1, 2, 3]);
        await generated.writeAsBytes(const [4, 5, 6]);
        _setMockMediaUploadPlatformHandler((call) async {
          if (call.method == 'packageVoiceNoteForUpload') {
            return generated.path;
          }
          return null;
        });
        addTearDown(() async {
          debugDefaultTargetPlatformOverride = previousPlatform;
          _setMockMediaUploadPlatformHandler((call) async {
            switch (call.method) {
              case 'sanitizeImageForUpload':
                final arguments = call.arguments as Map<Object?, Object?>;
                return arguments['bytes'] as Uint8List;
              case 'transcodeImageToJpeg':
                return _jpegBytes;
              default:
                return null;
            }
          });
          if (await sourceDirectory.exists()) {
            await sourceDirectory.delete(recursive: true);
          }
          if (await generatedDirectory.exists()) {
            await generatedDirectory.delete(recursive: true);
          }
        });
        final service = MediaUploadService(
          baseUrl: 'https://relay.example',
          nsec: nostr.Keys.generate().nsec,
          pickGalleryVideo: () async => null,
          pickGalleryImage: () async => null,
        );

        await expectLater(
          service.uploadVoiceNote(
            XFile(source.path, mimeType: 'audio/mp4'),
            duration: const Duration(seconds: 3),
          ),
          throwsFormatException,
        );

        expect(await source.exists(), isTrue);
        expect(await generated.exists(), isFalse);
        expect(generatedDirectory.listSync().whereType<File>(), isEmpty);
      },
    );

    test('uploads the packaged voice note as a video MP4 audio card', () async {
      final sourceDirectory = await Directory.systemTemp.createTemp(
        'voice_note_source_',
      );
      final packagedDirectory = await Directory.systemTemp.createTemp(
        'voice_note_packaged_',
      );
      final source = File('${sourceDirectory.path}/voice-note-test.m4a');
      final packaged = File('${packagedDirectory.path}/voice-note-test.mp4');
      await source.writeAsBytes(const [1, 2, 3]);
      await packaged.writeAsBytes(const [4, 5, 6]);
      var packagedSourcePath = '';
      final service = MediaUploadService(
        baseUrl: 'https://relay.example',
        nsec: nostr.Keys.generate().nsec,
        httpClient: http_testing.MockClient((request) async {
          expect(request.headers['Content-Type'], 'video/mp4');
          expect(request.bodyBytes, const [4, 5, 6]);
          return http.Response(
            jsonEncode({
              'url': 'https://relay.example/media/voice-note.mp4',
              'sha256':
                  '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
              'size': request.bodyBytes.length,
              'type': 'video/mp4',
              'uploaded': 1,
              'duration': 3.0,
            }),
            HttpStatus.ok,
          );
        }),
        pickGalleryVideo: () async => null,
        pickGalleryImage: () async => null,
        packageVoiceNoteForUpload: (path) async {
          packagedSourcePath = path;
          return packaged.path;
        },
      );

      try {
        final descriptor = await service.uploadVoiceNote(
          XFile(source.path, mimeType: 'audio/mp4'),
          duration: const Duration(milliseconds: 3250),
        );

        expect(packagedSourcePath, source.path);
        expect(descriptor.type, 'video/mp4');
        expect(descriptor.filename, 'voice-note-test.mp4');
        expect(descriptor.duration, 3.0);
        expect(descriptor.toImetaTag(), contains('duration 3.0'));
        expect(
          descriptor.toMarkdownImage(),
          '[voice-note-test.mp4](${descriptor.url})',
        );
        expect(await packaged.exists(), isFalse);
      } finally {
        await sourceDirectory.delete(recursive: true);
        await packagedDirectory.delete(recursive: true);
      }
    });
  });

  group('pickAndUploadVideo', () {
    // Helper: build ftyp header bytes for a given brand.
    Uint8List buildFtypHeader(String brand) {
      final bytes = Uint8List(32);
      bytes[3] = 32;
      bytes[4] = 0x66;
      bytes[5] = 0x74;
      bytes[6] = 0x79;
      bytes[7] = 0x70;
      final brandBytes = ascii.encode(brand);
      for (var i = 0; i < 4 && i < brandBytes.length; i++) {
        bytes[8 + i] = brandBytes[i];
      }
      return bytes;
    }

    // Helper: write bytes to a temp file, return its XFile.
    Future<(XFile, File)> writeTempVideo(Uint8List bytes, String name) async {
      final dir = await Directory.systemTemp.createTemp('video_test_');
      final file = File('${dir.path}/$name');
      await file.writeAsBytes(bytes);
      return (XFile(file.path), file);
    }

    test('rebuilds an existing MP4 container before upload', () async {
      final keychain = nostr.Keys.generate();
      final nsec = keychain.nsec;
      var transcodeCalled = false;
      final client = http_testing.MockClient((request) async {
        return http.Response(
          jsonEncode({
            'url': 'https://relay.example/media/test.mp4',
            'sha256':
                '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
            'size': 32,
            'type': 'video/mp4',
            'uploaded': 1,
          }),
          200,
        );
      });

      final mp4Bytes = buildFtypHeader('isom');
      final (xfile, tempFile) = await writeTempVideo(mp4Bytes, 'clip.mp4');
      try {
        final service = MediaUploadService(
          baseUrl: 'https://relay.example',
          nsec: nsec,
          httpClient: client,
          pickGalleryVideo: () async => xfile,
          pickGalleryImage: () async => null,
          transcodeVideoToMp4: (path) async {
            transcodeCalled = true;
            final outDir = await tempFile.parent.createTemp('transcode_');
            final outFile = File('${outDir.path}/out.mp4');
            await outFile.writeAsBytes(buildFtypHeader('isom'));
            return outFile.path;
          },
          now: () => DateTime.fromMillisecondsSinceEpoch(1_700_000_000_000),
        );

        final descriptor = await service.pickAndUploadVideo();
        expect(descriptor, isNotNull);
        expect(descriptor!.type, 'video/mp4');
        expect(transcodeCalled, isTrue);
      } finally {
        await tempFile.parent.delete(recursive: true);
      }
    });

    test('transcodes non-MP4 container before uploading', () async {
      final keychain = nostr.Keys.generate();
      final nsec = keychain.nsec;
      var transcodeCalled = false;
      final client = http_testing.MockClient((request) async {
        expect(request.headers['Content-Type'], 'video/mp4');
        return http.Response(
          jsonEncode({
            'url': 'https://relay.example/media/test.mp4',
            'sha256':
                '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
            'size': 32,
            'type': 'video/mp4',
            'uploaded': 1,
          }),
          200,
        );
      });

      // QuickTime container ('qt  ' brand) — needs transcoding.
      final movBytes = buildFtypHeader('qt  ');
      final (xfile, tempFile) = await writeTempVideo(movBytes, 'clip.mov');
      try {
        final service = MediaUploadService(
          baseUrl: 'https://relay.example',
          nsec: nsec,
          httpClient: client,
          pickGalleryVideo: () async => xfile,
          pickGalleryImage: () async => null,
          transcodeVideoToMp4: (path) async {
            transcodeCalled = true;
            // Mock transcoding: write an "MP4" file
            final outDir = await tempFile.parent.createTemp('transcode_');
            final outFile = File('${outDir.path}/out.mp4');
            await outFile.writeAsBytes(buildFtypHeader('isom'));
            return outFile.path;
          },
          now: () => DateTime.fromMillisecondsSinceEpoch(1_700_000_000_000),
        );

        final descriptor = await service.pickAndUploadVideo();
        expect(descriptor, isNotNull);
        expect(descriptor!.type, 'video/mp4');
        expect(transcodeCalled, isTrue);
      } finally {
        await tempFile.parent.delete(recursive: true);
      }
    });

    test(
      'stops before reading a transcode completed after cancellation',
      () async {
        final transcodeStarted = Completer<void>();
        final transcodeFinished = Completer<String>();
        final cancellationToken = UploadCancellationToken();
        var uploadRequested = false;
        final (xfile, sourceFile) = await writeTempVideo(
          buildFtypHeader('qt  '),
          'clip.mov',
        );
        final outputDirectory = await Directory.systemTemp.createTemp(
          'cancelled_transcode_',
        );
        final outputFile = File('${outputDirectory.path}/out.mp4');
        final outputHandle = await outputFile.open(mode: FileMode.write);
        await outputHandle.truncate(101 * 1024 * 1024);
        await outputHandle.close();

        try {
          final service = MediaUploadService(
            baseUrl: 'https://relay.example',
            nsec: nostr.Keys.generate().nsec,
            httpClient: http_testing.MockClient((_) async {
              uploadRequested = true;
              return http.Response('', HttpStatus.internalServerError);
            }),
            pickGalleryVideo: () async => xfile,
            pickGalleryImage: () async => null,
            transcodeVideoToMp4: (_) {
              transcodeStarted.complete();
              return transcodeFinished.future;
            },
          );

          final upload = service.uploadVideo(
            xfile,
            cancellationToken: cancellationToken,
          );
          final expectation = expectLater(
            upload,
            throwsA(isA<UploadCancelledException>()),
          );
          await transcodeStarted.future;
          cancellationToken.cancel();
          transcodeFinished.complete(outputFile.path);
          await expectation;

          expect(uploadRequested, isFalse);
          expect(await outputFile.exists(), isFalse);
        } finally {
          await sourceFile.parent.delete(recursive: true);
          await outputDirectory.delete(recursive: true);
        }
      },
    );

    test(
      'uploads a generated poster and links it from the video imeta',
      () async {
        final keychain = nostr.Keys.generate();
        final requestTypes = <String>[];
        final usageTags = <List<List<String>>>[];
        final client = http_testing.MockClient((request) async {
          final type = request.headers['Content-Type']!;
          requestTypes.add(type);
          usageTags.add(
            _uploadAuthTags(request).where((t) => t.first == 'usage').toList(),
          );
          final isPoster = type == 'image/jpeg';
          return http.Response(
            jsonEncode({
              'url': isPoster
                  ? 'https://relay.example/media/poster.jpg'
                  : 'https://relay.example/media/test.mp4',
              'sha256':
                  '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
              'size': 32,
              'type': type,
              'uploaded': 1,
            }),
            200,
          );
        });

        final (xfile, tempFile) = await writeTempVideo(
          buildFtypHeader('qt  '),
          'clip.mov',
        );
        try {
          final service = MediaUploadService(
            baseUrl: 'https://relay.example',
            nsec: keychain.nsec,
            httpClient: client,
            pickGalleryVideo: () async => xfile,
            pickGalleryImage: () async => null,
            transcodeVideoToMp4: (path) async {
              final outDir = await tempFile.parent.createTemp('transcode_');
              final outFile = File('${outDir.path}/out.mp4');
              await outFile.writeAsBytes(buildFtypHeader('isom'));
              return outFile.path;
            },
            generateVideoPoster: (_) async => _jpegBytes,
            sanitizeImageBytes: (bytes, _) async => bytes,
            now: () => DateTime.fromMillisecondsSinceEpoch(1_700_000_000_000),
          );

          final descriptor = await service.uploadVideo(
            xfile,
            usage: MediaUploadUsage.attachment,
          );

          expect(descriptor.image, 'https://relay.example/media/poster.jpg');
          expect(
            descriptor.toImetaTag(),
            contains('image https://relay.example/media/poster.jpg'),
          );
          expect(requestTypes, ['video/mp4', 'image/jpeg']);
          // The relay builds the timeline variant from each blob's own hint.
          const attachment = ['usage', 'attachment'];
          expect(usageTags, [
            [attachment],
            [attachment],
          ]);
        } finally {
          await tempFile.parent.delete(recursive: true);
        }
      },
    );

    test(
      'falls back to the picked video when the exported poster fails',
      () async {
        final sourcePaths = <String>[];
        final client = http_testing.MockClient((request) async {
          final type = request.headers['Content-Type']!;
          return http.Response(
            jsonEncode({
              'url': type == 'image/jpeg'
                  ? 'https://relay.example/media/poster.jpg'
                  : 'https://relay.example/media/test.mp4',
              'sha256':
                  '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
              'size': request.bodyBytes.length,
              'type': type,
              'uploaded': 1,
            }),
            200,
          );
        });

        final (xfile, tempFile) = await writeTempVideo(
          buildFtypHeader('qt  '),
          'clip.mov',
        );
        try {
          final service = MediaUploadService(
            baseUrl: 'https://relay.example',
            nsec: nostr.Keys.generate().nsec,
            httpClient: client,
            pickGalleryVideo: () async => xfile,
            pickGalleryImage: () async => null,
            transcodeVideoToMp4: (path) async {
              final outDir = await tempFile.parent.createTemp('transcode_');
              final outFile = File('${outDir.path}/out.mp4');
              await outFile.writeAsBytes(buildFtypHeader('isom'));
              return outFile.path;
            },
            generateVideoPoster: (path) async {
              sourcePaths.add(path);
              if (sourcePaths.length == 1) throw Exception('frame unavailable');
              return _jpegBytes;
            },
            sanitizeImageBytes: (bytes, _) async => bytes,
          );

          final descriptor = await service.pickAndUploadVideo();

          expect(sourcePaths, hasLength(2));
          expect(sourcePaths.last, xfile.path);
          expect(descriptor?.image, 'https://relay.example/media/poster.jpg');
        } finally {
          await tempFile.parent.delete(recursive: true);
        }
      },
    );

    test('returns null when video picker is cancelled', () async {
      final service = MediaUploadService(
        baseUrl: 'https://relay.example',
        nsec: null,
        pickGalleryVideo: () async => null,
        pickGalleryImage: () async => null,
      );

      final result = await service.pickAndUploadVideo();
      expect(result, isNull);
    });

    test('rejects videos over 100MB', () async {
      // Create a temp file with 101MB of zeros.
      final dir = await Directory.systemTemp.createTemp('video_size_test_');
      final file = File('${dir.path}/huge.mp4');
      final raf = await file.open(mode: FileMode.write);
      await raf.truncate(101 * 1024 * 1024);
      await raf.close();

      try {
        final service = MediaUploadService(
          baseUrl: 'https://relay.example',
          nsec: null,
          pickGalleryVideo: () async => XFile(file.path),
          pickGalleryImage: () async => null,
        );

        await expectLater(
          () => service.pickAndUploadVideo(),
          throwsA(
            isA<Exception>().having(
              (e) => e.toString(),
              'message',
              contains('too large'),
            ),
          ),
        );
      } finally {
        await dir.delete(recursive: true);
      }
    });
  });
}

List<List<String>> _uploadAuthTags(http.BaseRequest request) {
  final encoded = request.headers['Authorization']!.substring('Nostr '.length);
  final json = utf8.decode(base64Url.decode(base64Url.normalize(encoded)));
  final tags = (jsonDecode(json) as Map<String, dynamic>)['tags'] as List;
  return [for (final tag in tags) (tag as List).cast<String>()];
}

/// Pick-then-upload compositions over the service's picker and upload steps.
extension on MediaUploadService {
  Future<BlobDescriptor?> pickAndUploadImage() async {
    final image = await pickGalleryImage();
    return image == null ? null : uploadImage(image);
  }

  Future<BlobDescriptor?> pickAndUploadVideo() async {
    final video = await pickGalleryVideo();
    return video == null ? null : uploadVideo(video);
  }

  Future<BlobDescriptor?> pickAndUploadFile() async {
    final file = await pickAttachmentFile();
    return file == null ? null : uploadFile(file);
  }

  Future<BlobDescriptor> readAndUploadClipboardImage() async {
    final image = await readClipboardImage();
    if (image == null) throw Exception('Unable to read pasted image');
    return uploadImage(image);
  }
}
