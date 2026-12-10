import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/push/push_bootstrap.dart';
import '../../shared/push/push_bridge.dart';
import 'age_signal_provider.dart';

/// Delay between failed age-gate notification transitions.
const ageSignalPushSnapshotInitialRetryDelay = Duration(seconds: 5);

/// Maximum delay between failed age-gate notification transitions.
const ageSignalPushSnapshotMaximumRetryDelay = Duration(minutes: 5);

/// Exponential retry delay for a zero-based consecutive failure count.
Duration ageSignalPushSnapshotRetryDelay(int failures) {
  final boundedFailures = failures.clamp(0, 6);
  final seconds =
      ageSignalPushSnapshotInitialRetryDelay.inSeconds * (1 << boundedFailures);
  return Duration(
    seconds: seconds.clamp(0, ageSignalPushSnapshotMaximumRetryDelay.inSeconds),
  );
}

/// Waits before retrying a failed age-gate notification transition.
typedef AgeSignalPushSnapshotRetryWait =
    Future<void> Function(Duration duration);

/// Retry wait used by the launch age gate's notification boundary.
final ageSignalPushSnapshotRetryWaitProvider =
    Provider<AgeSignalPushSnapshotRetryWait>((ref) {
      return Future<void>.delayed;
    });

/// Delay between successful maintenance purges while restriction remains active.
const ageRestrictedNotificationMaintenanceDelay = Duration(seconds: 30);

/// Number of delayed purge passes after an initial successful purge.
const ageRestrictedNotificationMaintenancePurgeLimit = 3;

/// Schedules a recheck for interactions donated by stale extensions.
final ageRestrictedNotificationMaintenanceScheduleProvider =
    Provider<VoidCallback Function(VoidCallback)>((ref) {
      if (defaultTargetPlatform != TargetPlatform.iOS) {
        return (_) => () {};
      }
      return (callback) {
        final timer = Timer(
          ageRestrictedNotificationMaintenanceDelay,
          callback,
        );
        return timer.cancel;
      };
    });

/// Starts push normally unless a confirmed age restriction is active.
class AgeSignalPushBootstrap extends HookConsumerWidget {
  /// Creates the production push boundary around [child].
  const AgeSignalPushBootstrap({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(ageSignalProvider);
    return switch (state) {
      AgeSignalState.restricted => _AgeRestrictedPushCleanup(child: child),
      _ => BuzzPushBootstrap(child: child),
    };
  }
}

class _AgeRestrictedPushCleanup extends HookConsumerWidget {
  const _AgeRestrictedPushCleanup({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final waitBeforeRetry = ref.watch(ageSignalPushSnapshotRetryWaitProvider);
    final purgeNotifications = ref.watch(
      ageRestrictedNotificationPurgerProvider,
    );
    final scheduleMaintenancePurge = ref.watch(
      ageRestrictedNotificationMaintenanceScheduleProvider,
    );
    final resumeGeneration = useState(0);
    final purgeRetryGeneration = useState(0);
    final consecutivePurgeFailures = useRef(0);
    final remainingMaintenancePurges = useRef(
      ageRestrictedNotificationMaintenancePurgeLimit,
    );

    useEffect(() {
      final listener = AppLifecycleListener(
        onResume: () {
          remainingMaintenancePurges.value =
              ageRestrictedNotificationMaintenancePurgeLimit;
          resumeGeneration.value += 1;
        },
      );
      return listener.dispose;
    }, const []);

    useEffect(
      () {
        var cancelled = false;
        VoidCallback? cancelMaintenancePurge;
        unawaited(() async {
          try {
            final confirmed = ref
                .read(ageSignalProvider.notifier)
                .takeConfirmedPurge();
            final needsPurge = confirmed == null || !await confirmed;
            if (cancelled) return;
            if (needsPurge) await purgeNotifications();
            consecutivePurgeFailures.value = 0;
            if (!cancelled && remainingMaintenancePurges.value > 0) {
              remainingMaintenancePurges.value -= 1;
              cancelMaintenancePurge = scheduleMaintenancePurge(() {
                if (!cancelled) {
                  purgeRetryGeneration.value += 1;
                }
              });
            }
          } catch (error, stackTrace) {
            reportPushLeaseCleanupError(error, stackTrace);
            final delay = ageSignalPushSnapshotRetryDelay(
              consecutivePurgeFailures.value,
            );
            await waitBeforeRetry(delay);
            if (!cancelled) {
              consecutivePurgeFailures.value += 1;
              purgeRetryGeneration.value += 1;
            }
          }
        }());
        return () {
          cancelled = true;
          cancelMaintenancePurge?.call();
        };
      },
      [
        purgeNotifications,
        scheduleMaintenancePurge,
        waitBeforeRetry,
        resumeGeneration.value,
        purgeRetryGeneration.value,
      ],
    );

    return child;
  }
}
