import 'dart:async';

import 'package:buzz/shared/background_refresh/background_refresh.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// The app's side of one background refresh, with the relay and providers
/// replaced by what each step answers.
class _App {
  var signedIn = true;
  var historyComplete = true;
  var refreshStarted = false;
  final _refreshDone = Completer<bool>();

  void finishRefresh() => _refreshDone.complete(historyComplete);

  BackgroundRefresh refresh() => BackgroundRefresh(
    prepare: () async => signedIn,
    refresh: (_) {
      refreshStarted = true;
      return _refreshDone.future;
    },
  );
}

const _codec = StandardMethodCodec();

/// Plays iOS: calls Dart's handler like native does, and keeps its answer.
class _Native {
  final answers = <String, Object?>{};
  final errors = <String, PlatformException>{};

  void call(String method, [Object? arguments, String? as]) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          backgroundRefreshChannel.name,
          _codec.encodeMethodCall(MethodCall(method, arguments)),
          (data) {
            try {
              answers[as ?? method] = _codec.decodeEnvelope(data!);
            } on PlatformException catch (error) {
              errors[as ?? method] = error;
            }
          },
        );
  }
}

Future<void> _attach(
  BackgroundRefresh refresh,
  List<String> nativeCalls,
) async {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(backgroundRefreshChannel, (call) async {
        nativeCalls.add(call.method);
        return null;
      });
  await attachBackgroundRefresh(refresh);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    detachBackgroundRefresh();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(backgroundRefreshChannel, null);
  });

  test('a refresh native hands over ends as the app finishes it, at the '
      'deadline, when iOS expires the task or when the app opens', () {
    fakeAsync((async) {
      final app = _App();
      final nativeCalls = <String>[];
      final native = _Native();
      unawaited(_attach(app.refresh(), nativeCalls));
      async.flushMicrotasks();
      expect(nativeCalls, ['attach']);

      // The app finishes before the deadline: success.
      native.call('run', {'elapsedMs': 0});
      async.flushMicrotasks();
      expect(app.refreshStarted, isTrue);
      expect(native.answers, isEmpty, reason: 'still refreshing');
      app.finishRefresh();
      async.flushMicrotasks();
      expect(native.answers['run'], isTrue);

      // Time already spent before Dart attached counts against the deadline,
      // and a refresh that is not done by then reports failure.
      final slow = _App();
      detachBackgroundRefresh();
      unawaited(_attach(slow.refresh(), nativeCalls));
      async.flushMicrotasks();
      native.call('run', {'elapsedMs': 20000}, 'slow');
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 4));
      expect(native.answers, isNot(contains('slow')));
      async.elapse(const Duration(seconds: 1));
      async.flushMicrotasks();
      expect(native.answers['slow'], isFalse);

      // iOS ends the task early: Dart stops at once, though the refresh is
      // still going.
      final expired = _App();
      detachBackgroundRefresh();
      unawaited(_attach(expired.refresh(), nativeCalls));
      async.flushMicrotasks();
      native.call('run', {'elapsedMs': 0}, 'expired');
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 3));
      native.call('expire');
      async.flushMicrotasks();
      expect(native.answers['expire'], isNull);
      expect(native.answers['expired'], isFalse);
      // The refresh finishing later changes nothing.
      expired.finishRefresh();
      async.elapse(backgroundRefreshSoftDeadline);

      // Opening the app ends the grant.
      final opening = _App();
      final openingRefresh = opening.refresh();
      detachBackgroundRefresh();
      unawaited(_attach(openingRefresh, nativeCalls));
      async.flushMicrotasks();
      native.call('run', {'elapsedMs': 0}, 'opened');
      async.flushMicrotasks();
      openingRefresh.appOpened();
      async.flushMicrotasks();
      expect(native.answers['opened'], isFalse);
    });
  });

  test('an ineligible or incomplete refresh reports failure', () {
    fakeAsync((async) {
      final outcomes = <BackgroundRefreshOutcome>[];
      for (final app in [
        _App()..signedIn = false,
        _App()..historyComplete = false,
      ]) {
        unawaited(app.refresh().run().then(outcomes.add));
        async.flushMicrotasks();
        if (app.signedIn) app.finishRefresh();
        async.flushMicrotasks();
        expect(app.refreshStarted, app.signedIn);
      }
      expect(outcomes, [
        BackgroundRefreshOutcome.signedOut,
        BackgroundRefreshOutcome.incomplete,
      ]);
    });
  });

  test('a failed preparation or read answers native false', () {
    fakeAsync((async) {
      final native = _Native();
      for (final stage in ['prepare', 'read']) {
        final refresh = BackgroundRefresh(
          prepare: () async =>
              stage == 'prepare' ? throw StateError('no auth') : true,
          refresh: (_) async => throw StateError('read failed'),
        );
        unawaited(_attach(refresh, []));
        async.flushMicrotasks();
        native.call('run', {'elapsedMs': 0}, stage);
        async.flushMicrotasks();
        expect(native.errors[stage], isNull);
        expect(native.answers[stage], isFalse);
      }
    });
  });

  test('the refresh can tell when the run has ended, so it starts no read '
      'for a grant that is gone', () {
    fakeAsync((async) {
      late bool Function() stopped;
      final refreshing = Completer<bool>();
      final refresh = BackgroundRefresh(
        prepare: () async => true,
        refresh: (value) {
          stopped = value;
          return refreshing.future;
        },
      );
      BackgroundRefreshOutcome? outcome;
      unawaited(refresh.run().then((value) => outcome = value));
      async.flushMicrotasks();
      expect(stopped(), isFalse);
      refresh.expire();
      async.flushMicrotasks();
      expect(outcome, BackgroundRefreshOutcome.expired);
      expect(stopped(), isTrue);
      refreshing.complete(true);
      async.flushMicrotasks();
    });
  });

  test('a refresh that finished reads as stopped too', () {
    fakeAsync((async) {
      late bool Function() stopped;
      final refresh = BackgroundRefresh(
        prepare: () async => true,
        refresh: (value) async {
          stopped = value;
          return true;
        },
      );
      BackgroundRefreshOutcome? outcome;
      unawaited(refresh.run().then((value) => outcome = value));
      async.flushMicrotasks();
      expect(outcome, BackgroundRefreshOutcome.completed);
      expect(stopped(), isTrue);
    });
  });
}
