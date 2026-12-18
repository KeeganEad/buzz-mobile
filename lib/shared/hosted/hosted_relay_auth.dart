import 'dart:async';
import 'dart:convert';
import 'dart:math' show max;

import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:buzz/shared/http/app_http_client.dart';

import '../diagnostics/diagnostic_reporter.dart';
import '../relay/relay_provider.dart';
import 'builderlab_account.dart';
import 'account_identity_store.dart';
import 'hosted_environment.dart';
import 'nip_fi_discovery.dart';
import 'organization_environment.dart';
import 'organization_key_backup.dart';
import '../push/push_bridge.dart';

final builderlabAccountProvider = Provider<BuilderlabAccountClient>((ref) {
  final account = BuilderlabAccountClient(
    diagnostics: ref.read(diagnosticReporterProvider),
    // Hosted communities that enforce NIP-FI need the extension to mint too.
    // A build without hosted relay auth still clears a copy an earlier build
    // shared, so the extension cannot keep minting after sign-out.
    onSessionChanged: (credential) => shareHostedSessionWithNotifications(
      origin: HostedEnvironment.origin,
      credential: HostedRelayAuth.configured && HostedEnvironment.enabled
          ? credential
          : null,
      relayDomains: HostedEnvironment.authDomains,
      communityDomain: HostedEnvironment.communitySuffix,
    ),
  );
  ref.onDispose(account.dispose);
  return account;
});

/// The organization's own account session, separate from the hosted account.
/// Null unless this build configures [OrganizationEnvironment].
final organizationAccountProvider = Provider<BuilderlabAccountClient?>((ref) {
  final origin = OrganizationEnvironment.origin;
  if (origin == null) return null;
  final account = BuilderlabAccountClient(
    accountOrigin: origin,
    diagnostics: ref.read(diagnosticReporterProvider),
    // The notification extension mints its own assertions for these relays.
    onSessionChanged: (credential) => shareOrganizationSessionWithNotifications(
      origin: origin,
      credential: credential,
      relayHosts: OrganizationEnvironment.relayHosts,
    ),
  );
  ref.onDispose(account.dispose);
  return account;
});

/// Outlives relay-auth rebuilds, so its settled keys and in-flight attempts
/// are never duplicated. Null unless this build configures an organization.
final organizationKeyBackupProvider = Provider<OrganizationKeyBackup?>((ref) {
  final organization = ref.watch(organizationAccountProvider);
  return organization == null ? null : OrganizationKeyBackup(organization);
});

final hostedRelayAuthProvider = Provider<HostedRelayAuth>((ref) {
  final auth = HostedRelayAuth(
    ref.watch(builderlabAccountProvider),
    organization: ref.watch(organizationAccountProvider),
    activeConfig: () => ref.read(relayConfigProvider),
    organizationBackup: ref.watch(organizationKeyBackupProvider),
  );
  ref.onDispose(auth.dispose);
  return auth;
});

/// Each transport owns its client lifetime; configuration and auth are shared.
/// [canSend] is asked once a request's sign-in headers are ready: false
/// drops it with [HostedRequestExpired] rather than sending it late.
final hostedHttpClientFactoryProvider =
    Provider<
      http.Client Function({HttpTraffic traffic, bool Function()? canSend})
    >((ref) {
      final auth = ref.watch(hostedRelayAuthProvider);
      final config = ref.watch(relayConfigProvider);
      return ({HttpTraffic traffic = HttpTraffic.api, canSend}) =>
          HostedRelayHttpClient(
            auth,
            config,
            inner: newAppHttpClient(traffic),
            canSend: canSend,
          );
    });

/// The build's one Builderlab session, with a short-lived assertion for the
/// current relay/key. A public build's hosted communities use [account] when
/// [enabled] and their relay's NIP-FI discovery requires evidence; an internal
/// build's organization relays always use [organization]. Enable alongside
/// backend issuance; self-hosted communities stay usable.
class HostedRelayAuth extends ChangeNotifier {
  HostedRelayAuth(
    this.account, {
    this.organization,
    this.activeConfig,
    this.organizationBackup,
    this.organizationRelay = OrganizationEnvironment.protects,
    this.enabled = configured,
    DateTime Function()? now,
    Duration Function()? elapsed,
    NipFiRequirementFetch? discover,
  }) : _now = now ?? DateTime.now,
       // Deadlines run on a monotonic clock. A test that injects only [now]
       // drives both clocks with it.
       _elapsed =
           elapsed ??
           (now == null
               ? _monotonic
               : () => Duration(microseconds: now().microsecondsSinceEpoch)),
       _discover = discover ?? _fetchRequirement {
    organization?.subjectChanges.addListener(_organizationChanged);
  }

  final RelayConfig Function()? activeConfig;

  void _organizationChanged() {
    if (failure == AccountFailure.denied &&
        identical(_hintAccount, organization) &&
        _hintSession?.subject != organization?.account?.subject) {
      _clearFailure();
    }
  }

  static final _stopwatch = Stopwatch()..start();
  static Duration _monotonic() => _stopwatch.elapsed;

  static Future<bool> _fetchRequirement(Uri origin) async {
    final client = newAppHttpClient();
    try {
      return await fetchNipFiRequirement(client, origin);
    } finally {
      client.close();
    }
  }

  /// Whether this build turns hosted relay auth on.
  static const configured = bool.fromEnvironment('BUZZ_HOSTED_RELAY_AUTH');

  final BuilderlabAccountClient account;
  final BuilderlabAccountClient? organization;

  /// Backs up each organization relay key once its assertion has bound it.
  final OrganizationKeyBackup? organizationBackup;
  final bool Function(Uri relay) organizationRelay;
  final bool enabled;
  final DateTime Function() _now;
  final Duration Function() _elapsed;
  final NipFiRequirementFetch _discover;
  // NIP-FI discovery per hosted relay origin: the read in flight, shared by
  // concurrent callers, and the last result. The issuer refuses hosts that have
  // not enabled NIP-FI, so those connect without evidence.
  final _discovering = <String, Future<bool>>{};
  final _required = <String, bool>{};
  // One assertion per relay and key, so issuing for an inactive community (for
  // example a background revocation) never evicts the active session's
  // credentials that native media paths read synchronously.
  final _cached =
      <
        ({String relay, String pubkey}),
        ({
          String token,
          CachedReceipt receipt,
          BuilderlabAccount account,
          bool backupPending,
        })
      >{};
  // Per account client, so a stalled issuer never delays an unrelated one.
  // A foreground refusal belongs to its login, relay and key even when
  // another community owns the recovery prompt.
  final _pending =
      <
        BuilderlabAccountClient,
        ({
          Future<void> operation,
          String relay,
          String pubkey,
          bool background,
          List<bool Function()> callers,
          int login,
        })
      >{};
  bool _disposed = false;
  String? failedRelay;
  String? failedPubkey;
  AccountFailure? failure;

  /// How many minutes the device clock looked off when the issuer refused
  /// the current [failure], from that refusal's `Date`; null when not far
  /// enough to explain it, or once the account session that was refused
  /// has changed.
  int? get failureClockHint =>
      identical(_hintSession, _hintAccount?.account) ? _clockHint : null;
  int? _clockHint;
  BuilderlabAccountClient? _hintAccount;
  BuilderlabAccount? _hintSession;
  int? _failureLogin;
  bool _needsConnection = false;

  /// Issuance attempts per acquisition before a token that arrives with no
  /// local lifetime left is reported instead of retried.
  static const _acquireAttempts = 3;

  bool protects(RelayConfig config) => _accountFor(config) != null;

  /// Whether this relay uses the organization's session, not the hosted one.
  bool organizationProtects(RelayConfig config) =>
      organization != null && identical(_accountFor(config), organization);

  BuilderlabAccountClient? _accountFor(RelayConfig config) {
    final relay = Uri.parse(config.baseUrl);
    if (organization != null && organizationRelay(relay)) {
      return organization;
    }
    if (enabled &&
        HostedEnvironment.requiresAuth(relay.host) &&
        HostedEnvironment.supportsRelay(relay)) {
      return account;
    }
    return null;
  }

  // Use the assertion's relay scope for recovery too. A saved URL and an
  // admission link can differ by a trailing slash while sharing one request.
  String _relayScope(RelayConfig config) =>
      Uri.parse(config.wsUrl).replace(path: '').toString();

  bool _matchesFailure(RelayConfig config, String? pubkey) =>
      failedRelay != null &&
      failedPubkey == pubkey &&
      _relayScope(RelayConfig(baseUrl: failedRelay!)) == _relayScope(config);

  /// Headers for optional reads, without starting account work or changing
  /// recovery state. Null means protected metadata must wait for active auth.
  Map<String, String>? cachedHeaders(RelayConfig config) {
    if (_disposed) return null;
    final client = _accountFor(config);
    if (client == null) return const {};
    if (_hostedOrigin(config, client) case final origin?
        when _required[origin] == false) {
      return const {};
    }
    final pubkey = pubkeyFromNsec(config.nsec);
    if (pubkey == null) return null;
    final cached = _cached[(relay: _relayScope(config), pubkey: pubkey)];
    if (cached == null ||
        !identical(cached.account, client.account) ||
        !cached.receipt.usable(_elapsed(), _now())) {
      return null;
    }
    return {'Nostr-Federated-Identity': 'Bearer ${cached.token}'};
  }

  /// [headers] for a request made outside [HostedRelayHttpClient], such as a
  /// native download. Scoped like that client: only the relay's own origin
  /// gets the assertion, so it never reaches a third-party host.
  Future<Map<String, String>> headersForUrl(RelayConfig config, Uri url) async {
    if (!_isRelayOrigin(config, url)) return const {};
    return headers(config);
  }

  /// Synchronous [headersForUrl] for callers that hand headers to native code
  /// up front. Uses the assertion the live relay session already holds; with
  /// none cached the request goes out without it and the relay decides.
  Map<String, String> cachedHeadersForUrl(RelayConfig config, Uri url) {
    if (!_isRelayOrigin(config, url)) return const {};
    return cachedHeaders(config) ?? const {};
  }

  static bool _isRelayOrigin(RelayConfig config, Uri url) =>
      (url.scheme == 'http' || url.scheme == 'https') &&
      // `Uri.origin` throws for a hostless URI, which a community can supply.
      url.host.isNotEmpty &&
      url.origin == Uri.parse(config.baseUrl).origin;

  /// The assertion for [config]'s relay and key. A [background] caller (such
  /// as a push revocation for a removed community) never records its failure
  /// or success, so it cannot hide or clear the active session's recovery.
  /// It never backs up the key or binds it to an unbound account, and its
  /// assertion bypasses the shared cache: each attempt gets a fresh one, and
  /// foreground use never inherits an assertion whose key was not backed up.
  /// Without an assertion it gets no headers rather than a failure, so the
  /// relay decides.
  ///
  /// A hosted relay gets an assertion only when its NIP-FI discovery requires
  /// one. Every caller opening a new socket passes [fresh] to reread
  /// discovery, so a community that changes enforcement is picked up on its
  /// next connect; HTTP requests reuse the latest discovery.
  Future<Map<String, String>> headers(
    RelayConfig config, {
    bool Function()? isCurrentSocket,
    bool background = false,
    bool fresh = false,
    bool refreshOnly = false,
    bool Function()? canSend,
  }) async {
    if (canSend?.call() == false) throw StateError('Relay request expired');
    final client = _accountFor(config);
    if (client == null) return const {};
    var login = client.relayLogin;
    try {
      if (_hostedOrigin(config, client) case final origin?) {
        if (!await _requires(origin, fresh)) return const {};
        // Discovery is public. Only the current socket may start authentication
        // with a first sign-in or uninterrupted renewal that finished meanwhile.
        if (isCurrentSocket != null) {
          if (_disposed || !isCurrentSocket()) throw AccountFailure.unavailable;
          if (client.canReconnectSince(login)) login = client.relayLogin;
        }
      }
    } on AccountFailure {
      // Discovery cannot establish that this relay needs a login.
      if (background) return const {};
      rethrow;
    }
    for (var retried = false; ; retried = true) {
      try {
        return await _headers(
          config,
          client,
          background,
          canSend ?? () => true,
          refreshOnly,
          login,
        );
      } on AccountFailure catch (failure) {
        // Cleanup still reaches a relay that does not enforce assertions; an
        // enforcing relay refuses, and the caller's durable retry tries again.
        if (background) return const {};
        if (!_disposed &&
            !identical(client, organization) &&
            login != client.relayLogin) {
          if (client.canReconnectSince(login)) {
            // Discard the interrupted acquisition. The same socket can reuse
            // public discovery once, even if sign-in finished during restore.
            if (retried || isCurrentSocket == null || !isCurrentSocket()) {
              throw AccountFailure.unavailable;
            }
            login = client.relayLogin;
            continue;
          }
          if (client.account == null) {
            _record(
              config,
              pubkeyFromNsec(config.nsec),
              AccountFailure.signedOut,
            );
            throw AccountFailure.signedOut;
          }
          // A cleared session breaks continuity even if sign-in has already
          // completed. Offer Retry without carrying this key into a new login.
          if (isCurrentSocket != null && isCurrentSocket()) {
            final key = pubkeyFromNsec(config.nsec);
            // Keep a more specific failure already reported by the new session.
            if (!_matchesFailure(config, key) ||
                !identical(_hintAccount, client) ||
                _failureLogin != client.relayLogin) {
              _record(config, key, AccountFailure.unavailable, account: client);
            }
          }
          throw AccountFailure.denied;
        }
        // Without an organization session, connect as before and let the relay
        // decide: an enforcing relay refuses, and sign-in is offered.
        if (failure == AccountFailure.signedOut &&
            identical(client, organization)) {
          return const {};
        }
        rethrow;
      }
    }
  }

  /// The relay origin whose discovery decides, or null for organization relays,
  /// which always use their own issuer.
  String? _hostedOrigin(RelayConfig config, BuilderlabAccountClient client) =>
      identical(client, organization) ? null : Uri.parse(config.baseUrl).origin;

  Future<bool> _requires(String origin, bool fresh) async {
    final known = _required[origin];
    if (!fresh && known != null) return known;
    final pending = _discovering[origin] ??= _discover(Uri.parse(origin));
    try {
      return _required[origin] = await pending;
    } on Exception catch (error) {
      // The last answer stays for requests. Without one, or for a new
      // connection, retry with backoff rather than guessing.
      debugPrint('NIP-FI discovery failed for $origin: $error');
      throw AccountFailure.unavailable;
    } finally {
      if (identical(_discovering[origin], pending)) {
        _discovering.remove(origin);
      }
    }
  }

  Future<Map<String, String>> _headers(
    RelayConfig config,
    BuilderlabAccountClient client,
    bool background,
    bool Function() active,
    bool refreshOnly,
    int login,
  ) async {
    final relay = _relayScope(config);
    final pubkey = pubkeyFromNsec(config.nsec);
    if (pubkey == null) throw AccountFailure.denied;
    // A key backup belongs to the account. Start it on first ordinary use,
    // outside the assertion's cancellation scope, even for a fresh token.
    Map<String, String> useToken(String token) {
      final key = (relay: relay, pubkey: pubkey);
      final cached = _cached[key];
      if (!background &&
          !refreshOnly &&
          cached != null &&
          cached.backupPending &&
          cached.token == token &&
          identical(cached.account, client.account) &&
          active() &&
          !_disposed) {
        _cached[key] = (
          token: token,
          receipt: cached.receipt,
          account: cached.account,
          backupPending: false,
        );
        unawaited(organizationBackup?.afterAssertion(config.nsec!, pubkey));
      }
      return {'Nostr-Federated-Identity': 'Bearer $token'};
    }

    while (!_disposed) {
      if (!active()) throw StateError('Relay request expired');
      // Never retry a previous login's key or take a new login's cached token.
      if (login != client.relayLogin) {
        throw AccountFailure.denied;
      }
      final cached = background
          ? null
          : _cached[(relay: relay, pubkey: pubkey)];
      if (cached != null &&
          identical(cached.account, client.account) &&
          cached.receipt.usable(_elapsed(), _now())) {
        return useToken(cached.token);
      }
      final pending = _pending[client];
      if (pending != null) {
        // Only callers that can consume this assertion keep issuance alive.
        if (!background &&
            !pending.background &&
            pending.login == login &&
            pending.relay == relay &&
            pending.pubkey == pubkey) {
          pending.callers.add(active);
        }
        // Different communities share account restoration, never assertions.
        // A background failure is never recorded, so it is never inherited.
        try {
          await pending.operation;
        } on AccountFailure {
          if (!pending.background &&
              pending.login == login &&
              pending.relay == relay &&
              pending.pubkey == pubkey) {
            rethrow;
          }
        }
        continue;
      }
      final callers = [active];
      final operation = _issue(
        config,
        client,
        relay,
        pubkey,
        background,
        () => !_disposed && callers.any((caller) => caller()),
      );
      _pending[client] = (
        operation: operation,
        callers: callers,
        login: login,
        relay: relay,
        pubkey: pubkey,
        background: background,
      );
      try {
        final token = await operation;
        if (token != null) return useToken(token);
      } finally {
        if (identical(_pending[client]?.operation, operation)) {
          _pending.remove(client);
        }
      }
    }
    throw AccountFailure.unavailable;
  }

  Future<String?> _issue(
    RelayConfig config,
    BuilderlabAccountClient account,
    String relay,
    String pubkey,
    bool background,
    bool Function() active,
  ) => BuilderlabAccountClient.whileActive(
    active,
    () => BuilderlabAccountClient.observingRefusals(
      (clockHint) => _acquire(
        config,
        account,
        relay,
        pubkey,
        background,
        active,
        clockHint,
      ),
    ),
  );

  // Only a refusal to this acquisition's own requests supplies [clockHint].
  Future<String?> _acquire(
    RelayConfig config,
    BuilderlabAccountClient account,
    String relay,
    String pubkey,
    bool background,
    bool Function() active,
    int? Function() clockHint,
  ) async {
    final issuingLogin = account.relayLogin;
    try {
      if (account.account == null && await account.restore() == null) {
        if (!active()) return null;
        // A push stop pending at sign-out still gets a few attempts.
        if (!background) throw AccountFailure.signedOut;
        final value = await account.pushStopAssertion(relay, config.nsec!);
        if (_disposed) throw AccountFailure.unavailable;
        return _token(value, pubkey).token;
      }
      if (!active()) return null;
      if (issuingLogin != account.relayLogin) throw AccountFailure.denied;
      final session = account.account!;
      final current = await account.currentIdentity(signer: pubkey);
      if (!active()) return null;
      if (issuingLogin != account.relayLogin) {
        throw AccountFailure.denied;
      }
      final identity = current['identity'];
      if (current['error'] != null) throw AccountFailure.invalidResponse;
      if (identity == null && background) {
        // Issuance can create a binding, and a background caller's key may be
        // one the user discarded. Only foreground use chooses the identity.
        throw AccountFailure.denied;
      } else if (identity == null && identical(account, organization)) {
        // The organization's issuer binds the proven key on first issuance;
        // that binding is how a member's existing key joins the organization.
      } else if (identity == null) {
        // Issuance can create a binding. Reconnect must not silently give a
        // different, unbound hosted account this community's saved identity.
        final AccountIdentitySnapshot? saved;
        try {
          saved = await AccountIdentityStore()
              .forSubject(session.subject)
              .read();
        } on AccountIdentityFailure {
          throw AccountFailure.storage;
        }
        if (saved?.pubkey != pubkey ||
            !saved!.hasBackupFor(
              backend: BuilderlabAccountClient.origin.origin,
              subject: session.subject,
            )) {
          throw AccountFailure.denied;
        }
      } else if (identity is! Map || identity['pubkey_hex'] != pubkey) {
        throw AccountFailure.denied;
      }
      String? token;
      late Duration receipt;
      late Duration deadline;
      for (var attempt = 0; token == null; attempt++) {
        if (!active()) return null;
        if (attempt == _acquireAttempts) throw AccountFailure.unavailable;
        if (issuingLogin != account.relayLogin) {
          throw AccountFailure.denied;
        }
        // Sampled before the request, so time in flight counts against the
        // token's life.
        final requestStart = _elapsed();
        final value = await account.relayAssertion(
          relay,
          config.nsec!,
          expectedSubject: session.subject,
        );
        if (!active()) return null;
        final issued = _token(value, pubkey);
        final iat = issuedAt(issued.token);
        if (iat == null) throw AccountFailure.invalidResponse;
        receipt = _elapsed();
        deadline = localDeadline(
          requestStart: requestStart,
          receipt: receipt,
          wallAtReceipt: _now().millisecondsSinceEpoch ~/ 1000,
          exp: issued.expiry,
          iat: iat,
        );
        // A token with no local lifetime left is never sent: ask again.
        if (deadline > receipt) token = issued.token;
        if (_disposed) throw AccountFailure.unavailable;
      }
      final remaining = (deadline - receipt).inSeconds;
      if (issuingLogin != account.relayLogin) {
        throw AccountFailure.denied;
      }
      // A background caller may be removing this community: it must not clear
      // recovery, back up a discarded key or seed the shared cache.
      if (background) return token;
      final wall = _now();
      _cached.removeWhere((_, entry) => !entry.receipt.usable(receipt, wall));
      final refreshAt =
          deadline - Duration(seconds: remaining > 60 ? 30 : remaining ~/ 2);
      _cached[(relay: relay, pubkey: pubkey)] = (
        token: token,
        receipt: CachedReceipt(receipt, wall, refreshAt - receipt),
        account: account.account!,
        backupPending: identical(account, organization),
      );
      if (_clockHint != null && _matchesFailure(config, pubkey)) {
        _clockHint = null;
        notifyListeners();
      }
      // A media request can obtain an assertion while the socket is offline.
      if (!_needsConnection && failure != AccountFailure.denied) {
        connected(config);
      }
      return token;
    } on AccountFailure catch (error) {
      if (!active()) return null;
      // A browser switch leaves no account until the callback arrives.
      // Only a session expiry belongs in organization recovery during that gap.
      final expired =
          identical(account, organization) &&
          account.account == null &&
          error == AccountFailure.signedOut;
      if (issuingLogin != account.relayLogin && !expired) {
        throw AccountFailure.denied;
      }
      if (!background && !_disposed) {
        _record(
          config,
          pubkey,
          error,
          clockHint: error == AccountFailure.denied ? clockHint() : null,
          account: account,
        );
      }
      rethrow;
    }
  }

  /// The `iat` claim of a compact JWS, or null when it has none or it is
  /// unreadable. A NumericDate, so it may be fractional.
  @visibleForTesting
  static num? issuedAt(String token) {
    final parts = token.split('.');
    if (parts.length != 3) return null;
    try {
      final claims = jsonDecode(
        utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
      );
      final iat = claims is Map ? claims['iat'] : null;
      return iat is num && iat.isFinite ? iat : null;
    } on FormatException {
      return null;
    }
  }

  /// An issued assertion for [pubkey], with its expiry in Unix seconds.
  ({String token, int expiry}) _token(
    Map<String, dynamic> value,
    String pubkey,
  ) {
    final token = value['assertion'];
    final expiry = value['expires_at'];
    if (token is! String ||
        token.isEmpty ||
        token.length > 16384 ||
        token.contains(RegExp(r'[\r\n]')) ||
        value['nostr_pubkey'] != pubkey ||
        expiry is! int ||
        expiry <= _now().millisecondsSinceEpoch ~/ 1000) {
      throw AccountFailure.invalidResponse;
    }
    return (token: token, expiry: expiry);
  }

  /// A stopped socket has no scheduled retry. HTTP authentication cannot
  /// dismiss its recovery prompt, even if a later request changes the error.
  void connectionStopped(RelayConfig config) {
    if (!_disposed &&
        identical(_accountFor(config), account) &&
        _matchesFailure(config, pubkeyFromNsec(config.nsec))) {
      _needsConnection = true;
    }
  }

  /// Clear a scoped failure only after this community actually reconnects.
  void connected(RelayConfig config) {
    if (_disposed ||
        (failedRelay != null &&
            !_matchesFailure(config, pubkeyFromNsec(config.nsec)))) {
      return;
    }
    _clearFailure();
  }

  void _clearFailure() {
    _hintAccount = null;
    _hintSession = null;
    _failureLogin = null;
    _needsConnection = false;
    failure = null;
    failedRelay = null;
    failedPubkey = null;
    _clockHint = null;
    notifyListeners();
  }

  void rejected(
    RelayConfig config,
    String? usedToken, {
    bool terminal = false,
  }) {
    if (!protects(config) || usedToken == null) return;
    _cached.removeWhere((_, entry) => 'Bearer ${entry.token}' == usedToken);
    if (terminal && !_disposed) {
      _record(
        config,
        pubkeyFromNsec(config.nsec),
        AccountFailure.denied,
        account: _accountFor(config),
      );
    }
  }

  void _record(
    RelayConfig config,
    String? pubkey,
    AccountFailure error, {
    int? clockHint,
    BuilderlabAccountClient? account,
  }) {
    // An admission probe must fail for its caller without taking over the
    // active socket's recovery prompt.
    final active = activeConfig?.call();
    if (active != null &&
        (_relayScope(active) != _relayScope(config) ||
            pubkeyFromNsec(active.nsec) != pubkey)) {
      return;
    }
    if (!_matchesFailure(config, pubkey)) _needsConnection = false;
    failedRelay = (active ?? config).baseUrl;
    failedPubkey = pubkey;
    failure = error;
    _clockHint = clockHint;
    _hintAccount = account;
    _hintSession = account?.account;
    _failureLogin = account?.relayLogin;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    organization?.subjectChanges.removeListener(_organizationChanged);
    _cached.clear();
    _discovering.clear();
    _required.clear();
    super.dispose();
  }
}

/// A request dropped before it was sent because its caller no longer
/// wanted it once the sign-in headers were ready.
class HostedRequestExpired extends StateError {
  HostedRequestExpired() : super('Relay request expired');
}

/// Captures the signing context with the request. Never follows redirects with
/// credentials or replays a failed write automatically.
class HostedRelayHttpClient extends http.BaseClient {
  HostedRelayHttpClient(
    this.auth,
    this.config, {
    http.Client? inner,
    this.canSend,
    this.refreshOnly = false,
  }) : _inner = inner ?? newAppHttpClient();
  final HostedRelayAuth auth;
  final RelayConfig config;
  final http.Client _inner;
  final bool Function()? canSend;
  final bool refreshOnly;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final origin = Uri.parse(config.baseUrl);
    final scoped = request.url.origin == origin.origin && auth.protects(config);
    if (scoped) {
      request.followRedirects = false;
      request.headers.addAll(
        await auth.headers(config, canSend: canSend, refreshOnly: refreshOnly),
      );
    }
    if (canSend != null && !canSend!()) throw HostedRequestExpired();
    final response = await _inner.send(request);
    if (scoped &&
        (canSend?.call() ?? true) &&
        (response.statusCode == 401 || response.statusCode == 403)) {
      auth.rejected(config, request.headers['Nostr-Federated-Identity']);
    }
    return response;
  }

  @override
  void close() => _inner.close();
}

/// When a cached assertion arrived, on the monotonic and the wall clock, and
/// how long it may be reused.
@visibleForTesting
class CachedReceipt {
  const CachedReceipt(this.monotonic, this.wall, this.budget);
  final Duration monotonic;
  final DateTime wall;
  final Duration budget;

  /// Still reusable at [now] and [wallNow]. The monotonic clock stops while
  /// the device sleeps, so the wall clock bounds it too; a wall clock set
  /// back counts as no time passed.
  bool usable(Duration now, DateTime wallNow) {
    final byWall = wallNow.difference(wall);
    final elapsed = now - monotonic;
    return (byWall > elapsed ? byWall : elapsed) < budget;
  }
}

/// The local monotonic deadline of an assertion requested at [requestStart]
/// and received at [receipt], with the wall clock at [wallAtReceipt] (Unix
/// seconds): the issuer's lifetime (`exp − iat`) counted from before the
/// request was sent, capped by [exp] against the local wall clock. The first
/// bound keeps a skewed phone clock from stretching the token; the second
/// keeps a short session-capped token from outliving its `exp`. A deadline
/// at or before [receipt] means no lifetime is left.
@visibleForTesting
Duration localDeadline({
  required Duration requestStart,
  required Duration receipt,
  required int wallAtReceipt,
  required int exp,
  required num iat,
}) {
  final byExp = receipt + Duration(seconds: max(0, exp - wallAtReceipt));
  final byLifetime =
      requestStart + Duration(seconds: max(0, (exp - iat).floor()));
  return byLifetime < byExp ? byLifetime : byExp;
}
