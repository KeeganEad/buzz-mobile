import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../community/community.dart';
import '../community/community_provider.dart';
import '../relay/relay_provider.dart';
import '../settings/name_preference.dart';
import '../verified_profiles/verified_profile_directory.dart';
import 'push_bridge.dart';

/// How long the exporter waits for related confirmations to settle before it
/// shares them. Confirmations arrive in bursts, one batch after another.
const verifiedNamesPushExportDebounce = Duration(seconds: 1);

/// How much newer a subject's confirmation must be than the one the
/// extension holds before it is sent on its own. The extension shows a name
/// for 24 hours after its confirmation, and a reread confirms a whole batch
/// at once, so renewing at most hourly keeps names showing without
/// rewriting them on every reread. A name the extension hides, waiting for a
/// confirmation, goes out with the next one.
const verifiedNamesPushRenewal = Duration(hours: 1);

/// One write to the notification extension: [export], confirmed for the
/// community [communityId] at [relayUrl], signed in as [account] under the
/// extension's [notificationSessionId]. [fullNames] is the device's "Show
/// people by" choice ([showFullNamesProvider]): the extension shows each
/// head's full name, falling back to its display name, when it is true. It
/// carries no key, so it can go to a worker isolate.
typedef VerifiedNamesPushRequest = ({
  String communityId,
  String relayUrl,
  String account,
  String notificationSessionId,
  bool fullNames,
  VerifiedProfileExport export,
});

/// The `verifiedNames` snapshot section for [request].
///
/// Times are Unix milliseconds. Each entry carries the time the relay
/// confirmed it; a subject left out means no new information. A disabled
/// export carries no authority and no entries.
Map<String, Object?> verifiedNamesPushPayload(
  VerifiedNamesPushRequest request,
) => {
  'section': 'verifiedNames',
  'communityId': request.communityId,
  'notificationSessionId': request.notificationSessionId,
  'relayUrl': request.relayUrl,
  'account': request.account,
  'discoveryOrigin': request.export.discoveryOrigin,
  'authority': request.export.authority,
  'authorityConfirmedAt': request.export.authorityConfirmedAt,
  'disabled': request.export.disabled,
  'fullNames': request.fullNames,
  'heads': [
    for (final confirmation in request.export.confirmations)
      if (confirmation.head case final head?)
        {'event': head.toJson(), 'confirmedAt': confirmation.confirmedAt},
  ],
  'absent': [
    for (final confirmation in request.export.confirmations)
      if (confirmation.head == null)
        {
          'pubkey': confirmation.pubkey,
          'confirmedAt': confirmation.confirmedAt,
        },
  ],
};

/// [verifiedNamesPushPayload] as UTF-8 JSON, the frame the extension reads.
///
/// It lists up to [verifiedProfileExportLimit] signed heads of up to 4,096
/// units each, and JSON spends up to six bytes on a unit, so a frame can reach
/// about 6.5 MB: production builds it on a worker isolate.
Uint8List verifiedNamesPushFrame(VerifiedNamesPushRequest request) =>
    utf8.encode(jsonEncode(verifiedNamesPushPayload(request)));

/// Identifies what [request]'s [verifiedNamesPushPayload] says, without
/// building or encoding it, so checking an unchanged export encodes no head.
///
/// It leaves out the times. The extension measures each name's age from that
/// name's own confirmation, and a newer confirmation of the same signer
/// changes nothing there, so newer times alone wait for a renewal
/// ([verifiedNamesPushRenewal]). Every head an export lists is proven, so its
/// id commits to everything in it but its signature, which is included too.
/// Heads and absences are listed in the payload's order. At most
/// [verifiedProfileExportLimit] fixed-size entries after the scalars.
String verifiedNamesPushFingerprint(VerifiedNamesPushRequest request) {
  final export = request.export;
  final fingerprint = StringBuffer(
    jsonEncode([
      request.communityId,
      request.notificationSessionId,
      request.relayUrl,
      request.account,
      request.fullNames,
      export.discoveryOrigin,
      export.authority,
    ]),
  );
  for (final confirmation in export.confirmations) {
    if (confirmation.head case final head?) {
      fingerprint.write('\n+${head.id} ${head.sig}');
    }
  }
  for (final confirmation in export.confirmations) {
    if (confirmation.head == null) {
      fingerprint.write('\n-${confirmation.pubkey}');
    }
  }
  return fingerprint.toString();
}

/// Builds one [verifiedNamesPushFrame].
typedef VerifiedNamesPushEncoder =
    Future<Uint8List> Function(VerifiedNamesPushRequest request);

/// Production builds each frame on a worker isolate, so a large export never
/// stalls the UI isolate. Tests build it in place, under fake time.
final verifiedNamesPushEncoderProvider = Provider<VerifiedNamesPushEncoder>(
  (ref) => _encodeOnWorker,
);

Future<Uint8List> _encodeOnWorker(VerifiedNamesPushRequest request) =>
    Isolate.run(() => verifiedNamesPushFrame(request));

/// Sends one [verifiedNamesPushFrame] to the notification extension.
typedef VerifiedNamesPushWriter = Future<void> Function(Uint8List frame);

final verifiedNamesPushWriterProvider = Provider<VerifiedNamesPushWriter>(
  (ref) => shareVerifiedNamesWithNotifications,
);

typedef _Target = ({
  Community community,
  RelayConfig config,
  String account,
  String session,
});

/// One write: what it carries, the signer it tells the extension about, the
/// last observation it accounts for, and its fingerprint when it carries the
/// current names.
typedef _Plan = ({
  VerifiedNamesPushRequest request,
  String? authority,
  int through,
  String? fingerprint,
});

/// What the extension holds for one subject after a frame with names: the
/// head's id (null for a confirmed absence), its confirmation time, and
/// whether the extension hides it. It hides a head that replaced another
/// without a later confirmation, until one arrives.
typedef _SentName = ({String? head, int confirmedAt, bool hidden});

/// The last frame with names the extension received for a community: its
/// fingerprint, and what it holds for each subject in it.
typedef _Sent = ({String fingerprint, Map<String, _SentName> names});

/// What a farewell knows of the sign-in it writes to: the signer
/// observations it has not received, whether it was told a signer and which,
/// the last frame with names it received, and the latest observation
/// accounted for.
typedef _FarewellState = ({
  List<(int, VerifiedProfileExport)> seen,
  bool told,
  String? last,
  _Sent? sent,
  int through,
});

/// A farewell whose write failed, sent again ahead of the next share or the
/// next farewell to its community, whichever comes first.
typedef _Retry = ({
  _Target leaving,
  VerifiedProfileExport? export,
  _FarewellState state,
});

/// The notification sign-in a target's facts belong to.
String _binding(Community community, String session) =>
    '${community.id}\n$session';

/// The next write the extension needs for [export], or null when it is up to
/// date. [seen] are the signer observations since the last write, oldest
/// first. [told] says whether a signer was sent, [last] which one (null when
/// off), and [sent] the last frame with names. [through] is the latest
/// observation [export] accounts for.
_Plan? _nextWrite(
  VerifiedNamesPushRequest Function(VerifiedProfileExport export) requestFor,
  VerifiedProfileExport? export, {
  required List<(int, VerifiedProfileExport)> seen,
  required bool told,
  required String? last,
  required _Sent? sent,
  required int through,
}) {
  (int, VerifiedProfileExport)? latestDiffering(
    bool Function(String? authority) differs,
  ) {
    for (final entry in seen.reversed) {
      if (differs(entry.$2.authority)) return entry;
    }
    return null;
  }

  if (export == null) {
    // Discovery is unavailable: deliver a signer change or disable already
    // confirmed, but add no fact.
    final pending = latestDiffering((a) => !told || a != last);
    if (pending == null) return null;
    return (
      request: requestFor(pending.$2),
      authority: pending.$2.authority,
      through: pending.$1,
      fingerprint: null,
    );
  }
  // The extension drops names only when the signer it last heard of
  // changes, so a change that reverted before this send goes out first.
  if (!told || last == export.authority) {
    final reset = latestDiffering((a) => a != export.authority);
    if (reset != null) {
      return (
        request: requestFor(reset.$2),
        authority: reset.$2.authority,
        through: reset.$1,
        fingerprint: null,
      );
    }
  }
  // Compared before anything is built, so an unchanged export encodes no
  // head. Newer times alone wait for a renewal.
  final request = requestFor(export);
  final fingerprint = verifiedNamesPushFingerprint(request);
  if (sent != null &&
      sent.fingerprint == fingerprint &&
      !_renews(export, sent.names)) {
    return null;
  }
  return (
    request: request,
    authority: export.authority,
    through: through,
    fingerprint: fingerprint,
  );
}

/// Whether [export] confirms some subject later than the extension holds
/// in [names]: at least [verifiedNamesPushRenewal] later, or at all when the
/// extension hides that subject's head.
bool _renews(VerifiedProfileExport export, Map<String, _SentName> names) {
  final renewal = verifiedNamesPushRenewal.inMilliseconds;
  for (final confirmation in export.confirmations) {
    final previous = names[confirmation.pubkey];
    if (previous == null) return true;
    final later = confirmation.confirmedAt - previous.confirmedAt;
    if (later >= renewal || (later > 0 && previous.hidden)) return true;
  }
  return false;
}

/// What the exporter assumes the extension holds once [write] is delivered,
/// after [before]. A frame without names counts as leaving it none. A signer
/// change or a disable does clear the extension; a same-signer frame naming
/// no one leaves its labels in place there, but assuming none only means
/// the next frame naming someone is sent in full and sets the window.
_Sent? _sentBy(_Plan write, _Sent? before) => switch (write.fingerprint) {
  final fingerprint? => (
    fingerprint: fingerprint,
    names: {
      for (final confirmation in write.request.export.confirmations)
        confirmation.pubkey: _sentName(
          confirmation,
          before?.names[confirmation.pubkey],
        ),
    },
  ),
  null => null,
};

/// What the extension holds for [confirmation]'s subject after [previous].
/// It shows a head only with a confirmation later than the one it held, so a
/// head that a search or a possibly truncated response moved, keeping the
/// old time, stays hidden until a later confirmation.
_SentName _sentName(
  VerifiedProfileConfirmation confirmation,
  _SentName? previous,
) {
  final head = confirmation.head?.id;
  final hidden =
      previous != null &&
      confirmation.confirmedAt <= previous.confirmedAt &&
      (previous.hidden || previous.head != head);
  return (head: head, confirmedAt: confirmation.confirmedAt, hidden: hidden);
}

/// Shares the active community's relay-confirmed verified names with the iOS
/// notification extension, so a push can name its sender without a request
/// of its own. Held while the user is signed in.
///
/// Only a community whose pushes the extension may still resolve (push
/// enabled, or an opt-out not yet confirmed), whose relay session the
/// notifier follows, and whose sign-in the extension has confirmed with a
/// notification session, is shared, and only what the relay confirmed on
/// that session.
/// Facts and the discovery observation are bound to that sign-in: when the
/// session or the active community changes, including the first session
/// after startup, they are forgotten and new confirmations supply them,
/// without a request of their own.
///
/// Sends run one at a time, and each write is worked out afresh from the
/// current state, so names queued behind a slow write never follow a newer
/// disable. Each frame is built off the UI isolate: one whose signer changed
/// meanwhile is worked out again, and names that changed meanwhile follow in
/// the next write. An unchanged export is not sent again, and noticing that
/// encodes nothing; a failed one is sent on the next change. Newer
/// confirmations of the same names and signer wait until one is
/// [verifiedNamesPushRenewal] newer than what the extension holds, or
/// confirms a name the extension hides. When the
/// signer, or whether the feature is on, changed and changed back while a
/// send waited, the latest observation that differs goes out first, with its
/// own confirmation time, so the extension still drops names confirmed
/// before the change. A confirmed change is delivered even while discovery
/// is unavailable, which adds no fact. A signer change is never sent as a
/// disable. Leaving a community still delivers what its sign-in has not
/// received, since the extension keeps showing that community's names: a
/// signer change even with no names yet, and a confirmed signer change or
/// disable even while discovery is unavailable. A share queued before a
/// sign-in change stops before its own writes, so the farewell queued at
/// that change lands ahead of newer names. A failed farewell goes again
/// ahead of the next share, or ahead of a newer farewell to its community,
/// and a newer write to that sign-in drops it. Once its community is active
/// again, a failure drops it, so it never follows that sign-in's newer names.
final verifiedNamesPushExportProvider = Provider<void>((ref) {
  Timer? pending;
  var tail = Future<void>.value();
  // The last frame with names the extension received, per community.
  final lastSent = <String, _Sent>{};
  // The signer, or null when off, the extension last received per community.
  final sentAuthority = <String, String?>{};
  // Signer observations (a signer, or none when the feature is off) since the
  // last send, oldest first, each with its order of arrival.
  final observations = <String, List<(int, VerifiedProfileExport)>>{};
  var observed = 0;
  // Counts changes of the bound sign-in, so a frame built under an earlier
  // one is recognized even after that sign-in comes back.
  var bindings = 0;
  String? bound;
  // The last target shared with under [bound], where a farewell goes.
  _Target? boundTarget;
  // Farewells whose write failed, per community left, sent again ahead of
  // the next share or the next farewell to that community.
  final retries = <String, _Retry>{};

  _Target? target() {
    if (defaultTargetPlatform != TargetPlatform.iOS) return null;
    final community = ref.read(activeCommunityProvider).value;
    // An unconfirmed opt-out keeps the sign-in, and the extension can still
    // show its notifications, so corrections keep going until it settles.
    if (community == null || !buzzPushExtensionResolves(community)) {
      return null;
    }
    final config = ref.read(relayConfigProvider);
    final communityConfig = RelayConfig(
      baseUrl: community.relayUrl,
      nsec: community.nsec,
    );
    if (!communityConfig.isSameCommunity(config)) return null;
    final account = community.pubkey ?? pubkeyFromNsec(community.nsec);
    final session = buzzPushNotificationSessions.value[community.id];
    if (account == null || session == null) return null;
    return (
      community: community,
      config: config,
      account: account.toLowerCase(),
      session: session,
    );
  }

  VerifiedNamesPushRequest Function(VerifiedProfileExport) requestsFor(
    _Target current,
  ) =>
      (export) => (
        communityId: current.community.id,
        relayUrl: current.community.relayUrl,
        account: current.account,
        notificationSessionId: current.session,
        fullNames: ref.read(showFullNamesProvider),
        export: export,
      );

  /// Delivers what [leaving]'s sign-in has not received of [export], the last
  /// thing it was confirmed, or null when discovery was unavailable: a
  /// pending signer change first, then the names, when they are news. Another
  /// community is active by then, so this writes only to that sign-in, and
  /// only while the extension still holds it. A failed write is kept to go
  /// again ahead of the next share or farewell to that community, and a
  /// later write to that sign-in drops it.
  Future<void> farewell(
    _Target leaving,
    VerifiedProfileExport? export,
    _FarewellState state,
  ) async {
    final encode = ref.read(verifiedNamesPushEncoderProvider);
    final writer = ref.read(verifiedNamesPushWriterProvider);
    final id = leaving.community.id;
    var (:seen, :told, :last, :sent, :through) = state;
    while (ref.mounted &&
        buzzPushNotificationSessions.value[id] == leaving.session) {
      final next = _nextWrite(
        requestsFor(leaving),
        export,
        seen: seen,
        told: told,
        last: last,
        sent: sent,
        through: through,
      );
      if (next == null) return;
      // A frame without names is news only to a sign-in that may hold
      // another signer: one told a different signer, or none this run, as
      // it may still hold an earlier run's. A disable always goes.
      final names = next.request.export;
      if (next.fingerprint != null &&
          !names.disabled &&
          names.confirmations.isEmpty &&
          told &&
          last == next.authority) {
        return;
      }
      try {
        await writer(await encode(next.request));
      } catch (error) {
        debugPrint('[VerifiedNamesPushExport] farewell failed: $error');
        // Sent again ahead of the next share, unless that sign-in is bound
        // again: its newer names may already have gone out.
        if (ref.mounted &&
            bound != _binding(leaving.community, leaving.session)) {
          retries[id] = (
            leaving: leaving,
            export: export,
            state: (
              seen: seen,
              told: told,
              last: last,
              sent: sent,
              through: through,
            ),
          );
        }
        return;
      }
      // A failed farewell still kept for this community is older than what
      // just went out, so it is never sent after it.
      retries.remove(id);
      told = true;
      last = next.authority;
      sent = _sentBy(next, sent);
      seen = [
        for (final entry in seen)
          if (entry.$1 > next.through) entry,
      ];
    }
  }

  /// Binds the notifier to the active community's notification sign-in, or
  /// to none, and forgets signer observations made under any other. Leaving
  /// a community hands what its sign-in has not received to [farewell].
  String? bind() {
    final community = ref.read(activeCommunityProvider).value;
    final session = community == null
        ? null
        : buzzPushNotificationSessions.value[community.id];
    final binding = community == null || session == null
        ? null
        : _binding(community, session);
    final previous = ref
        .read(verifiedProfilesProvider.notifier)
        .bindExportSession(binding);
    if (binding != bound) {
      // The extension keeps showing the names of a community left behind, so
      // what its sign-in has not received still goes to it, ahead of any
      // later write. A new session of the same community has names of its
      // own instead. With discovery unavailable there is no export to hand
      // over, but a signer change or disable already confirmed still goes.
      if ((boundTarget, previous) case (
        final leaving?,
        final export,
      ) when leaving.community.id != community?.id) {
        final id = leaving.community.id;
        final state = (
          seen: List.of(
            observations[id] ?? const <(int, VerifiedProfileExport)>[],
          ),
          told: sentAuthority.containsKey(id),
          last: sentAuthority[id],
          sent: lastSent[id],
          through: observed,
        );
        // A failed farewell to this community still waiting for a share goes
        // first, so it never lands after this newer one.
        final kept = retries.remove(id);
        tail = tail.then((_) async {
          if (kept != null) {
            await farewell(kept.leaving, kept.export, kept.state);
          }
          await farewell(leaving, export, state);
        });
      }
      bound = binding;
      boundTarget = null;
      bindings++;
      observations.clear();
      sentAuthority.clear();
      lastSent.clear();
    }
    return binding;
  }

  /// The next write the extension needs, or null when it is up to date.
  /// Worked out afresh before every write, so a write queued behind a slow
  /// one never goes out after the signer it describes has changed.
  _Plan? plan(_Target current) {
    final id = current.community.id;
    return _nextWrite(
      requestsFor(current),
      ref
          .read(verifiedProfilesProvider.notifier)
          .confirmedExport(current.config),
      seen: observations[id] ?? const [],
      told: sentAuthority.containsKey(id),
      last: sentAuthority[id],
      sent: lastSent[id],
      through: observed,
    );
  }

  /// Sends what the bound sign-in has not received, after any failed
  /// farewells. [scheduled] is [bindings] when this share was queued. A
  /// sign-in change since then queued its farewell behind this share, and a
  /// share of its own after that farewell, so this one stops before its own
  /// writes: its newer names would otherwise land ahead of the farewell.
  Future<void> share(int scheduled) async {
    final encode = ref.read(verifiedNamesPushEncoderProvider);
    final writer = ref.read(verifiedNamesPushWriterProvider);
    // Failed farewells go first, as a failed share goes with the next change.
    for (final id in List.of(retries.keys)) {
      if (!ref.mounted) return;
      if (retries.remove(id) case final retry?) {
        await farewell(retry.leaving, retry.export, retry.state);
      }
    }
    if (!ref.mounted || bindings != scheduled) return;
    while (true) {
      final current = target();
      if (current == null) return;
      final binding = _binding(current.community, current.session);
      // Already bound by the listeners; this only guards against a change
      // they have not seen yet.
      if (bind() != binding) return;
      boundTarget = current;
      final next = plan(current);
      if (next == null) return;
      final planned = (bindings: bindings, observed: observed);
      final Uint8List frame;
      try {
        frame = await encode(next.request);
      } catch (error) {
        debugPrint('[VerifiedNamesPushExport] encode failed: $error');
        return;
      }
      if (!ref.mounted) return;
      // The frame was built off the UI isolate, so the state may have moved
      // on meanwhile: check the target again, as each pass does. A sign-in
      // change has already reset what was sent and forgotten the facts, so
      // the frame is dropped, even if that sign-in has since come back. A
      // signer change must go out first, so plan again. Newer names alone go
      // out with the next write.
      if (target() == null ||
          bind() != binding ||
          bindings != planned.bindings) {
        return;
      }
      if (observed != planned.observed) continue;
      final id = current.community.id;
      try {
        await writer(frame);
      } catch (error) {
        debugPrint('[VerifiedNamesPushExport] share failed: $error');
        return;
      }
      // A failed farewell still kept for this community is older than what
      // just went out, so it is never sent after it.
      retries.remove(id);
      // A sign-in change during the write has already reset what was sent.
      if (bindings != planned.bindings) return;
      sentAuthority[id] = next.authority;
      if (_sentBy(next, lastSent[id]) case final sent?) {
        lastSent[id] = sent;
      } else {
        lastSent.remove(id);
      }
      observations[id]?.removeWhere((entry) => entry.$1 <= next.through);
    }
  }

  void schedule() {
    pending?.cancel();
    pending = Timer(verifiedNamesPushExportDebounce, () {
      final scheduled = bindings;
      tail = tail.then((_) => share(scheduled));
    });
  }

  ref.listen(verifiedProfileExportRevisionProvider, (_, _) {
    // A signer can change and change back before the next send, so note each
    // change, with its own time, as it is confirmed.
    final current = target();
    if (current != null &&
        bind() == _binding(current.community, current.session)) {
      boundTarget = current;
      final probe = ref
          .read(verifiedProfilesProvider.notifier)
          .confirmedExport(current.config, limit: 0);
      if (probe != null) {
        final seen = observations.putIfAbsent(current.community.id, () => []);
        if (seen.isEmpty || seen.last.$2.authority != probe.authority) {
          seen.add((++observed, probe));
        }
      }
    }
    schedule();
  });
  // A rejoin is a new local community on the same relay and key, and a new
  // session is a new sign-in: both start the facts over.
  ref.listen(activeCommunityProvider.select((value) => value.value?.id), (
    _,
    _,
  ) {
    bind();
    schedule();
  });
  void onSessions() {
    bind();
    schedule();
  }

  // The same heads in the other form: the fingerprint carries the choice,
  // so the next share re-sends them once.
  ref.listen(showFullNamesProvider, (_, _) => schedule());

  bind();

  buzzPushNotificationSessions.addListener(onSessions);
  ref.onDispose(() {
    pending?.cancel();
    buzzPushNotificationSessions.removeListener(onSessions);
  });
});
