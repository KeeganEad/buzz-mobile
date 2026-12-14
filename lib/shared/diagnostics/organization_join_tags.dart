import 'package:sentry_flutter/sentry_flutter.dart';

import '../hosted/organization_join_failure.dart';

/// Says which step of an organization join failed and why, on a report whose
/// error is an [OrganizationJoinFailure], and names the member it is about.
///
/// The join runs before its community is active, so no member is set yet:
/// the report's user is the account's bound key when known, the same form
/// as every other report's member.
abstract final class OrganizationJoinTags {
  /// Tag naming the [OrganizationJoinStep].
  static const stepTag = 'join.step';

  /// Tag naming the cause, from [OrganizationJoinFailure.cause].
  static const causeTag = 'join.cause';

  static const tags = {stepTag, causeTag};

  /// Adds the tags and user to [event], and splits its issue by step and
  /// cause, so an unreachable relay and a missing backup are not one issue.
  /// Other events pass unchanged.
  static SentryEvent apply(SentryEvent event) {
    final failure = event.throwable;
    if (failure is! OrganizationJoinFailure) return event;
    final step = failure.step.name;
    event.tags = {...?event.tags, stepTag: step, causeTag: failure.cause};
    if (failure.pubkey case final pubkey?) event.user = SentryUser(id: pubkey);
    event.fingerprint = [
      SentryEvent.defaultFingerprint,
      '$stepTag:$step',
      '$causeTag:${failure.cause}',
    ];
    return event;
  }
}
