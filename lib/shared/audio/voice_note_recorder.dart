import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';

/// A finalized local voice-note recording and its presentation metadata.
@immutable
class VoiceNoteRecording {
  const VoiceNoteRecording({
    required this.file,
    required this.duration,
    required this.waveform,
  });

  final XFile file;
  final Duration duration;
  final List<double> waveform;
}

/// Records one voice note and owns its native lifecycle.
abstract interface class VoiceNoteRecorder {
  Stream<double> get levels;

  Future<void> start();

  Future<VoiceNoteRecording> stop();

  Future<void> cancel();

  Future<void> dispose();
}

/// Provider for creating independently owned voice-note recorders.
final voiceNoteRecorderFactoryProvider = Provider<VoiceNoteRecorder Function()>(
  (ref) => DeviceVoiceNoteRecorder.new,
);

/// Injectable native recorder contract used by [DeviceVoiceNoteRecorder].
abstract interface class VoiceNoteRecorderBackend {
  Future<bool> hasPermission();

  Future<void> start(RecordConfig config, {required String path});

  Stream<Amplitude> onAmplitudeChanged(Duration interval);

  Future<String?> stop();

  Future<void> cancel();

  Future<void> dispose();
}

class _DeviceVoiceNoteRecorderBackend implements VoiceNoteRecorderBackend {
  final AudioRecorder _recorder = AudioRecorder();

  @override
  Future<bool> hasPermission() => _recorder.hasPermission();

  @override
  Future<void> start(RecordConfig config, {required String path}) =>
      _recorder.start(config, path: path);

  @override
  Stream<Amplitude> onAmplitudeChanged(Duration interval) =>
      _recorder.onAmplitudeChanged(interval);

  @override
  Future<String?> stop() => _recorder.stop();

  @override
  Future<void> cancel() => _recorder.cancel();

  @override
  Future<void> dispose() => _recorder.dispose();
}

/// Device-backed [VoiceNoteRecorder] with cancellation-safe lifecycle fences.
class DeviceVoiceNoteRecorder implements VoiceNoteRecorder {
  DeviceVoiceNoteRecorder({
    VoiceNoteRecorderBackend? backend,
    Future<Directory> Function()? temporaryDirectory,
    this.recordConfig = const RecordConfig(
      encoder: AudioEncoder.aacLc,
      bitRate: 96000,
      sampleRate: 44100,
      numChannels: 1,
      autoGain: true,
      echoCancel: true,
      noiseSuppress: true,
    ),
    this.fileExtension = 'm4a',
    this.levelFloor = .04,
  }) : _recorder = backend ?? _DeviceVoiceNoteRecorderBackend(),
       _temporaryDirectory = temporaryDirectory ?? getTemporaryDirectory;

  final RecordConfig recordConfig;
  final String fileExtension;
  final double levelFloor;
  final VoiceNoteRecorderBackend _recorder;
  final Future<Directory> Function() _temporaryDirectory;
  final StreamController<double> _levels = StreamController.broadcast();
  final List<double> _samples = [];
  StreamSubscription<Amplitude>? _amplitudeSubscription;
  Future<void>? _startup;
  Future<void>? _terminalOperation;
  DateTime? _startedAt;
  String? _path;
  int _lifecycleGeneration = 0;
  bool _nativeStarted = false;
  bool _nativeEnded = false;
  bool _finished = false;
  bool _disposed = false;

  @override
  Stream<double> get levels => _levels.stream;

  void _ensureStartupActive(int generation) {
    if (_disposed || _finished || generation != _lifecycleGeneration) {
      throw StateError('Voice note recording was cancelled.');
    }
  }

  @override
  Future<void> start() {
    if (_startup != null || _nativeStarted || _finished || _disposed) {
      return Future.error(
        StateError('Voice note recording cannot be started.'),
      );
    }
    final generation = ++_lifecycleGeneration;
    final startup = _start(generation);
    _startup = startup;
    return startup.whenComplete(() {
      if (identical(_startup, startup)) _startup = null;
    });
  }

  Future<void> _start(int generation) async {
    final hasPermission = await _recorder.hasPermission();
    _ensureStartupActive(generation);
    if (!hasPermission) {
      throw StateError('Microphone access is required to record a voice note.');
    }
    final directory = await _temporaryDirectory();
    _ensureStartupActive(generation);
    final path =
        '${directory.path}${Platform.pathSeparator}'
        'voice-note-${DateTime.now().microsecondsSinceEpoch}.$fileExtension';
    await _recorder.start(recordConfig, path: path);
    _nativeStarted = true;
    _ensureStartupActive(generation);
    _path = path;
    _startedAt = DateTime.now();
    _ensureStartupActive(generation);
    _amplitudeSubscription = _recorder
        .onAmplitudeChanged(const Duration(milliseconds: 80))
        .listen((amplitude) {
          final normalized =
              (math
                          .pow(10, amplitude.current.clamp(-60.0, 0.0) / 20)
                          .toDouble() *
                      4)
                  .clamp(levelFloor, 1.0);
          _samples.add(normalized.clamp(.04, 1.0));
          if (!_levels.isClosed) _levels.add(normalized);
        });
  }

  @override
  Future<VoiceNoteRecording> stop() {
    if (_finished || !_nativeStarted || _nativeEnded) {
      return Future.error(StateError('Voice note recording is not active.'));
    }
    _finished = true;
    _lifecycleGeneration += 1;
    final operation = _stop();
    final terminalOperation = operation.then<void>((_) {}, onError: (_, _) {});
    _terminalOperation = terminalOperation;
    return operation.whenComplete(() {
      if (identical(_terminalOperation, terminalOperation)) {
        _terminalOperation = null;
      }
    });
  }

  Future<VoiceNoteRecording> _stop() async {
    await _amplitudeSubscription?.cancel();
    final recordedPath = await _recorder.stop() ?? _path;
    _nativeEnded = true;
    if (recordedPath == null || recordedPath.isEmpty) {
      throw StateError('Buzz could not finish the voice note.');
    }
    final startedAt = _startedAt;
    final duration = startedAt == null
        ? Duration.zero
        : DateTime.now().difference(startedAt);
    return VoiceNoteRecording(
      file: XFile(recordedPath, mimeType: 'audio/mp4'),
      duration: duration,
      waveform: List.unmodifiable(_samples),
    );
  }

  @override
  Future<void> cancel() {
    final activeTerminalOperation = _terminalOperation;
    if (activeTerminalOperation != null) return activeTerminalOperation;
    if (_finished) return Future.value();
    _finished = true;
    _lifecycleGeneration += 1;
    final operation = _cancel();
    _terminalOperation = operation;
    return operation.whenComplete(() {
      if (identical(_terminalOperation, operation)) _terminalOperation = null;
    });
  }

  Future<void> _cancel() async {
    try {
      await _startup;
    } catch (_) {
      // A cancellation fence intentionally rejects stale startup work.
    }
    await _amplitudeSubscription?.cancel();
    if (_nativeStarted && !_nativeEnded) {
      await _recorder.cancel();
      _nativeEnded = true;
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _lifecycleGeneration += 1;
    final terminalOperation =
        _terminalOperation ?? (!_finished ? cancel() : null);
    if (terminalOperation != null) {
      try {
        await terminalOperation;
      } catch (_) {
        // Disposal still owns backend release when a terminal operation fails.
      }
    }
    try {
      await _startup;
    } catch (_) {
      // Startup may reject because disposal invalidated its generation.
    }
    await _amplitudeSubscription?.cancel();
    if (_nativeStarted && !_nativeEnded) {
      await _recorder.cancel();
      _nativeEnded = true;
    }
    await _recorder.dispose();
    await _levels.close();
  }
}

/// Best-effort deletion for a finalized temporary recording that is no longer needed.
Future<void> deleteDroppedVoiceNoteRecording(String path) async {
  try {
    final file = File(path);
    if (await file.exists()) await file.delete();
  } catch (_) {
    // Best-effort cleanup must not escape an already unmounted recorder.
  }
}
