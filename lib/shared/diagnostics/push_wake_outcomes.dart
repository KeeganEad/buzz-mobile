import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import 'diagnostic_reporter.dart';

/// Counts the push wake outcomes the phone saved while the app was away.
///
/// See "Push wake outcomes" in `docs/mobile-diagnostic-reporting.md`. The iOS
/// notification extension cannot report by itself, so it leaves one small
/// file per push in a folder it shares with the app. The app counts each one
/// when it starts and each time it comes to the foreground, then deletes it.
const _appGroupChannel = MethodChannel('buzz/app_group');

/// The folder the outcome files are in, or null where nothing writes them.
final pushWakeOutcomesDirectoryProvider =
    Provider<Future<Directory?> Function()>((ref) => _outcomesDirectory);

Future<Directory?> _outcomesDirectory() async {
  if (Platform.isAndroid) {
    final files = await getApplicationSupportDirectory();
    return Directory('${files.path}/push-wake-outcomes');
  }
  if (!Platform.isIOS) return null;
  final path = await _appGroupChannel.invokeMethod<String>(
    'pushWakeOutcomesDirectory',
  );
  return path == null ? null : Directory(path);
}

final androidWakeReportingProvider = Provider<bool>(
  (ref) => Platform.isAndroid,
);

/// Counts the saved outcomes at startup and on each return to the
/// foreground, one pass at a time.
final pushWakeOutcomeReportingProvider = Provider<void>((ref) {
  final reporter = ref.watch(diagnosticReporterProvider);
  // The iOS extension always writes records, even in builds without reporting.
  final android = ref.watch(androidWakeReportingProvider);
  if (android && !reporter.reporting) return;
  final drain = android ? countAndroidPushWakeOutcomes : countPushWakeOutcomes;
  final directory = ref.watch(pushWakeOutcomesDirectoryProvider);
  Future<void>? running;
  void count() {
    // A file written during a pass is counted by the next one.
    if (running != null) return;
    running = () async {
      try {
        if (await directory() case final found?) {
          await drain(found, reporter: reporter);
        }
      } on Object catch (error, stackTrace) {
        // The folder itself is unreadable; reporting must not reach the app.
        reporter.reportError(
          error,
          stackTrace,
          operation: DiagnosticOperation.storedData,
        );
      }
    }().whenComplete(() => running = null);
  }

  final listener = AppLifecycleListener(onResume: count);
  ref.onDispose(listener.dispose);
  count();
});

/// Counts and deletes every outcome file in [directory], oldest first.
///
/// A file is deleted before it is counted, so an app ended between the two
/// loses that count rather than counting it again on the next open. A file
/// that can't be read as an outcome is reported as unreadable saved data and
/// deleted too, and the pass goes on to the next file.
Future<void> countPushWakeOutcomes(
  Directory directory, {
  required DiagnosticReporter reporter,
  DateTime Function() now = DateTime.now,
}) async {
  if (!await directory.exists()) return;
  final files = [
    await for (final entry in directory.list())
      if (entry is File && entry.path.endsWith('.json')) entry,
  ]..sort((a, b) => a.path.compareTo(b.path));
  for (final file in files) {
    List<int>? bytes;
    try {
      bytes = await file.readAsBytes();
      await file.delete();
    } on PathNotFoundException {
      // The extension dropped it as one of the oldest while this pass ran.
      continue;
    } on FileSystemException catch (error, stackTrace) {
      // One file that can't be read or deleted leaves the rest counted. Not
      // deleted, it isn't counted either, or the next pass would count it
      // again.
      reporter.reportError(
        error,
        stackTrace,
        operation: DiagnosticOperation.storedData,
      );
      if (bytes == null) {
        await file.delete().then<void>((_) {}, onError: (Object _) {});
      }
      continue;
    }
    try {
      reporter.countPushWake(
        parsePushWakeOutcome(utf8.decode(bytes), now: now()),
      );
    } on FormatException catch (error, stackTrace) {
      reporter.reportError(
        error,
        stackTrace,
        operation: DiagnosticOperation.storedData,
      );
    }
  }
}

/// Android processes the folder off the UI isolate, then reports in batches.
Future<void> countAndroidPushWakeOutcomes(
  Directory directory, {
  required DiagnosticReporter reporter,
  DateTime Function() now = DateTime.now,
}) async {
  if (!await directory.exists()) return;
  final results = await _readOutcomes(directory.path, now());
  var sent = 0;
  for (final result in results) {
    // Give foreground work a turn between small batches of SDK calls.
    if (sent++ == 8) {
      await Future<void>.delayed(Duration.zero);
      sent = 1;
    }
    switch (result) {
      case PushWakeCount wake:
        reporter.countPushWake(wake);
      case (Object error, StackTrace stack):
        reporter.reportError(
          error,
          stack,
          operation: DiagnosticOperation.storedData,
        );
    }
  }
}

// Keep the reporter and its SDK state out of the isolate closure.
Future<List<Object>> _readOutcomes(String path, DateTime now) =>
    Isolate.run(() {
      final files =
          Directory(path)
              .listSync(followLinks: false)
              .whereType<File>()
              .where((file) => file.path.endsWith('.json'))
              .toList()
            ..sort((a, b) => a.path.compareTo(b.path));
      final results = <Object>[];
      for (final file in files) {
        try {
          final bytes = file.readAsBytesSync();
          file.deleteSync();
          results.add(parsePushWakeOutcome(utf8.decode(bytes), now: now));
        } on PathNotFoundException {
          // The writer dropped an old record during this pass.
          continue;
        } on FileSystemException catch (error, stack) {
          results.add((error, stack));
          try {
            file.deleteSync();
          } on FileSystemException {
            // A file still present may be retried. It hasn't been counted.
          }
        } on FormatException catch (error, stack) {
          results.add((error, stack));
        }
      }
      return results;
    });

/// The furthest a [DateTime] reaches from the epoch, in milliseconds.
const _latestMillis = 8640000000000000;

/// Reads one outcome file, as BuzzPushKit or Android WakeOutcomes writes it.
/// Throws [FormatException] for anything else.
PushWakeCount parsePushWakeOutcome(String text, {required DateTime now}) {
  final json = jsonDecode(text);
  if (json is! Map<String, Object?>) {
    throw const FormatException('a push wake outcome is not an object');
  }
  if (json['v'] != 1) {
    throw const FormatException('unknown push wake outcome version');
  }
  T value<T extends Enum>(List<T> values, Object? name) => values.firstWhere(
    (value) => value.name == name,
    orElse: () => throw FormatException('unknown push wake value $name'),
  );
  T? optional<T extends Enum>(List<T> values, Object? name) =>
      name == null ? null : value(values, name);
  final receivedAt = json['received_at_ms'];
  final durationMillis = json['duration_ms'];
  if (receivedAt is! int ||
      receivedAt.abs() > _latestMillis ||
      durationMillis is! int ||
      durationMillis < 0) {
    throw const FormatException('a push wake outcome has no valid times');
  }
  final outcome = value(PushWakeOutcome.values, json['outcome']);
  final reason = optional(PushWakeReason.values, json['reason']);
  final failure = optional(PushWakeFailure.values, json['failure']);
  if ((outcome == PushWakeOutcome.generic) != (reason != null) ||
      (failure != null && reason != PushWakeReason.relayFailed)) {
    throw const FormatException('a push wake outcome does not fit together');
  }
  final age = now.difference(
    DateTime.fromMillisecondsSinceEpoch(receivedAt, isUtc: true),
  );
  return PushWakeCount(
    outcome: outcome,
    reason: reason,
    failure: failure,
    // A clock set back since the wake reads as recent.
    age: age < const Duration(hours: 1)
        ? PushWakeAge.underAnHour
        : age < const Duration(days: 1)
        ? PushWakeAge.underADay
        : PushWakeAge.older,
    duration: Duration(milliseconds: durationMillis),
  );
}
