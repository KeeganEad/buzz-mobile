import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:record/record.dart';

import '../../shared/audio/voice_note_recorder.dart';
import '../../shared/transcription/device_transcription.dart';

enum HomeVoicePhase { idle, preparing, listening, recognizing }

final homeVoiceRecorderFactoryProvider = Provider<VoiceNoteRecorder Function()>(
  (ref) =>
      () => DeviceVoiceNoteRecorder(
        levelFloor: 0,
        recordConfig: const RecordConfig(
          bitRate: 96000,
          numChannels: 1,
          autoGain: true,
          echoCancel: true,
          noiseSuppress: true,
          iosConfig: IosRecordConfig(
            allowHapticsAndSystemSoundsDuringRecording: true,
          ),
        ),
      ),
);

class HomeVoiceUnavailable implements Exception {}

class HomeVoiceCapture extends ValueNotifier<HomeVoicePhase> {
  HomeVoiceCapture(this._speech, this._recorder) : super(HomeVoicePhase.idle);

  final DeviceTranscription Function() _speech;
  final VoiceNoteRecorder Function() _recorder;
  final audioLevel = ValueNotifier(0.0);
  _Capture? _active;
  bool _disposed = false;

  Future<String?> start({bool followUp = false}) async {
    if (_active != null) return null;
    final capture = _Capture(_speech());
    _active = capture;
    value = HomeVoicePhase.preparing;
    String? text;
    try {
      bool available;
      try {
        available = await capture.speech.isAvailable();
      } on MissingPluginException {
        available = false;
      }
      if (capture.cancelled) return null;
      if (!available) throw HomeVoiceUnavailable();
      await capture.speech.prepare().timeout(const Duration(minutes: 2));
      if (capture.cancelled) return null;

      final recorder = capture.recorder = _recorder();
      await recorder.start();
      if (capture.cancelled) return null;
      value = HomeVoicePhase.listening;
      final heard = await _waitForSpeechPause(
        recorder,
        capture,
        followUp: followUp,
      );
      if (capture.cancelled) return null;
      if (!heard) {
        await recorder.cancel();
        return null;
      }

      value = HomeVoicePhase.recognizing;
      final recording = await recorder.stop();
      capture.path = recording.file.path;
      if (capture.cancelled) return null;
      text = await capture.speech
          .transcribe(recording.file.path)
          .timeout(const Duration(seconds: 65));
    } catch (_) {
      if (capture.cancelled) return null;
      rethrow;
    } finally {
      await capture.cleanup();
      _active = null;
      if (!_disposed) {
        audioLevel.value = 0;
        value = HomeVoicePhase.idle;
      }
    }
    return capture.cancelled ? null : text;
  }

  Future<bool> _waitForSpeechPause(
    VoiceNoteRecorder recorder,
    _Capture capture, {
    required bool followUp,
  }) async {
    var floor = .015;
    var peak = 0.0;
    var voicedSamples = 0;
    // Even when the meter never crosses the threshold, let the recognizer
    // hear the clip. Quiet speech can be intelligible below the meter floor.
    var passiveTimeout = false;
    var timer = Timer(Duration(seconds: followUp ? 6 : 8), () {
      passiveTimeout = followUp;
      capture.finish();
    });
    final levels = recorder.levels.listen((level) {
      if (_disposed || capture.cancelled) return;
      audioLevel.value = level;
      peak *= .995;
      final threshold = math.max(
        .032,
        math.max(floor * 1.25 + .005, peak * .20),
      );
      if (level <= threshold) {
        floor = level < floor ? level : floor + (level - floor) * .01;
        return;
      }
      peak = math.max(peak, level);
      timer.cancel();
      // At 80 ms per sample, give short and quiet utterances more
      // headroom. Every new syllable restarts the full pause.
      if (level >= .06) voicedSamples++;
      final pause = voicedSamples >= 4 ? 600 : 850;
      timer = Timer(Duration(milliseconds: pause), capture.finish);
    });
    try {
      await capture.finished.future.timeout(
        const Duration(seconds: 20),
        onTimeout: () {},
      );
    } finally {
      timer.cancel();
      unawaited(levels.cancel());
    }
    return !passiveTimeout;
  }

  void finish() {
    if (value == HomeVoicePhase.listening) _active?.finish();
  }

  void cancel() {
    final capture = _active;
    if (capture == null || capture.cancelled) return;
    capture.cancelled = true;
    capture.finish();
    unawaited(_ignoreCleanupError(capture.speech.cancel));
    if (capture.recorder case final recorder?) {
      unawaited(_ignoreCleanupError(recorder.cancel));
    }
  }

  @override
  void dispose() {
    _disposed = true;
    cancel();
    audioLevel.dispose();
    super.dispose();
  }
}

class _Capture {
  _Capture(this.speech);

  final DeviceTranscription speech;
  final finished = Completer<void>();
  VoiceNoteRecorder? recorder;
  String? path;
  bool cancelled = false;

  void finish() {
    if (!finished.isCompleted) finished.complete();
  }

  Future<void> cleanup() async {
    await _ignoreCleanupError(speech.cancel);
    if (recorder case final recorder?) {
      await _ignoreCleanupError(recorder.dispose);
    }
    if (path case final path?) {
      unawaited(deleteDroppedVoiceNoteRecording(path));
    }
  }
}

Future<void> _ignoreCleanupError(Future<void> Function() cleanup) async {
  try {
    await cleanup();
  } catch (_) {
    // The platform service may already be unavailable during teardown.
  }
}
