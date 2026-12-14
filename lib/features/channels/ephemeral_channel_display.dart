import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_hooks/flutter_hooks.dart';

import 'channel.dart';

class EphemeralChannelDisplay {
  final String? detailLabel;
  final String tooltipLabel;

  const EphemeralChannelDisplay({
    required this.detailLabel,
    required this.tooltipLabel,
  });
}

bool isEphemeralChannel(Channel channel) =>
    channel.ttlSeconds != null || channel.ttlDeadline != null;

EphemeralChannelDisplay? ephemeralChannelDisplay(
  Channel channel, {
  DateTime? now,
}) {
  if (!isEphemeralChannel(channel)) return null;

  final deadline = channel.ttlDeadline;
  final remainingSeconds = deadline == null
      ? null
      : ((deadline.millisecondsSinceEpoch -
                    (now ?? clock.now()).millisecondsSinceEpoch) /
                1000)
            .ceil();

  if (remainingSeconds == null) {
    final ttlSeconds = channel.ttlSeconds;
    return EphemeralChannelDisplay(
      detailLabel: ttlSeconds == null ? null : formatCompactTtl(ttlSeconds),
      tooltipLabel: ttlSeconds == null
          ? 'Ephemeral conversation. Cleans up automatically after inactivity.'
          : 'Ephemeral conversation. Cleans up after ${formatVerboseTtl(ttlSeconds)} of inactivity.',
    );
  }

  final compactRemaining = formatCompactRemaining(remainingSeconds);
  final verboseRemaining = formatVerboseRemaining(remainingSeconds);
  final absoluteDeadlineLabel = formatAbsoluteDeadline(deadline!);

  return EphemeralChannelDisplay(
    detailLabel: compactRemaining,
    tooltipLabel: compactRemaining == 'Cleanup due'
        ? 'Ephemeral conversation. Cleanup is due now.'
        : 'Ephemeral conversation. Cleans up $verboseRemaining. Scheduled for $absoluteDeadlineLabel.',
  );
}

/// [ephemeralChannelDisplay] for a widget, rebuilt when a cleanup deadline's
/// countdown labels next change, and on resume while it counts down, since
/// timers can run late across device sleep.
EphemeralChannelDisplay? useEphemeralChannelDisplay(Channel channel) {
  final now = clock.now();
  // The same whole milliseconds the label counts down from.
  final remaining = channel.ttlDeadline == null
      ? null
      : channel.ttlDeadline!.millisecondsSinceEpoch -
            now.millisecondsSinceEpoch;
  final counting = remaining != null && remaining > 0;
  final ticks = useState(0);
  useEffect(() {
    if (!counting) return null;
    final timer = Timer(
      Duration(milliseconds: ephemeralLabelStepMillis(remaining)),
      () => ticks.value++,
    );
    // Shown counting down, so a deadline that passed while asleep still
    // turns to Cleanup due on resume.
    final lifecycle = AppLifecycleListener(onResume: () => ticks.value++);
    return () {
      timer.cancel();
      lifecycle.dispose();
    };
  }, [channel.ttlDeadline, ticks.value, counting]);
  return ephemeralChannelDisplay(channel, now: now);
}

/// The cleanup tooltip label as a listenable that counts down on its own, so
/// a header can show it without rebuilding the page that owns the channel.
/// It follows the same steps and resume rule as [useEphemeralChannelDisplay].
/// Only the iOS native header reads it, so elsewhere it stays null.
ValueListenable<String?> useEphemeralTooltipLabel(Channel channel) {
  final label = useValueNotifier<String?>(null);
  useEffect(() {
    if (defaultTargetPlatform != TargetPlatform.iOS) return null;
    Timer? timer;
    AppLifecycleListener? lifecycle;
    void show() {
      timer?.cancel();
      final now = clock.now();
      label.value = ephemeralChannelDisplay(channel, now: now)?.tooltipLabel;
      final deadline = channel.ttlDeadline;
      final remaining = deadline == null
          ? 0
          : deadline.millisecondsSinceEpoch - now.millisecondsSinceEpoch;
      if (remaining > 0) {
        timer = Timer(
          Duration(milliseconds: ephemeralLabelStepMillis(remaining)),
          show,
        );
        lifecycle ??= AppLifecycleListener(onResume: show);
      } else {
        lifecycle?.dispose();
        lifecycle = null;
      }
    }

    show();
    return () {
      timer?.cancel();
      lifecycle?.dispose();
    };
  }, [channel.ttlDeadline, channel.ttlSeconds]);
  return label;
}

/// Milliseconds from [remainingMillis] until the countdown labels next
/// change: per minute under an hour, per hour under a day, per day beyond.
@visibleForTesting
int ephemeralLabelStepMillis(int remainingMillis) {
  const minute = 60, hour = 60 * 60, day = 60 * 60 * 24;
  // Whole seconds, rounded up as in [ephemeralChannelDisplay].
  final s = (remainingMillis / 1000).ceil();
  // The labels round up, and switch units one second below each boundary
  // ("1 day" to "24 hours", "1 hour" to "60 minutes").
  final next = s >= day
      ? math.max((s - 1) ~/ day * day, day - 1)
      : s >= hour
      ? math.max((s - 1) ~/ hour * hour, hour - 1)
      : (s - 1) ~/ minute * minute;
  return remainingMillis - next * 1000;
}

String formatCompactRemaining(int remainingSeconds) {
  if (remainingSeconds <= 0) return 'Cleanup due';
  if (remainingSeconds <= 60) return '1m left';
  if (remainingSeconds < 60 * 60) {
    return '${math.max(1, (remainingSeconds / 60).ceil())}m left';
  }
  if (remainingSeconds < 60 * 60 * 24) {
    return '${math.max(1, (remainingSeconds / (60 * 60)).ceil())}h left';
  }
  return '${math.max(1, (remainingSeconds / (60 * 60 * 24)).ceil())}d left';
}

String formatVerboseRemaining(int remainingSeconds) {
  if (remainingSeconds <= 0) return 'now';
  if (remainingSeconds <= 60) return 'in 1 minute';
  if (remainingSeconds < 60 * 60) {
    final minutes = math.max(1, (remainingSeconds / 60).ceil());
    return 'in $minutes minute${minutes == 1 ? '' : 's'}';
  }
  if (remainingSeconds < 60 * 60 * 24) {
    final hours = math.max(1, (remainingSeconds / (60 * 60)).ceil());
    return 'in $hours hour${hours == 1 ? '' : 's'}';
  }
  final days = math.max(1, (remainingSeconds / (60 * 60 * 24)).ceil());
  return 'in $days day${days == 1 ? '' : 's'}';
}

String formatCompactTtl(int ttlSeconds) {
  if (ttlSeconds < 60) return '${math.max(1, ttlSeconds)}s TTL';
  if (ttlSeconds < 60 * 60) {
    return '${math.max(1, (ttlSeconds / 60).ceil())}m TTL';
  }
  if (ttlSeconds < 60 * 60 * 24) {
    return '${math.max(1, (ttlSeconds / (60 * 60)).ceil())}h TTL';
  }
  return '${math.max(1, (ttlSeconds / (60 * 60 * 24)).ceil())}d TTL';
}

String formatVerboseTtl(int ttlSeconds) {
  if (ttlSeconds < 60) {
    final seconds = math.max(1, ttlSeconds);
    return '$seconds second${seconds == 1 ? '' : 's'}';
  }
  if (ttlSeconds < 60 * 60) {
    final minutes = math.max(1, (ttlSeconds / 60).ceil());
    return '$minutes minute${minutes == 1 ? '' : 's'}';
  }
  if (ttlSeconds < 60 * 60 * 24) {
    final hours = math.max(1, (ttlSeconds / (60 * 60)).ceil());
    return '$hours hour${hours == 1 ? '' : 's'}';
  }
  final days = math.max(1, (ttlSeconds / (60 * 60 * 24)).ceil());
  return '$days day${days == 1 ? '' : 's'}';
}

String formatAbsoluteDeadline(DateTime deadline) {
  const months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
  final local = deadline.toLocal();
  final hour12 = local.hour % 12 == 0 ? 12 : local.hour % 12;
  final minute = local.minute.toString().padLeft(2, '0');
  final period = local.hour < 12 ? 'AM' : 'PM';
  return '${months[local.month - 1]} ${local.day}, $hour12:$minute $period';
}
