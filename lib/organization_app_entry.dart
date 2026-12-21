import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import 'features/onboarding/self_hosted_entry_sheet.dart';
import 'features/pairing/pairing_page.dart';
import 'shared/auth/auth_provider.dart';
import 'shared/community/community.dart';
import 'shared/community/community_provider.dart';
import 'shared/diagnostics/diagnostic_reporter.dart';
import 'shared/hosted/account_identity_store.dart';
import 'shared/hosted/builderlab_account.dart';
import 'shared/hosted/hosted_relay_auth.dart';
import 'shared/hosted/organization_join_failure.dart';
import 'shared/hosted/organization_environment.dart';
import 'shared/hosted/organization_sign_in.dart';
import 'shared/hosted/organization_identity.dart';

/// An internal build's landing: one "Sign in" that goes to the organization's
/// single sign-on, then joins the organization's community.
class OrganizationAppEntry extends HookConsumerWidget {
  const OrganizationAppEntry({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final signIn = ref.watch(organizationSignInProvider)!;
    useListenable(signIn);
    final joining = useState(false);
    final joinFailed = useState<_JoinFailure?>(null);
    // Set by a tap, so restoring a saved session never joins on its own.
    final joinRequested = useRef(false);
    final relay = 'wss://${OrganizationEnvironment.relayHosts.first}';

    Future<void> join() async {
      if (joining.value) return;
      joinRequested.value = false;
      joining.value = true;
      joinFailed.value = null;
      bool current() => context.mounted;
      final entry = ref.read(selfHostedEntryProvider);
      final account = ref.read(organizationAccountProvider)!;
      final storage = ref.read(communityStorageProvider);
      var step = OrganizationJoinStep.identityLookup;
      String? bound;
      // Reports name the request that failed during this attempt, not before.
      account.lastUnavailableCause = null;
      account.lastRejectedRequest = null;
      // Read now: the identity sheet can report after this landing unmounts.
      final reporter = ref.read(diagnosticReporterProvider);
      // A failed session recheck can clear the verified account.
      final session = account.account;
      account.clearAssertedPubkey(session);
      final lookup = RefusalEvidence();
      void report(String cause, {StackTrace? stackTrace, DenialHint? hint}) {
        reporter.reportError(
          OrganizationJoinFailure(
            step: step,
            cause: cause,
            hint: hint,
            subject: session?.subject,
            refusals: step == OrganizationJoinStep.identityLookup
                ? lookup.refusals
                : const [],
            // A first join binds its key at the assertion.
            pubkey: bound ?? account.assertedPubkeyFor(session),
          ),
          stackTrace ?? StackTrace.current,
          operation: DiagnosticOperation.organizationJoin,
        );
        // The identity sheet can retry: its next failure names its own request.
        account.lastUnavailableCause = null;
        account.lastRejectedRequest = null;
      }

      try {
        bound = await lookup.observe(() => organizationBoundPubkey(account));
        if (!current()) return;
        Community community;
        if (bound != null) {
          // The relay admits only the bound key: use this device's copy, or
          // the organization's backup of it. Never offer or create another.
          step = OrganizationJoinStep.communityPrepare;
          try {
            community = await entry.prepare(
              relay: relay,
              name: '',
              savedPubkey: bound,
              isCurrent: current,
            );
          } on AccountIdentityFailure catch (error) {
            if (error != AccountIdentityFailure.absent) rethrow;
            step = OrganizationJoinStep.keyRecovery;
            final nsec = await recoverOrganizationKey(account, bound);
            if (!current()) return;
            if (nsec == null) {
              report(
                account.lastRejectedRequest == null
                    ? 'noMatchingBackup'
                    : OrganizationJoinFailure.rejectedCause(account),
              );
              joinFailed.value = _JoinFailure.notRestored;
              return;
            }
            step = OrganizationJoinStep.communityPrepare;
            community = await entry.prepare(
              relay: relay,
              name: '',
              nsec: nsec,
              isCurrent: current,
            );
          }
        } else {
          step = OrganizationJoinStep.communityPrepare;
          try {
            community = await entry.prepare(
              relay: relay,
              name: '',
              create: true,
              isCurrent: current,
            );
          } on AccountIdentityFailure catch (error) {
            // Saved identities exist: the member picks one or a new key, which
            // the organization binds at its first assertion.
            if (error != AccountIdentityFailure.absent || !context.mounted) {
              rethrow;
            }
            await showSelfHostedEntry(
              context,
              relay: relay,
              name: '',
              onJoinFailed: (error, stackTrace, admitting) {
                step = admitting
                    ? OrganizationJoinStep.admission
                    : OrganizationJoinStep.communityPrepare;
                report(
                  OrganizationJoinFailure.causeOf(error, account),
                  stackTrace: stackTrace,
                );
              },
            );
            return;
          }
        }
        if (!current()) return;
        step = OrganizationJoinStep.admission;
        await ref
            .read(authProvider.notifier)
            .authenticateWithCommunity(community, shouldContinue: current);
        // Admission can return early after cancellation. Check the durable
        // record before retiring the only retry copy of a generated key.
        final saved = await storage.loadAll();
        if (saved.any(
          (item) => item.id == community.id && item.nsec == community.nsec,
        )) {
          await entry.complete(community);
        }
      } catch (error, stackTrace) {
        debugPrint('Organization community entry failed: $error');
        if (context.mounted) {
          final denial =
              step == OrganizationJoinStep.identityLookup &&
                  (error == AccountFailure.denied ||
                      error == AccountFailure.accountSetupRequired)
              ? lookup.lookupDenial(
                  session?.buzzEnabled,
                  setupRequired: error == AccountFailure.accountSetupRequired,
                )
              : null;
          report(
            denial?.cause ?? OrganizationJoinFailure.causeOf(error, account),
            hint: denial?.hint,
            stackTrace: stackTrace,
          );
          joinFailed.value = _JoinFailure.failed;
        }
      } finally {
        if (context.mounted) joining.value = false;
      }
    }

    // This landing shows only without the organization's community, so the
    // member has signed out: end the session rather than reuse it.
    useEffect(() {
      unawaited(signIn.signOut());
      return null;
    }, [signIn]);

    useEffect(() {
      if (joinRequested.value &&
          signIn.status == OrganizationSessionStatus.signedIn) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (context.mounted) unawaited(join());
        });
      }
      if (signIn.status == OrganizationSessionStatus.signedOut) {
        joinRequested.value = false;
      }
      return null;
    }, [signIn.status]);

    final busy =
        joining.value ||
        signIn.status == OrganizationSessionStatus.checking ||
        signIn.status == OrganizationSessionStatus.signingIn;
    final status =
        switch (joinFailed.value) {
          _JoinFailure.failed =>
            'Couldn’t connect to your organization. Try again.',
          _JoinFailure.notRestored =>
            'Couldn’t restore your organization identity on this device. '
                'Sign in on a device that has it, then try again.',
          null => null,
        } ??
        switch (signIn.failureCode) {
          null => null,
          final code => 'Couldn’t sign in ($code). ${signIn.failureAdvice}',
        };

    return PairingPage(
      connectionLanding: true,
      showConnectionOptions: false,
      accountStatus: status,
      signInBusy: busy,
      onSignIn: () {
        if (signIn.status == OrganizationSessionStatus.signedIn) {
          unawaited(join());
          return;
        }
        joinRequested.value = true;
        joinFailed.value = null;
        unawaited(signIn.signIn());
      },
    );
  }
}

enum _JoinFailure { failed, notRestored }
