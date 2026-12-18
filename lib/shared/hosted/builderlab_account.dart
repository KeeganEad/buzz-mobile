import '../storage/serial_queue.dart';

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'package:http/http.dart' as http;
import 'package:buzz/shared/http/app_http_client.dart';

import '../diagnostics/diagnostic_reporter.dart';
import '../storage/secure_storage.dart';

import 'hosted_environment.dart';
import 'bounded_http_response.dart';
import 'clock_hint.dart';
import '../relay/relay_session.dart';
import 'account_identity_store.dart';

/// Errors contain no response bodies, credentials, or recovered private keys.
/// Only [AccountFailure.signedOut] means "no session"; every other failure
/// leaves the account state unknown.
enum AccountFailure {
  signedOut,
  denied,
  accountSetupRequired,
  unavailable,
  invalidResponse,
  storage,

  /// Login completed for a different account than the stored session.
  differentAccount,

  /// The server definitively refused this request (400/404/409/422); sending
  /// it again unchanged cannot succeed.
  rejected,
}

class BuilderlabAccount {
  const BuilderlabAccount({
    required this.subject,
    required this.expiresAt,
    this.email,
    this.needsAccountSetup = false,
    this.buzzEnabled,
  });

  /// Evidence from the last session check, never an authorization decision.
  /// Older responses may omit the list.
  final bool? buzzEnabled;
  final bool needsAccountSetup;
  final String subject;
  final String? email;
  final DateTime expiresAt;
}

/// Builderlab's CLI and NIP-FA adapter use the same server-side CLI credential.
/// This client uses the native header, never a browser cookie. Browser handoff
/// is deliberately a separate boundary: an app link is not an account session.
///
/// One session per device, scoped to its account subject. A login for another
/// subject is refused until the caller clears the session and every fact it
/// holds for the previous subject.
class BuilderlabAccountClient {
  /// [accountOrigin] defaults to the hosted account environment. An
  /// organization client uses its own trusted origin and session record.
  BuilderlabAccountClient({
    http.Client? httpClient,
    FlutterSecureStorage? storage,
    Uri? accountOrigin,
    this.onSessionChanged,
    DiagnosticReporter diagnostics = const NoopDiagnosticReporter(),
    this.readOnlySession = false,
    DateTime Function() now = DateTime.now,
  }) : _now = now,
       _diagnostics = diagnostics,
       _http = httpClient ?? newAppHttpClient(),
       _storage = storage ?? defaultStorage,
       accountOrigin = accountOrigin ?? origin;

  /// Where a response body this client can't understand is reported.
  final DiagnosticReporter _diagnostics;

  /// Device-only: the session never syncs or restores onto another device.
  @visibleForTesting
  static const defaultStorage = accountSecureStorage;

  static final origin = HostedEnvironment.origin;
  final Uri accountOrigin;

  /// Receives the session credential each time one is adopted, and null when
  /// it is cleared or a restore finds no session. Only a trusted owner of
  /// [accountOrigin]'s session may set it, for example to share the session
  /// with the notification extension. A failed clear fails the operation that
  /// cleared, so a signed-out session is never left shared; a failed share of
  /// an adopted session is retried at the next adopt.
  final Future<void> Function(String? credential)? onSessionChanged;

  /// Uses the saved session without ever saving, replacing or deleting it,
  /// for a caller that shares the record with the app that owns it (a
  /// background push wake). A rejected credential is only dropped from memory,
  /// since the owner may have saved a newer session while the check was
  /// pending; signing in or out is refused.
  final bool readOnlySession;
  static const _prefix = '/api/goose';

  /// Remote-agent registry routes, shared with desktop.
  /// Safe request diagnostics: no headers, credentials, bodies or user data.
  /// [reason] is the server's error code for a conflict (409), when its body
  /// could be read.
  ({String path, int status, String? reason})? lastRejectedRequest;

  /// Why the last request failed as [AccountFailure.unavailable]: a transport
  /// failure (`unreachable`, `insecure`, `timedOut`, `network`) or an
  /// unexpected status such as `http302`. Safe to show; callers clear it.
  String? lastUnavailableCause;

  // A late assertion from a previous login cannot replace this session's key.
  final _assertedKeys = Expando<String>();

  String? assertedPubkeyFor(BuilderlabAccount? session) =>
      session == null ? null : _assertedKeys[session];

  void clearAssertedPubkey(BuilderlabAccount? session) {
    if (session != null) _assertedKeys[session] = null;
  }

  /// Runs [operation], giving it the clock hint of the last refusal (403) that
  /// its own requests to any account client received: how many minutes the
  /// local clock looked off from the server's `Date` when its headers arrived,
  /// when far enough to explain it. See [clockHintMinutes]. Requests made
  /// outside [operation] never supply it.
  static Future<T> observingRefusals<T>(
    Future<T> Function(int? Function() clockHint) operation,
  ) {
    final evidence = RefusalEvidence();
    return evidence.observe(() => operation(() => evidence.clockHint));
  }

  // The local wall clock, compared with a refusal's `Date`.
  final DateTime Function() _now;

  static const _beekeeperRoutes = {
    '/v3/beekeeper/get-model-catalog',
    '/v3/beekeeper/register-agent',
    '/v3/beekeeper/update-agent',
    '/v3/beekeeper/delete-agent',
    '/v3/beekeeper/attest-agent',
    '/v3/beekeeper/list-agents',
  };

  /// Routes whose callers act on a conflict's error code. Every other 409
  /// fails on its headers, so a slow error body never holds the queue.
  static const _conflictReasonPaths = {
    '/v1/buzz/nostr-identities/verify',
    '/v1/buzz/communities',
  };

  /// How long a conflict's body may take after its headers before the
  /// conflict is reported without its reason.
  static const conflictBodyTimeout = Duration(seconds: 2);

  /// Agent listings carry each agent's instructions (up to 20,000 characters
  /// apiece), so they get room for many full agents; every other route keeps
  /// the default bound.
  static int _responseLimit(String path) =>
      path == '/v3/beekeeper/list-agents' ? 4 * 1024 * 1024 : 65536;

  /// Sessions are scoped per origin so staging never reads production state.
  late final _storageKey =
      'buzz_hosted_session_${accountOrigin.host.replaceAll('.', '_')}_v1';
  final http.Client _http;
  final FlutterSecureStorage _storage;
  String? _credential;
  // The adopted credential while the notification extension lacks its copy.
  String? _unshared;
  bool _sharing = false;
  BuilderlabAccount? _account;
  // The session that last signed out, in memory only, so push-stop requests
  // already pending can still reach their relays for a short while.
  ({String credential, DateTime until})? _signedOut;
  final _queue = SerialQueue();
  // Session storage changes, kept apart from [_queue] so signing out never
  // waits behind a pending account request.
  final _storageQueue = SerialQueue();
  // Advances at each sign-out, so a request already in flight cannot adopt or
  // save a session afterwards.
  int _sessionEpoch = 0;
  // Advances whenever a rejected session is cleared. Only a restore checks it:
  // a request running outside the queue can clear the session while a restore
  // is verifying it, and the restore must not adopt it back. Unlike
  // [_sessionEpoch], it does not fence a sign-in already in flight.
  int _rejections = 0;

  /// How long after sign-out [pushStopAssertion] can still issue.
  static const pushStopWindow = Duration(minutes: 10);
  bool _disposed = false;

  BuilderlabAccount? get account => _account;

  /// The signed-in subject, notifying when an account signs in, out or changes.
  ValueListenable<String?> get subjectChanges => _subject;
  final _subject = ValueNotifier<String?>(null);

  /// Changes whenever a verified session is adopted, including the same subject.
  /// Consumers can retry work refused before reauthentication or account setup.
  ValueListenable<int> get sessionChanges => _sessionGeneration;
  final _sessionGeneration = ValueNotifier<int>(0);

  /// A cold restore reveals the saved login that pending relay calls belong
  /// to. Only replacing that login or clearing it invalidates those calls.
  int get relayLogin => _relayLogin;
  int _relayLogin = 0;

  // A socket may reconnect after the first sign-in or a same-member refresh.
  // A sign-out breaks continuity even if that member signs back in.
  int _reconnectFrom = 0;
  bool canReconnectSince(int login) =>
      login >= _reconnectFrom && login < _relayLogin && _account != null;

  /// Runs operations one at a time in call order, so a callback exchange that
  /// arrives during startup restore waits instead of failing.
  Future<T> _serial<T>(Future<T> Function() operation) {
    final result = _queue.run(() {
      if (_disposed) throw AccountFailure.unavailable;
      return operation();
    });
    return result;
  }

  /// Locally retained account for recording offline edits only. This does not
  /// authorize network requests; those still require a verified session.
  Future<String?> retainedSubject() async {
    if (_disposed) throw AccountFailure.unavailable;
    final current = account;
    if (current != null) return current.subject;
    // Local edits must not queue behind a network restore that may be offline.
    final generation = _sessionGeneration.value;
    final record = await _readRecord();
    if (_disposed) throw AccountFailure.unavailable;
    if (generation != _sessionGeneration.value) return retainedSubject();
    return record?.subject;
  }

  /// Concurrent callers share one restore, so a second one cannot replace the
  /// account the first adopted while its callers still hold that session.
  Future<BuilderlabAccount?> restore() {
    final active = _currentIssuer ?? () => true;
    final pending = _restoring;
    if (pending != null) {
      pending.callers.add(active);
      return pending.result;
    }
    final callers = [active];
    final result = _restore(
      () => callers.any((caller) => caller()),
    ).whenComplete(() => _restoring = null);
    _restoring = (callers: callers, result: result);
    return result;
  }

  // Like refusal evidence, a grant's lifetime follows its issuance through
  // the session queue. A direct restore can still keep verification alive.
  static Future<T> whileActive<T>(
    bool Function() active,
    Future<T> Function() operation,
  ) => runZoned(operation, zoneValues: {_issuerActive: active});

  static final _issuerActive = Object();
  bool Function()? get _currentIssuer =>
      Zone.current[_issuerActive] as bool Function()?;
  ({List<bool Function()> callers, Future<BuilderlabAccount?> result})?
  _restoring;
  Future<BuilderlabAccount?> _restore(bool Function() active) =>
      _serial(() async {
        // Read behind any sign-out still clearing, so this never adopts the
        // session it is deleting.
        final (epoch, rejections, record) = await _storageQueue.run(
          () async => (_sessionEpoch, _rejections, await _readRecord()),
        );
        if (record == null) {
          // Retries a removal that failed after an earlier sign-out.
          await _unshare();
          return null;
        }
        try {
          if (!active()) throw AccountFailure.unavailable;
          final verified = await _verify(record.credential);
          // Signed out while the check was pending.
          if (epoch != _sessionEpoch) return null;
          if (rejections != _rejections) {
            // The session was rejected while the check was pending. Waits for
            // that clear and retries it if it failed, so a signed-out answer
            // never leaves the rejected session behind.
            await _clearSince(epoch, credential: record.credential);
            return null;
          }
          if (verified.subject != record.subject) {
            throw AccountFailure.invalidResponse;
          }
          return _adopt(record.credential, verified);
        } on AccountFailure catch (failure) {
          if (failure == AccountFailure.signedOut) {
            await _clearSince(epoch);
            return null;
          }
          rethrow;
        }
      });

  /// Receives a one-use code only from a validated browser callback. PKCE is
  /// verified by Builderlab; state and callback origin are checked by the caller.
  /// [isCurrent] is checked just before the session is saved, so a caller can
  /// abandon an exchange without it later replacing a newer session.
  Future<BuilderlabAccount> exchange({
    required String code,
    required String verifier,
    bool Function()? isCurrent,
  }) {
    if (readOnlySession) {
      throw StateError('a read-only session client cannot sign in');
    }
    // Taken at the call, so an exchange queued before a sign-out can never
    // sign back in after it.
    final epoch = _sessionEpoch;
    return _serial(() async {
      if (epoch != _sessionEpoch) throw AccountFailure.unavailable;
      if (code.isEmpty ||
          !RegExp(r'^[A-Za-z0-9._~-]{43,128}$').hasMatch(verifier)) {
        throw AccountFailure.invalidResponse;
      }
      final stored = await _readRecord();
      final result = await _request(
        '/v1/auth/login/exchange',
        body: {'code': code, 'code_verifier': verifier},
      );
      final credential = result['session_credential'];
      if (credential is! String ||
          credential.isEmpty ||
          credential.length > 512) {
        _invalidResponse('exchange response has no usable credential');
      }
      final verified = await _verify(credential);
      if (DateTime.tryParse(
            result['expires_at'] is String
                ? result['expires_at'] as String
                : '',
          ) !=
          verified.expiresAt) {
        _invalidResponse('exchange and session expiry differ');
      }
      if (stored != null && stored.subject != verified.subject) {
        throw AccountFailure.differentAccount;
      }
      final record = jsonEncode({
        'origin': accountOrigin.toString(),
        'credential': credential,
        'subject': verified.subject,
        'expires_at': verified.expiresAt.toIso8601String(),
      });
      // Saved and adopted as one storage change, so a sign-out lands wholly
      // before or after it.
      return _storageQueue.run(() async {
        if (_disposed ||
            epoch != _sessionEpoch ||
            (isCurrent != null && !isCurrent())) {
          throw AccountFailure.unavailable;
        }
        try {
          await _storage.write(key: _storageKey, value: record);
          if (await _storage.read(key: _storageKey) != record) {
            throw AccountFailure.storage;
          }
        } catch (_) {
          throw AccountFailure.storage;
        }
        return _adopt(credential, verified, reauthenticated: true);
      });
    });
  }

  /// An unreadable record is a storage failure, never an absent session: its
  /// subject is unknown, so only an explicit [clearLocalSession] may drop it.
  Future<({String credential, String subject})?> _readRecord() async {
    final String? saved;
    try {
      saved = await _storage.read(key: _storageKey);
    } catch (_) {
      throw AccountFailure.storage;
    }
    if (saved == null) return null;
    try {
      final value = jsonDecode(saved);
      if (value is Map<String, dynamic> &&
          value['origin'] == accountOrigin.toString() &&
          value['credential'] is String &&
          value['subject'] is String) {
        return (
          credential: value['credential'] as String,
          subject: value['subject'] as String,
        );
      }
    } on FormatException {
      // Falls through to the storage failure below.
    }
    throw AccountFailure.storage;
  }

  BuilderlabAccount _adopt(
    String credential,
    BuilderlabAccount verified, {
    bool reauthenticated = false,
  }) {
    if (_disposed) throw AccountFailure.unavailable;
    final changed =
        reauthenticated ||
        _credential != credential ||
        _account?.needsAccountSetup != verified.needsAccountSetup;
    if (reauthenticated || (_credential != null && _credential != credential)) {
      _relayLogin++;
      if (_account != null && _account!.subject != verified.subject) {
        _reconnectFrom = _relayLogin;
      }
    }
    _credential = credential;
    // Assigned before notifying, so subject listeners see the new account.
    _account = verified;
    _subject.value = verified.subject;
    if (changed) _sessionGeneration.value++;
    _unshared = credential;
    _share();
    return verified;
  }

  /// Shares the adopted credential with the notification extension. Sharing is
  /// push enrichment and must never gate sign-in, so a failure is retried by
  /// the next account request instead of being thrown.
  void _share() {
    final share = onSessionChanged;
    final credential = _unshared;
    if (share == null || credential == null || _sharing) return;
    _sharing = true;
    unawaited(
      share(credential)
          .then((_) {
            if (_unshared == credential) _unshared = null;
          })
          .catchError(
            (Object error) => debugPrint('Session share failed: $error'),
          )
          .whenComplete(() {
            _sharing = false;
            // A newer credential adopted while this write was in flight still needs sharing.
            final pending = _unshared;
            if (pending != null && pending != credential) _share();
          }),
    );
  }

  Future<BuilderlabAccount> _verify(String credential) async {
    final result = await _request('/v1/auth/me', credential: credential);
    final subject = result['subject'];
    final expiry = result['expires_at'];
    final parsed = expiry is String ? DateTime.tryParse(expiry) : null;
    if (subject is! String || subject.isEmpty || parsed == null) {
      _invalidResponse('session response lacks a subject or expiry');
    }
    if (!parsed.isAfter(DateTime.now().toUtc())) throw AccountFailure.signedOut;
    final needsSetup =
        result['account_status'] == 'ACCOUNT_STATUS_NEEDS_DETAILS';
    return BuilderlabAccount(
      subject: subject,
      email: result['email'] is String ? result['email'] as String : null,
      expiresAt: parsed,
      needsAccountSetup: needsSetup,
      buzzEnabled: switch (result['enabled_products']) {
        final List products when products.every((item) => item is String) =>
          products.contains('BUILDERLAB_PRODUCT_BUZZ'),
        _ => null,
      },
    );
  }

  /// Public identity metadata only. Private-key recovery belongs to the identity
  /// storage owner, which must derive and verify the key before any persistence.
  ///
  /// [signer] is the key a community is asking for, when that may not be the
  /// active member's: a bad reply is then reported only while reports name it.
  Future<Map<String, dynamic>> currentIdentity({String? signer}) => _post(
    '/v1/buzz/nostr-identities/current',
    {},
    expectedLogin: relayLogin,
    signer: signer,
  );

  /// Saves a successfully admitted destination to the same account, even if
  /// another session operation was queued before this request runs.
  Future<void> rememberCommunity(
    String relay, {
    required String expectedSubject,
  }) async {
    final result = await _post(
      '/v1/buzz/known-communities/add',
      {'community_url': relay},
      expectedLogin: null,
      expectedSubject: expectedSubject,
    );
    if (result['error'] != null) throw AccountFailure.rejected;
  }

  /// Edits only the account's saved destination list; relay membership and
  /// credentials are unchanged. Both operations are idempotent.
  Future<void> updateKnownCommunity(
    String relay, {
    required bool removed,
    required String expectedSubject,
  }) async {
    final result = await post(
      '/v1/buzz/known-communities/${removed ? 'remove' : 'add'}',
      {'community_url': relay},
      expectedSubject: expectedSubject,
    );
    if (result['error'] != null) throw AccountFailure.rejected;
  }

  /// Authenticated JSON POST to a Buzz account route on the fixed origin. The
  /// credential never leaves this client. A 401 clears the stored session only
  /// when the session check also rejects it; otherwise it is [AccountFailure.denied].
  Future<Map<String, dynamic>> post(
    String path,
    Map<String, dynamic> body, {
    String? expectedSubject,
    String? signer,
  }) => _post(
    path,
    body,
    expectedLogin: null,
    expectedSubject: expectedSubject,
    signer: signer,
  );

  Future<Map<String, dynamic>> _post(
    String path,
    Map<String, dynamic> body, {
    required int? expectedLogin,
    String? signingKey,
    String? signer,
    String? expectedSubject,
  }) {
    if (!RegExp(r'^/v1/buzz(/[a-z0-9_-]+)+$').hasMatch(path) &&
        !_beekeeperRoutes.contains(path)) {
      throw ArgumentError.value(
        path,
        'path',
        'not an allowed Builderlab route',
      );
    }
    final active = _currentIssuer;
    void checkActive() {
      if (active?.call() == false) throw AccountFailure.unavailable;
    }

    // Only the session snapshot waits in the queue. The request itself runs
    // outside it, so a slow call (an agent listing) never delays a relay's
    // sign-in assertion queued behind it.
    return _serial(() async {
      checkActive();
      final credential = _credential;
      if (credential == null) throw AccountFailure.signedOut;
      // A restore can replace credentials even for the same subject.
      if (expectedLogin != null && expectedLogin != relayLogin) {
        throw AccountFailure.denied;
      }
      _share();
      if (expectedSubject != null && _account?.subject != expectedSubject) {
        throw AccountFailure.denied;
      }
      return (epoch: _sessionEpoch, credential: credential);
    }).then((session) async {
      checkActive();
      try {
        return await _request(
          path,
          credential: session.credential,
          body: body,
          signingKey: signingKey,
          signer: signer,
        );
      } on AccountFailure catch (failure) {
        if (failure == AccountFailure.denied &&
            _account?.needsAccountSetup == true) {
          throw AccountFailure.accountSetupRequired;
        }
        if (failure != AccountFailure.signedOut) rethrow;
      }
      // Routes also answer 401 for authorization failures, so only a rejected
      // session check ends the session.
      try {
        checkActive();
        await _verify(session.credential);
      } on AccountFailure catch (failure) {
        if (failure == AccountFailure.signedOut) {
          await _clearSince(session.epoch, credential: session.credential);
        }
        rethrow;
      }
      throw AccountFailure.denied;
    });
  }

  /// Proves the saved key. The issuer may establish its first account binding;
  /// conflicting or retired bindings are refused atomically by the backend.
  Future<Map<String, dynamic>> relayAssertion(
    String relay,
    String nsec, {
    required String expectedSubject,
  }) async {
    final pubkey = AccountIdentityStore.publicKeyForNsec(nsec);
    final session = account;
    final value = await _post(
      '/v1/buzz/identity/assertions',
      {'relay_url': relay, 'nostr_pubkey': pubkey},
      signingKey: nsec,
      expectedLogin: relayLogin,
      expectedSubject: expectedSubject,
    );
    if (session != null && identical(session, account)) {
      _assertedKeys[session] = pubkey;
    }
    return value;
  }

  /// A relay assertion from the session that signed out within
  /// [pushStopWindow], for a push-stop request only. That session is never
  /// stored, shared or used for anything else, so it cannot sign back in.
  Future<Map<String, dynamic>> pushStopAssertion(String relay, String nsec) =>
      _serial(() async {
        final signedOut = _signedOut;
        if (signedOut == null || !DateTime.now().isBefore(signedOut.until)) {
          _signedOut = null;
          throw AccountFailure.signedOut;
        }
        final pubkey = AccountIdentityStore.publicKeyForNsec(nsec);
        // Never creates a binding: the key must already belong to the account.
        // Gated on [pubkey]: the community may be removed, not the active one.
        final current = await _request(
          '/v1/buzz/nostr-identities/current',
          credential: signedOut.credential,
          body: {},
          signer: pubkey,
        );
        final identity = current['identity'];
        if (identity is! Map || identity['pubkey_hex'] != pubkey) {
          throw AccountFailure.denied;
        }
        return _request(
          '/v1/buzz/identity/assertions',
          credential: signedOut.credential,
          body: {'relay_url': relay, 'nostr_pubkey': pubkey},
          signingKey: nsec,
        );
      });

  /// Runs at once, without waiting for pending account requests; none of them
  /// can adopt or save a session after it.
  Future<void> clearLocalSession() {
    if (readOnlySession) {
      throw StateError('a read-only session client cannot sign out');
    }
    if (_disposed) return Future.error(AccountFailure.unavailable);
    _sessionEpoch++;
    return _storageQueue.run(_clear);
  }

  /// Ends a session a request found rejected, unless a sign-out already did.
  /// With [credential], only while that is still the adopted session: a
  /// request running outside the queue can learn its session was rejected
  /// after a newer sign-in replaced it.
  Future<void> _clearSince(int epoch, {String? credential}) =>
      _storageQueue.run(() async {
        if (epoch != _sessionEpoch) return;
        if (credential != null && _credential != credential) return;
        _rejections++;
        if (readOnlySession) {
          _credential = null;
          _unshared = null;
          _account = null;
          _reconnectFrom = ++_relayLogin;
          if (!_disposed) {
            _subject.value = null;
            _sessionGeneration.value++;
          }
          return;
        }
        await _clear();
      });
  Future<void> _clear() async {
    // A session saved but not yet restored (an offline launch) still backs
    // the push stops that follow, so read it before deleting it.
    var signedOut = _credential;
    if (signedOut == null) {
      try {
        signedOut = (await _readRecord())?.credential;
      } on AccountFailure {
        // Unreadable: there is no credential to keep.
      }
    }
    // Nothing may share the credential again while it is being removed.
    _unshared = null;
    // Attempt both removals so one failure never leaves the other copy live.
    var failed = false;
    try {
      await _storage.delete(key: _storageKey);
    } catch (_) {
      failed = true;
    }
    try {
      await _unshare();
    } on AccountFailure {
      failed = true;
    }
    if (failed) {
      // The record may already be gone, so an unrestored session's credential
      // must survive for the retry's push stops.
      if (_credential == null && signedOut != null) {
        _signedOut = (
          credential: signedOut,
          until: DateTime.now().add(pushStopWindow),
        );
      }
      // The account stays signed in, so the extension gets its copy back.
      _unshared = _credential;
      _share();
      throw AccountFailure.storage;
    }
    if (signedOut != null) {
      _signedOut = (
        credential: signedOut,
        until: DateTime.now().add(pushStopWindow),
      );
    }
    _credential = null;
    _unshared = null;
    _account = null;
    _reconnectFrom = ++_relayLogin;
    if (!_disposed) {
      _subject.value = null;
      _sessionGeneration.value++;
    }
  }

  Future<void> _unshare() async {
    final share = onSessionChanged;
    if (share == null) return;
    try {
      await share(null);
    } catch (_) {
      throw AccountFailure.storage;
    }
  }

  /// [signer], or the key behind [signingKey], is the identity the request
  /// is made for. Its reports go out only while that identity, or no one, is
  /// the member reports name: the outbox may ask for a removed community.
  Future<Map<String, dynamic>> _request(
    String path, {
    String? credential,
    Map<String, dynamic>? body,
    String? signingKey,
    String? signer,
  }) async {
    signer ??= signingKey == null
        ? null
        : AccountIdentityStore.publicKeyForNsec(signingKey);
    final diagnostics = signer == null
        ? _diagnostics
        : SignerDiagnosticReporter(_diagnostics, signer: signer);
    try {
      final request =
          http.Request(
              body == null ? 'GET' : 'POST',
              accountOrigin.replace(path: '$_prefix$path'),
            )
            ..followRedirects = false
            ..headers['Accept'] = 'application/json';
      if (credential != null) {
        request.headers['X-BB-Session-Credential'] = credential;
      }
      if (body != null) {
        request.headers['Content-Type'] = 'application/json';
        request.headers['Origin'] = accountOrigin.toString();
        request.body = jsonEncode(body);
        if (signingKey != null) {
          request.headers['Authorization'] = buildNip98AuthHeader(
            method: 'POST',
            url: request.url.toString(),
            bodyBytes: request.bodyBytes,
            nsec: signingKey,
          );
        }
      }
      // Classified from the headers, so a lost, slow or oversized error body
      // never hides the status. Only a verify conflict's body is read, for its
      // reason, and only for [conflictBodyTimeout] after its headers.
      var conflict = false;
      final bodyDeadline = Completer<void>();
      Timer? bodyTimer;
      final pending = boundedHttpResponse(
        _http,
        request,
        cancel: bodyDeadline.future,
        maxBytes: _responseLimit(path),
        onHeaders: (headers) {
          final status = headers.statusCode;
          if (status >= 200 && status < 300) return;
          if (status == 401 || status == 403) {
            final evidence = Zone.current[RefusalEvidence];
            if (evidence is RefusalEvidence) {
              evidence._refusals.add(
                IdentityRefusal(
                  sessionCheck: path == '/v1/auth/me',
                  status: status,
                  cfRay: headers.headers.entries
                      .where((entry) => entry.key.toLowerCase() == 'cf-ray')
                      .singleOrNull
                      ?.value,
                ),
              );
              evidence._clockHint = status == 401
                  ? null
                  : clockHintMinutes(headers.headers['date'], _now());
            }
          }
          if (const {401, 403, 400, 404, 409, 422}.contains(status) &&
              kDebugMode) {
            debugPrint(
              'Builderlab ${accountOrigin.host} ${request.method} $path: HTTP $status contentType=${headers.headers['content-type']?.split(';').first}',
            );
          }
          if (status == 401) throw AccountFailure.signedOut;
          if (status == 403) throw AccountFailure.denied;
          if (status == 409) {
            lastRejectedRequest = (path: path, status: status, reason: null);
            if (!_conflictReasonPaths.contains(path)) {
              throw AccountFailure.rejected;
            }
            conflict = true;
            bodyTimer = Timer(conflictBodyTimeout, bodyDeadline.complete);
            return;
          }
          if (const {400, 404, 422}.contains(status)) {
            lastRejectedRequest = (path: path, status: status, reason: null);
            throw AccountFailure.rejected;
          }
          _unavailable(path, 'http$status');
        },
      );
      final http.Response response;
      try {
        response = await Future.any([
          pending,
          bodyDeadline.future.then<http.Response>(
            (_) => throw AccountFailure.rejected,
          ),
        ]);
      } catch (error, stackTrace) {
        if (conflict) throw AccountFailure.rejected;
        Error.throwWithStackTrace(error, stackTrace);
      } finally {
        bodyTimer?.cancel();
      }
      if (conflict) {
        lastRejectedRequest = (
          path: path,
          status: 409,
          reason: _errorCode(response.bodyBytes),
        );
        throw AccountFailure.rejected;
      }
      final Object? value;
      try {
        value = jsonDecode(utf8.decode(response.bodyBytes));
        if (value is! Map<String, dynamic>) {
          // Not const: Sentry drops a repeat of the last error object.
          throw FormatException('account response is not an object');
        }
      } on FormatException catch (error, stackTrace) {
        diagnostics.reportError(
          error,
          stackTrace,
          operation: DiagnosticOperation.accountResponse,
        );
        throw AccountFailure.invalidResponse;
      }
      return value;
    } on AccountFailure {
      rethrow;
    } on FormatException {
      throw AccountFailure.invalidResponse;
    } on TimeoutException {
      _unavailable(path, 'timedOut');
    } catch (error) {
      _unavailable(path, transportFailure(error)?.name ?? 'network');
    }
  }

  /// The `error.code` of an error body, or null when it is unreadable.
  static String? _errorCode(List<int> body) {
    try {
      final value = jsonDecode(utf8.decode(body));
      if (value is! Map<String, dynamic>) return null;
      final error = value['error'];
      if (error is! Map<String, dynamic>) return null;
      final code = error['code'];
      return code is String ? code : null;
    } on FormatException {
      return null;
    }
  }

  /// A 2xx response whose required fields are missing or unreadable: the
  /// caller sees an invalid response, and it is reported.
  Never _invalidResponse(String what) {
    _diagnostics.reportError(
      FormatException(what),
      StackTrace.current,
      operation: DiagnosticOperation.accountResponse,
    );
    throw AccountFailure.invalidResponse;
  }

  Never _unavailable(String path, String cause) {
    lastUnavailableCause = cause;
    debugPrint('Builderlab ${accountOrigin.host} $path: unavailable ($cause)');
    throw AccountFailure.unavailable;
  }

  void dispose() {
    _disposed = true;
    _credential = null;
    _signedOut = null;
    _account = null;
    _subject.dispose();
    _sessionGeneration.dispose();
    _http.close();
  }
}

/// One refused request during identity lookup. Only the hexadecimal Ray ID
/// is useful for correlation. Discard the optional data center and all
/// malformed values, including lists of multiple headers.
final class IdentityRefusal {
  IdentityRefusal({
    required this.sessionCheck,
    required this.status,
    String? cfRay,
  }) : rayId = cfRay == null
           ? null
           : _ray.firstMatch(cfRay)?.group(1)?.toLowerCase();

  static final _ray = RegExp(r'^([0-9a-fA-F]{16})(?:-[A-Z]{3})?$');
  final bool sessionCheck;
  final int status;
  final String? rayId;
}

/// What [BuilderlabAccountClient.observingRefusals] collects for one operation.
class RefusalEvidence {
  final _refusals = <IdentityRefusal>[];
  List<IdentityRefusal> get refusals => List.unmodifiable(_refusals);
  int? _clockHint;
  int? get clockHint => _clockHint;

  Future<T> observe<T>(Future<T> Function() operation) =>
      runZoned(operation, zoneValues: {RefusalEvidence: this});

  /// A product snapshot and a clock offset are clues, not proof of cause.
  String lookupDenial(bool? buzzEnabled, {required bool setupRequired}) =>
      switch (_refusals.lastOrNull?.status) {
        403 when _refusals.last.sessionCheck =>
          'account.denied.http401.sessionCheck403',
        403 when setupRequired => 'account.denied.http403.setupRequired',
        401 => 'account.denied.http401.validSession',
        403 when buzzEnabled == false => 'account.denied.http403.buzzNotListed',
        403 when clockHint != null =>
          'account.denied.http403.clockSkewSuspected',
        403 when buzzEnabled == true => 'account.denied.http403.buzzListed',
        403 => 'account.denied.http403.unknown',
        _ => 'account.denied',
      };
}
