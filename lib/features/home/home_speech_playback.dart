import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'home_conversation.dart';

/// Plays a single response. A newer response or docking cancels both playback
/// and any pending network audio for the previous one.
class HomeSpeechPlayback {
  static const _channel = MethodChannel('buzz/home_speech');
  Completer<void>? _active;
  final playing = ValueNotifier(false);
  bool get hasReply => _active != null;

  Future<void> stop() async {
    final active = _active;
    if (active == null) return;
    _active = null;
    playing.value = false;
    active.complete();
    await _stopNative();
  }

  Future<bool> speak(String text, {HomeNovaSpeech? nova}) async {
    final previous = _active;
    final turn = _active = Completer<void>();
    bool current() => identical(turn, _active);
    if (previous != null) {
      playing.value = false;
      previous.complete();
      await _stopNative();
    }
    if (!current()) return false;
    try {
      if (nova != null) {
        var played = false;
        final pending = BytesBuilder(copy: false);
        Future<void> append() async {
          final bytes = pending.takeBytes();
          final length = bytes.length & ~1;
          if (length != bytes.length) pending.addByte(bytes.last);
          if (length == 0 || !current()) return;
          if (!played && !await _invoke('beginNova')) {
            throw StateError('Nova playback could not start');
          }
          if (!current()) return;
          if (!await _invoke(
            'appendNova',
            Uint8List.sublistView(bytes, 0, length),
          )) {
            throw StateError('Nova playback could not accept audio');
          }
          played = true;
          if (current()) playing.value = true;
        }

        try {
          await for (final chunk in nova(text, turn.future)) {
            if (!current()) return false;
            pending.add(chunk);
            // Start with 40 ms of 24 kHz mono PCM, then batch larger writes.
            if (pending.length >= (played ? 3200 : 1920)) await append();
          }
          if (current() && pending.length >= 2) await append();
          if (!current()) return false;
          if (played) {
            return await _invoke(
              'finishNova',
            ).timeout(const Duration(seconds: 40));
          }
        } catch (_) {
          if (!current()) return false;
          await _stopNative();
        }
        return false;
      }
      if (!current()) return false;
      playing.value = true;
      return await _invoke('speak', text).timeout(const Duration(seconds: 45));
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    } on TimeoutException {
      if (current()) await _stopNative();
      return false;
    } finally {
      if (current()) {
        _active = null;
        playing.value = false;
      }
    }
  }

  static Future<bool> _invoke(String method, [Object? arguments]) async =>
      await _channel.invokeMethod<bool>(method, arguments) ?? false;

  static Future<void> _stopNative() async {
    try {
      await _channel.invokeMethod<void>('stop');
    } on MissingPluginException {
      // This host has no native speech output.
    } on PlatformException {
      // The platform may already have stopped playback.
    }
  }
}
