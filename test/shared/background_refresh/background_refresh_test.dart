import 'dart:async';

import 'package:buzz/shared/background_refresh/background_refresh.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// The app's side of one background refresh, with the relay and providers
/// replaced by what each step answers.
class _App {
  var signedIn = true;
  var connects = true;
  var historyComplete = true;
  final connectTimeouts = <Duration>[];
  final holds = <Duration>[];
  var releases = 0;
  var refreshStarted = false;
  final _refreshDone = Completer<bool>();

  void finishRefresh() => _refreshDone.complete(historyComplete);

  BackgroundRefresh refresh() => BackgroundRefresh(
    holdSession: (maxHold) {
      holds.add(maxHold);
      return ({disconnect = false}) => releases++;
    },
    prepare: () async => signedIn,
    connect: (timeout) async {
      connectTimeouts.add(timeout);
      return connects;
    },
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
      'deadline, when iOS expires the task or when the app opens, and always '
      'lets go of the session', () {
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
      expect(app.connectTimeouts, [backgroundRefreshSoftDeadline]);
      expect(app.holds, [backgroundRefreshSoftDeadline]);
      expect(native.answers, isEmpty, reason: 'still refreshing');
      app.finishRefresh();
      async.flushMicrotasks();
      expect(native.answers['run'], isTrue);
      expect(app.releases, 1);

      // Time already spent before Dart attached counts against the deadline,
      // and a refresh that is not done by then reports failure.
      final slow = _App();
      detachBackgroundRefresh();
      unawaited(_attach(slow.refresh(), nativeCalls));
      async.flushMicrotasks();
      native.call('run', {'elapsedMs': 20000}, 'slow');
      async.flushMicrotasks();
      expect(slow.holds, [const Duration(seconds: 5)]);
      expect(slow.connectTimeouts, [const Duration(seconds: 5)]);
      async.elapse(const Duration(seconds: 4));
      expect(native.answers, isNot(contains('slow')));
      async.elapse(const Duration(seconds: 1));
      async.flushMicrotasks();
      expect(native.answers['slow'], isFalse);
      expect(slow.releases, 1);

      // iOS ends the task early: Dart stops at once, though the refresh is
      // still going, and the session is released.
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
      expect(expired.releases, 1);
      // The refresh finishing later changes nothing.
      expired.finishRefresh();
      async.elapse(backgroundRefreshSoftDeadline);
      expect(expired.releases, 1);

      // The app opens: Dart stops at once and reports failure, and lets go
      // of the session after the open's own handlers have run, not inside
      // them.
      final opening = _App();
      final openingRefresh = opening.refresh();
      detachBackgroundRefresh();
      unawaited(_attach(openingRefresh, nativeCalls));
      async.flushMicrotasks();
      native.call('run', {'elapsedMs': 0}, 'opened');
      async.flushMicrotasks();
      openingRefresh.appOpened();
      expect(opening.releases, 0);
      async.flushMicrotasks();
      expect(native.answers['opened'], isFalse);
      expect(opening.releases, 1);
    });
  });

  test('a refresh with nothing to do, or no relay, reports failure, and '
      'only a run with something to refresh holds the session', () {
    fakeAsync((async) {
      final outcomes = <BackgroundRefreshOutcome>[];
      for (final app in [
        _App()..signedIn = false,
        _App()..connects = false,
        _App()..historyComplete = false,
      ]) {
        unawaited(app.refresh().run().then(outcomes.add));
        async.flushMicrotasks();
        if (app.signedIn && app.connects) app.finishRefresh();
        async.flushMicrotasks();
        expect(app.holds, hasLength(app.signedIn ? 1 : 0));
        expect(app.releases, app.signedIn ? 1 : 0);
        expect(app.refreshStarted, app.signedIn && app.connects);
      }
      expect(outcomes, [
        BackgroundRefreshOutcome.signedOut,
        BackgroundRefreshOutcome.unreachable,
        BackgroundRefreshOutcome.incomplete,
      ]);
    });
  });

  test('a refresh that throws, before or after it holds the session, answers '
      'native false rather than an error, with the session released', () {
    fakeAsync((async) {
      final native = _Native();
      var releases = 0;
      for (final stage in ['prepare', 'connect']) {
        final refresh = BackgroundRefresh(
          holdSession: (_) =>
              ({disconnect = false}) => releases++,
          prepare: () async =>
              stage == 'prepare' ? throw StateError('no auth') : true,
          connect: (_) async => throw StateError('no socket'),
          refresh: (_) async => true,
        );
        unawaited(_attach(refresh, []));
        async.flushMicrotasks();
        native.call('run', {'elapsedMs': 0}, stage);
        async.flushMicrotasks();
        expect(native.errors[stage], isNull);
        expect(native.answers[stage], isFalse);
      }
      expect(releases, 1);
    });
  });

  test('a refresh stopped while a stage is waiting starts no later stage, '
      'so nothing connects after the session is let go', () {
    fakeAsync((async) {
      for (final stopIn in ['prepare', 'connect']) {
        final prepared = Completer<bool>();
        final connected = Completer<bool>();
        final stages = <String>[];
        final refresh = BackgroundRefresh(
          holdSession: (_) =>
              ({disconnect = false}) => stages.add('release'),
          prepare: () {
            stages.add('prepare');
            return prepared.future;
          },
          connect: (_) {
            stages.add('connect');
            return connected.future;
          },
          refresh: (_) async {
            stages.add('refresh');
            return true;
          },
        );
        BackgroundRefreshOutcome? outcome;
        unawaited(refresh.run().then((value) => outcome = value));
        async.flushMicrotasks();
        if (stopIn == 'connect') {
          prepared.complete(true);
          async.flushMicrotasks();
        }
        refresh.expire();
        async.flushMicrotasks();
        expect(outcome, BackgroundRefreshOutcome.expired);
        if (stopIn == 'prepare') prepared.complete(true);
        connected.complete(true);
        async.flushMicrotasks();
        expect(stages, [
          'prepare',
          if (stopIn == 'connect') ...['connect', 'release'],
        ], reason: 'stopped in $stopIn');
      }
    });
  });

  test('the refresh can tell when the run has ended, so it starts no read '
      'for a grant that is gone', () {
    fakeAsync((async) {
      late bool Function() stopped;
      final refreshing = Completer<bool>();
      final refresh = BackgroundRefresh(
        holdSession: (_) => ({disconnect = false}) {},
        prepare: () async => true,
        connect: (_) async => true,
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
        holdSession: (_) => ({disconnect = false}) {},
        prepare: () async => true,
        connect: (_) async => true,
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
