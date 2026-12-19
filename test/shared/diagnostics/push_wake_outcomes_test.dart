import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:buzz/shared/community/community.dart';
import 'package:buzz/shared/community/community_provider.dart';
import 'package:buzz/shared/diagnostics/diagnostic_member_binding.dart';
import 'package:buzz/shared/diagnostics/diagnostic_reporter.dart';
import 'package:buzz/shared/diagnostics/push_wake_outcomes.dart';
import 'package:buzz/shared/diagnostics/sentry_diagnostic_reporter.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:sentry_flutter/sentry_flutter.dart';

import '../../helpers/recording_diagnostics.dart';

/// The shared file format: BuzzPushKit's tests encode these same records.
final _cases = [
  for (final entry
      in (jsonDecode(
                File(
                  'test-fixtures/push-wake-outcomes.json',
                ).readAsStringSync(),
              )
              as Map<String, Object?>)['cases']!
          as List<Object?>)
    entry! as Map<String, Object?>,
];

final _receivedAt = DateTime.fromMillisecondsSinceEpoch(
  1797000000000,
  isUtc: true,
);

String _record({
  String outcome = 'generic',
  Object? reason = 'nothingNew',
  Object? failure,
  Object? receivedAt = 1797000000000,
  Object? duration = 10,
  Object? version = 1,
}) => jsonEncode({
  'v': ?version,
  'outcome': outcome,
  'reason': ?reason,
  'failure': ?failure,
  'received_at_ms': ?receivedAt,
  'duration_ms': ?duration,
});

(String, String?, String?, PushWakeAge, int) _summary(PushWakeCount wake) => (
  wake.outcome.name,
  wake.reason?.name,
  wake.failure?.name,
  wake.age,
  wake.duration.inMilliseconds,
);

void main() {
  group('reading a record', () {
    for (final entry in _cases) {
      test('reads the shared record: ${entry['name']}', () {
        final record = entry['record']! as Map<String, Object?>;
        final wake = parsePushWakeOutcome(
          jsonEncode(record),
          now: _receivedAt.add(const Duration(minutes: 5)),
        );
        expect(_summary(wake), (
          record['outcome'],
          record['reason'],
          record['failure'],
          PushWakeAge.underAnHour,
          record['duration_ms'],
        ));
      });
    }

    final ages = <(String, Duration, PushWakeAge)>[
      (
        'a clock set back',
        -const Duration(minutes: 1),
        PushWakeAge.underAnHour,
      ),
      (
        'just under an hour',
        const Duration(minutes: 59),
        PushWakeAge.underAnHour,
      ),
      ('an hour', const Duration(hours: 1), PushWakeAge.underADay),
      ('just under a day', const Duration(hours: 23), PushWakeAge.underADay),
      ('a day', const Duration(days: 1), PushWakeAge.older),
    ];
    for (final (name, since, age) in ages) {
      test('ages a record from $name ago', () {
        final wake = parsePushWakeOutcome(
          _record(),
          now: _receivedAt.add(since),
        );
        expect(wake.age, age);
      });
    }

    final invalid = <(String, String)>[
      ('not JSON', 'not json'),
      ('not an object', '[]'),
      ('another version', _record(version: 2)),
      ('no version', _record(version: null)),
      ('an unknown outcome', _record(outcome: 'maybe')),
      ('an unknown reason', _record(reason: 'bored')),
      ('a generic wake without a reason', _record(reason: null)),
      ('a shown wake with a reason', _record(outcome: 'shown')),
      ('a failure kind without a relay failure', _record(failure: 'timeout')),
      ('an unknown failure kind', _record(reason: 'relayFailed', failure: 'x')),
      ('a time as text', _record(receivedAt: '1797000000000')),
      ('a time no date can hold', _record(receivedAt: 8640000000000001)),
      (
        'the smallest time a record can hold',
        _record(receivedAt: -9223372036854775808),
      ),
      ('no duration', _record(duration: null)),
      ('a negative duration', _record(duration: -1)),
      ('a duration too long to hold', _record(duration: 9223372036854775807)),
    ];
    for (final (name, text) in invalid) {
      test('refuses $name', () {
        expect(
          () => parsePushWakeOutcome(text, now: _receivedAt),
          throwsFormatException,
        );
      });
    }
  });

  group('counting the folder', () {
    late Directory directory;
    setUp(() async {
      directory = await Directory.systemTemp.createTemp('push-wakes');
      addTearDown(() => directory.delete(recursive: true));
    });

    void write(String name, String text) =>
        File('${directory.path}/$name').writeAsStringSync(text);

    test('counts each record oldest first, then deletes it', () async {
      write('0001797000000002-b.json', _record(reason: 'expired'));
      write('0001797000000001-a.json', _record(outcome: 'shown', reason: null));
      write('0001797000000003-c.json', 'half a reco');
      // Not text at all: it must not hold up the newer records.
      File(
        '${directory.path}/0001797000000003-cc.json',
      ).writeAsBytesSync([0xff, 0xfe, 0x7b]);
      write(
        '0001797000000004-d.json',
        _record(reason: 'relayFailed', failure: 'authRefused'),
      );
      // The extension's atomic write leaves a temporary file before renaming.
      write('.0001797000000005-e.json.tmp', _record());
      final reporter = RecordingDiagnostics();

      await countPushWakeOutcomes(
        directory,
        reporter: reporter,
        now: () => _receivedAt,
      );

      expect(reporter.wakes.map((wake) => _summary(wake).$1), [
        'shown',
        'generic',
        'generic',
      ]);
      expect(reporter.wakes.map((wake) => wake.reason), [
        null,
        PushWakeReason.expired,
        PushWakeReason.relayFailed,
      ]);
      expect(reporter.errors, [
        (FormatException, DiagnosticOperation.storedData),
      ]);
      expect(directory.listSync().map((entry) => entry.uri.pathSegments.last), [
        '.0001797000000005-e.json.tmp',
      ]);

      reporter.wakes.clear();
      await countPushWakeOutcomes(directory, reporter: reporter);
      expect(reporter.wakes, isEmpty);
    });

    test('a folder not made yet counts nothing', () async {
      final reporter = RecordingDiagnostics();
      await countPushWakeOutcomes(
        Directory('${directory.path}/missing'),
        reporter: reporter,
      );
      expect(reporter.wakes, isEmpty);
      expect(reporter.errors, isEmpty);
    });
  });

  for (final signedIn in [true, false]) {
    testWidgets(
      'drains at startup and resume when signed ${signedIn ? "in" : "out"}',
      (tester) async {
        final directory = (await tester.runAsync(
          () => Directory.systemTemp.createTemp('push-wakes'),
        ))!;
        addTearDown(() => directory.deleteSync(recursive: true));
        final reporter = _WakeReporter();
        final keys = nostr.Keys.generate();
        final ready = Completer<void>.sync();
        final resume = Completer<Directory?>.sync();
        final folder = _ObservedDirectory(directory);
        var lookups = 0;
        final container = ProviderContainer(
          overrides: [
            activeCommunityProvider.overrideWith((ref) async {
              await ready.future;
              if (!signedIn) return null;
              return Community(
                id: 'one',
                name: 'One',
                relayUrl: 'wss://relay.example.org',
                nsec: keys.nsec,
                addedAt: _receivedAt,
              );
            }),
            diagnosticReporterProvider.overrideWithValue(reporter),
            pushWakeOutcomesDirectoryProvider.overrideWithValue(
              () async => ++lookups == 2 ? resume.future : folder,
            ),
          ],
        );
        addTearDown(container.dispose);

        Future<void> until(bool Function() done) async {
          for (var i = 0; i < 100 && !done(); i++) {
            await tester.idle();
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 20)),
            );
          }
          expect(done(), isTrue);
        }

        File('${directory.path}/1.json').writeAsStringSync(_record());
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: const DiagnosticMemberBinding(child: SizedBox.shrink()),
          ),
        );
        await tester.runAsync(() async {
          expect(folder.opened, isFalse);
          ready.complete();
        });
        await until(() => reporter.wakes.length == 1);
        expect(reporter.members, [signedIn ? keys.public : null]);

        File('${directory.path}/2.json').writeAsStringSync(_record());
        await tester.runAsync(() async {
          tester.binding
            ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
            ..handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        });
        await until(() => lookups == 2);
        await tester.runAsync(() async {
          tester.binding
            ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
            ..handleAppLifecycleStateChanged(AppLifecycleState.resumed);
          resume.complete(null);
        });
        await until(() => reporter.wakes.length == 2);
        expect(directory.listSync(), isEmpty);
      },
    );
  }

  test(
    'a platform without wake files ignores failed community loading',
    () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final reporter = RecordingDiagnostics();
      final container = ProviderContainer(
        overrides: [
          diagnosticReporterProvider.overrideWithValue(reporter),
          activeCommunityProvider.overrideWith(
            (ref) async => throw StateError('selection failed'),
          ),
          pushWakeOutcomesDirectoryProvider.overrideWithValue(() async => null),
        ],
      );
      addTearDown(container.dispose);
      container.read(pushWakeOutcomeReportingProvider);
      await pumpEventQueue();
      expect(reporter.errors, isEmpty);
    },
  );

  test('an unreadable folder is reported, not thrown', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final reporter = RecordingDiagnostics();
    final container = ProviderContainer(
      overrides: [
        activeCommunityProvider.overrideWith((ref) async => null),
        diagnosticReporterProvider.overrideWithValue(reporter),
        pushWakeOutcomesDirectoryProvider.overrideWithValue(
          () async => throw const FileSystemException('denied'),
        ),
      ],
    );
    addTearDown(container.dispose);

    container.read(pushWakeOutcomeReportingProvider);
    await pumpEventQueue();

    expect(reporter.errors, [
      (FileSystemException, DiagnosticOperation.storedData),
    ]);
  });

  test('a wake is sent as one duration with its attributes', () {
    final metrics = _RecordingMetrics();
    SentryDiagnosticReporter(hub: HubAdapter(), metrics: metrics).countPushWake(
      const PushWakeCount(
        outcome: PushWakeOutcome.generic,
        reason: PushWakeReason.relayFailed,
        failure: PushWakeFailure.timeout,
        age: PushWakeAge.underADay,
        duration: Duration(milliseconds: 16100),
      ),
    );

    const attributes =
        'outcome=generic reason=relayFailed failure=timeout age=underADay';
    expect(metrics.sent, [
      ('push.wake.duration', 16100.0, SentryMetricUnit.millisecond, attributes),
    ]);
  });
}

class _ObservedDirectory extends Fake implements Directory {
  _ObservedDirectory(this.directory);

  final Directory directory;
  bool opened = false;

  @override
  Future<bool> exists() {
    opened = true;
    return directory.exists();
  }

  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) => directory.list(recursive: recursive, followLinks: followLinks);
}

class _WakeReporter extends RecordingDiagnostics {
  final members = <String?>[];

  @override
  void countPushWake(PushWakeCount wake) {
    members.add(member);
    super.countPushWake(wake);
  }
}

class _RecordingMetrics extends Fake implements SentryMetrics {
  final sent = <(String, num, String?, String)>[];

  String _values(Map<String, SentryAttribute>? attributes) => [
    for (final MapEntry(:key, :value) in (attributes ?? {}).entries)
      '$key=${value.value}',
  ].join(' ');

  @override
  void count(
    String name,
    int value, {
    Map<String, SentryAttribute>? attributes,
  }) => sent.add((name, value, null, _values(attributes)));

  @override
  void distribution(
    String name,
    num value, {
    String? unit,
    Map<String, SentryAttribute>? attributes,
  }) => sent.add((name, value, unit, _values(attributes)));
}
