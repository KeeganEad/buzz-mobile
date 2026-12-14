import 'dart:async';

import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/shared/push/push_wake_resolver.dart';
import 'package:buzz/shared/read_state/read_state_manager.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_client.dart';
import 'package:buzz/shared/relay/relay_provider.dart';

/// Runs every test file as a push-capable build, so a plain `flutter test`
/// needs no `--dart-define=BUZZ_PUSH_GATEWAY_URL`. Tests of a build without a
/// gateway set [Env.debugPushGatewayUrlOverride] to `''` themselves.
/// Activity signature checks, read-state decrypts, `/buzz/v1` response
/// decodes and the parsing and signature checks of the push catch-up run in
/// place, so fake time can deliver them.
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  Env.debugPushGatewayUrlOverride = 'https://push.example';
  debugRunActivityChecks = (checks) async => checks();
  debugRunReadStateDecrypts = (decrypts) async => decrypts();
  debugRunBuzzV1Decode = _inPlace;
  debugRunPushCatchUpWork = _inPlace;
  await testMain();
}

Future<T> _inPlace<T>(T Function() work) async => work();
