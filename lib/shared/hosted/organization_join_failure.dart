import 'dart:async';

import 'account_identity_store.dart';
import 'builderlab_account.dart';
import 'self_hosted_entry.dart';

/// The step of joining an organization's community, after its single
/// sign-on, that failed.
enum OrganizationJoinStep {
  /// Reading which key the account is bound to.
  identityLookup,

  /// Recovering the bound key from the organization's backups.
  keyRecovery,

  /// Resolving the key and checking it with the relay, which needs the
  /// account's relay assertion.
  communityPrepare,

  /// Admitting and saving the checked community.
  admission,
}

/// A failed organization join, reported so a developer can find it by the
/// member who hit it. The landing still shows only its usual message.
///
/// [cause] comes from a fixed vocabulary, never server or socket text, for
/// example `account.unavailable.unreachable`, `account.rejected.http404`,
/// `relay.authRefused` or `relay.closed1008`.
class OrganizationJoinFailure implements Exception {
  OrganizationJoinFailure({
    required this.step,
    required this.cause,
    this.hint,
    this.pubkey,
    this.subject,
    this.refusals = const [],
  });

  final OrganizationJoinStep step;
  final String cause;
  final DenialHint? hint;

  /// The verified account at the start of this join.
  final String? subject;
  final List<IdentityRefusal> refusals;

  /// The key the account is bound to, when the lookup got that far.
  final String? pubkey;

  @override
  String toString() => 'OrganizationJoinFailure(${step.name}, $cause)';

  /// The cause of [error], read from what the request that failed recorded:
  /// [account]'s last unavailable cause or rejected status for an account
  /// request, or the socket's failure for the relay check. Callers clear
  /// [BuilderlabAccountClient.lastUnavailableCause] and
  /// [BuilderlabAccountClient.lastRejectedRequest] before the join.
  static String causeOf(Object error, BuilderlabAccountClient account) =>
      switch (error) {
        AccountFailure.unavailable =>
          'account.unavailable.${account.lastUnavailableCause ?? 'unknown'}',
        AccountFailure.rejected => rejectedCause(account),
        AccountFailure() => 'account.${error.name}',
        AccountIdentityFailure() => 'identity.${error.name}',
        RelayEntryRefused(:final failure?) => 'relay.${failure.name}',
        RelayEntryRefused(:final closeCode?) => 'relay.closed$closeCode',
        RelayEntryRefused() => 'relay.closed',
        TimeoutException() => 'timedOut',
        _ => 'other.${error.runtimeType}',
      };

  /// The status (and conflict reason) of the account request that was
  /// refused, as recorded in [BuilderlabAccountClient.lastRejectedRequest].
  static String rejectedCause(BuilderlabAccountClient account) =>
      switch (account.lastRejectedRequest) {
        (status: final status, reason: final reason?, path: _) =>
          'account.rejected.http$status.$reason',
        (status: final status, reason: null, path: _) =>
          'account.rejected.http$status',
        null => 'account.rejected',
      };
}
