import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../shared/relay/nostr_models.dart';

/// Carries submitted composer geometry through asynchronous send preparation.
class ComposerSendOrigin {
  static final _zoneKey = Object();

  // Preserve the submitted selection through upload, offline fallback and
  // queued delivery, even if the next composer has a different selection.
  static final _audienceKey = Object();
  static List<String>? get implicitAgents =>
      Zone.current[_audienceKey] as List<String>?;
  static Future<void> withAudience(
    List<String>? agents,
    Future<void> Function() send,
  ) => runZoned(send, zoneValues: {_audienceKey: agents});

  // Let Solo check ordering with the resolved draft and recipient keys
  // before an independent outbox claims a new offline send.
  static final _reserveKey = Object();
  static Future<String> Function(String)? get reserveDraft =>
      Zone.current[_reserveKey] as Future<String> Function(String)?;
  static final _offlineKey = Object();
  static Future<void> Function()? get offlineOutbox =>
      Zone.current[_offlineKey] as Future<void> Function()?;
  static final _claimKey = Object();
  static String? get offlineDraftId => Zone.current[_claimKey] as String?;
  static final _orderedKey = Object();
  static bool get orderedSend => Zone.current[_orderedKey] == true;
  static Future<void> ordered(Future<void> Function() send) =>
      runZoned(send, zoneValues: {_orderedKey: true});

  static final _recoveryKey = Object();
  static bool get behindRecovery => Zone.current[_recoveryKey] == true;
  static final _retryKey = Object();
  static bool get retryingOfflineDraft => Zone.current[_retryKey] == true;
  static Future<void> withOfflineOutbox(
    String id,
    Future<void> Function() enqueue,
    VoidCallback saved,
    Future<void> Function() submit, {
    required bool retry,
    bool behindRecovery = false,
    Future<String> Function(String)? reserve,
  }) => runZoned(
    submit,
    zoneValues: {
      _reserveKey: reserve,
      _retryKey: retry,
      _recoveryKey: behindRecovery,
      _claimKey: id,
      _offlineKey: enqueue,
      _insertionKey: saved,
    },
  );

  static final _rangeKey = Object();
  static List<List<Object>>? get schedulingRanges =>
      Zone.current[_rangeKey] as List<List<Object>>?;

  static final _draftKey = Object();
  static final _mediaKey = Object();
  static String? get mediaFingerprint => Zone.current[_mediaKey] as String?;
  static ({String text, List<Map<String, dynamic>> bindings, String wireText})?
  get draft =>
      Zone.current[_draftKey]
          as ({
            String text,
            List<Map<String, dynamic>> bindings,
            String wireText,
          })?;
  static Future<void> withDraft(
    String text,
    List<Map<String, dynamic>> bindings,
    String wireText,
    Future<void> Function() send, {
    String? mediaFingerprint,
    List<List<Object>>? schedulingRanges,
  }) => runZoned(
    send,
    zoneValues: {
      _mediaKey: mediaFingerprint,
      _rangeKey: schedulingRanges,
      _draftKey: (text: text, bindings: bindings, wireText: wireText),
    },
  );

  static final _insertionKey = Object();

  static final _connectionFallbackKey = Object();

  /// Clears the submitted draft when its optimistic row enters the timeline.
  /// The optional fallback saves text when that send loses its connection.
  static Future<void> uponLocalInsertion(
    VoidCallback inserted,
    Future<void> Function() send, {
    Future<void> Function(NostrEvent?)? connectionFallback,
    Future<String> Function(String)? reserve,
  }) async {
    try {
      await runZoned(
        send,
        zoneValues: {
          _insertionKey: inserted,
          _connectionFallbackKey: connectionFallback,
          _reserveKey: reserve,
        },
      );
    } on _ComposerSendQueued {
      // The draft is now owned by the outbox. Relay acceptance has its own
      // callbacks when the runner delivers the saved event.
    }
  }

  /// Ends a composer submission whose text was saved for later delivery.
  static Never finishQueuedSend() => throw const _ComposerSendQueued();

  /// Saves the exact event if it may have reached the relay, or unsigned text
  /// if the relay session proves it never wrote the event.
  static Future<void>? queueAfterConnectionLoss(NostrEvent? possiblySent) =>
      (Zone.current[_connectionFallbackKey]
              as Future<void> Function(NostrEvent?)?)
          ?.call(possiblySent);

  static void didInsertLocalMessage() =>
      (Zone.current[_insertionKey] as VoidCallback?)?.call();

  /// Captures only geometry; no draft or identity data is retained.
  static Rect? capture(GlobalKey key) {
    final box = key.currentContext?.findRenderObject();
    return box is RenderBox && box.hasSize && box.attached
        ? box.localToGlobal(Offset.zero) & box.size
        : null;
  }

  /// Geometry for this send, isolated from other concurrent submissions.
  static Rect? get current => Zone.current[_zoneKey] as Rect?;

  /// Retains the submitted surface until this send creates its local claim.
  static Future<void> run(Rect? origin, Future<void> Function() send) =>
      runZoned(send, zoneValues: {_zoneKey: origin});
}

final class _ComposerSendQueued implements Exception {
  const _ComposerSendQueued();
}
