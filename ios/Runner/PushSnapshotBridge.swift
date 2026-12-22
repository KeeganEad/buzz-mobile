import BuzzPushKit
import Flutter
import Foundation
import Intents
import UserNotifications

final class BuzzPushSnapshotBridge {
  private let containerURL: () -> URL?
  private let endpointGrantStore: BuzzPushEndpointGrantKeychainStore
  private let interactionDeletionDeadline: BuzzInteractionDeletionDeadline
  private let keychainAccessGroup: String?
  private let replaceSigningKeys: ([String: String], String?) throws -> Void
  // Flutter awaits every call here, and the age-gate restore runs during app
  // launch, when this process is busiest. At utility QoS these replies were the
  // lowest-priority work in the process and stalled for over 10 s on saturated
  // CI hosts while main-thread work kept moving; user-initiated is the class
  // for work a caller is waiting on.
  private let queue = DispatchQueue(
    label: "xyz.block.buzz.push-snapshot",
    qos: .userInitiated
  )
  private lazy var store: BuzzPushPresentationCacheStore? = {
    guard let container = containerURL() else { return nil }
    return BuzzPushPresentationCacheStore(containerURL: container)
  }()
  private let ageRestrictionSession = BuzzAgeRestrictionSession()
  private let loadSigningKey: @Sendable (String, String?) -> String?
  /// Optional presentation state with its own serial queue, so a slow or failed
  /// verified-name write never delays the required snapshot. Used only on `queue`.
  private lazy var verifiedNameWriter: BuzzVerifiedNameWriter? = {
    guard let container = containerURL() else { return nil }
    let loadSigningKey = self.loadSigningKey
    let accessGroup = keychainAccessGroup
    return BuzzVerifiedNameWriter(containerURL: container) { loadSigningKey($0, accessGroup) }
  }()

  init(
    appGroupIdentifier: String?,
    endpointGrantStore: BuzzPushEndpointGrantKeychainStore,
    keychainAccessGroup: String?,
    containerURL: (() -> URL?)? = nil,
    replaceSigningKeys: @escaping ([String: String], String?) throws -> Void =
      BuzzPushKeychain.replace(signingKeys:accessGroup:),
    loadSigningKey: @escaping @Sendable (String, String?) -> String? =
      BuzzPushKeychain.signingKey(communityID:accessGroup:),
    interactionDeletionDeadline: BuzzInteractionDeletionDeadline =
      BuzzInteractionDeletionDeadline(
        timeout: 5,
        deleteAllInteractions: { completion in
          INInteraction.deleteAll(completion: completion)
        },
        scheduleTimeout: { delay, action in
          DispatchQueue.global(qos: .userInitiated).asyncAfter(
            deadline: .now() + delay,
            execute: action
          )
        }
      )
  ) {
    self.containerURL = containerURL ?? {
      guard let appGroupIdentifier else { return nil }
      return FileManager.default.containerURL(
        forSecurityApplicationGroupIdentifier: appGroupIdentifier)
    }
    self.endpointGrantStore = endpointGrantStore
    self.keychainAccessGroup = keychainAccessGroup
    self.replaceSigningKeys = replaceSigningKeys
    self.interactionDeletionDeadline = interactionDeletionDeadline
    self.loadSigningKey = loadSigningKey
  }

  @discardableResult
  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) -> Bool {
    if call.method == "restoreAgeRestrictedNotifications" {
      queue.async { [self] in
        ageRestrictionSession.release()
        BuzzInteractionCleanupRetry(
          containerURL: containerURL(), deletion: interactionDeletionDeadline
        ).retryPending { error in
          Self.complete(result, value: error.map {
            FlutterError(code: "interaction_cleanup_retry_failed",
              message: "Unable to finish pending interaction cleanup.",
              details: $0.localizedDescription)
          })
        }
      }
      return true
    }
    if call.method == "purgeAgeRestrictedNotifications" {
      purgeAgeRestrictedNotifications(result: result)
      return true
    }
    guard call.method == "syncPushSnapshot",
      let arguments = call.arguments as? [String: Any],
      let section = arguments["section"] as? String
    else {
      return false
    }
    switch section {
    case "communities":
      syncCommunities(arguments, result: result)
    case "organizationSession":
      syncOrganizationSession(arguments, result: result)
    case "hostedSession":
      syncHostedSession(arguments, result: result)
    case "verifiedNames":
      syncVerifiedNames(arguments, result: result)
    default: return false
    }
    return true
  }

  /// Hands one verified-name frame to the optional writer. The app sends it as
  /// JSON bytes in `frame`, encoded off its UI isolate, and the writer decodes
  /// them on its own queue. Only a committed frame completes without an error,
  /// so the app sends anything else again. Always claim the section: an
  /// unhandled call would look like a successful send.
  private func syncVerifiedNames(_ arguments: [String: Any], result: @escaping FlutterResult) {
    let frame = (arguments["frame"] as? FlutterStandardTypedData)?.data
    // Hop through `queue` so a frame sent right after a community sync is
    // admitted against the snapshot that sync wrote.
    queue.async { [weak self] in
      guard let writer = self?.verifiedNameWriter else {
        Self.complete(result, value: Self.verifiedNamesError(for: nil))
        return
      }
      guard let frame else {
        Self.complete(result, value: Self.verifiedNamesError(for: .rejected))
        return
      }
      writer.apply(frame: frame) { outcome in
        Self.complete(result, value: Self.verifiedNamesError(for: outcome))
      }
    }
  }

  static func verifiedNamesError(for outcome: BuzzVerifiedNameWriter.Outcome?) -> FlutterError? {
    switch outcome {
    case .committed:
      return nil
    case .notCurrent:
      return FlutterError(code: "verified_names_not_current",
        message: "The verified names are for a sign-in that is no longer current.", details: nil)
    case .rejected:
      return FlutterError(code: "verified_names_rejected",
        message: "The verified names failed validation.", details: nil)
    case .failed:
      return FlutterError(code: "verified_names_failed",
        message: "Unable to save the verified names.", details: nil)
    case nil:
      return FlutterError(code: "verified_names_unavailable",
        message: "The notification container is unavailable.", details: nil)
    }
  }

  private func purgeAgeRestrictedNotifications(result: @escaping FlutterResult) {
    queue.async { [weak self] in
      do {
        guard let self, let container = containerURL() else {
          throw NSError(
            domain: "BuzzPushSnapshotBridge",
            code: 1,
            userInfo: [
              NSLocalizedDescriptionKey: "The age-restriction session container is unavailable."
            ]
          )
        }
        try ageRestrictionSession.restrict(containerURL: container)
        // Preserve snapshots and credentials. Restriction authority expires
        // with this process even when cleanup or a later storage read fails.
        let center = UNUserNotificationCenter.current()
        center.removeAllDeliveredNotifications()
        center.removeAllPendingNotificationRequests()
        BuzzInteractionCleanupRetry(
          containerURL: container, deletion: interactionDeletionDeadline
        ).request { error in
          Self.complete(
            result,
            value: error.map {
              FlutterError(
                code: "age_restriction_purge_failed",
                message: "Unable to suppress and purge restricted notifications.",
                details: $0.localizedDescription
              )
            }
          )
        }
      } catch {
        Self.complete(
          result,
          value: FlutterError(
            code: "age_restriction_purge_failed",
            message: "Unable to suppress and purge restricted notifications.",
            details: error.localizedDescription
          )
        )
      }
    }
  }

  /// Shares the organization account session with the notification extension, or removes it
  /// when the app has none, so the extension can mint NIP-FI assertions for organization relays.
  private func syncOrganizationSession(
    _ arguments: [String: Any],
    result: @escaping FlutterResult
  ) {
    let session: BuzzOrganizationSession?
    if arguments["credential"] is NSNull || arguments["credential"] == nil {
      session = nil
    } else if let origin = arguments["origin"] as? String,
      let credential = arguments["credential"] as? String, !credential.isEmpty,
      credential.utf8.count <= 512,
      let relayHosts = arguments["relayHosts"] as? [String], !relayHosts.isEmpty
    {
      session = BuzzOrganizationSession(
        origin: origin, credential: credential, relayHosts: relayHosts)
    } else {
      result(
        FlutterError(
          code: "invalid_arguments",
          message: "Expected an organization origin, credential and relay hosts.",
          details: nil
        )
      )
      return
    }
    queue.async { [weak self] in
      do {
        try BuzzPushKeychain.replace(
          organizationSession: session, accessGroup: self?.keychainAccessGroup)
        Self.complete(result, value: nil)
      } catch {
        Self.complete(
          result,
          value: FlutterError(
            code: "snapshot_sync_failed",
            message: "Unable to share the organization session.",
            details: error.localizedDescription
          )
        )
      }
    }
  }

  /// Shares the hosted account session with the notification extension, or removes it, so the
  /// extension can mint NIP-FI assertions for hosted communities that enforce it.
  private func syncHostedSession(
    _ arguments: [String: Any],
    result: @escaping FlutterResult
  ) {
    let session: BuzzOrganizationSession?
    if arguments["credential"] is NSNull || arguments["credential"] == nil {
      session = nil
    } else if let origin = arguments["origin"] as? String,
      let credential = arguments["credential"] as? String, !credential.isEmpty,
      credential.utf8.count <= 512,
      let relayDomains = arguments["relayDomains"] as? [String], !relayDomains.isEmpty,
      let communityDomain = arguments["communityDomain"] as? String, !communityDomain.isEmpty
    {
      session = BuzzOrganizationSession(
        origin: origin, credential: credential, relayHosts: [], relayDomains: relayDomains,
        communityDomain: communityDomain)
    } else {
      result(
        FlutterError(
          code: "invalid_arguments",
          message: "Expected a hosted origin, credential, relay domains and community domain.",
          details: nil
        )
      )
      return
    }
    queue.async { [weak self] in
      do {
        try BuzzPushKeychain.replace(
          organizationSession: session, accessGroup: self?.keychainAccessGroup,
          account: BuzzOrganizationSession.hostedKeychainAccount)
        Self.complete(result, value: nil)
      } catch {
        Self.complete(
          result,
          value: FlutterError(
            code: "snapshot_sync_failed",
            message: "Unable to share the hosted session.",
            details: error.localizedDescription
          )
        )
      }
    }
  }

  private func syncCommunities(
    _ arguments: [String: Any],
    result: @escaping FlutterResult
  ) {
    guard let communities = arguments["communities"] as? [[String: Any]],
      let signingKeys = arguments["signingKeys"] as? [String: String],
      communities.count <= BuzzPushPresentationCacheStore.maximumCommunities
    else {
      result(
        FlutterError(
          code: "invalid_arguments",
          message: "Expected bounded communities and signing keys.",
          details: nil
        )
      )
      return
    }
    queue.async { [weak self] in
      do {
        guard let self else {
          Self.complete(result, value: nil)
          return
        }
        guard let store else {
          Self.complete(result, value: nil)
          return
        }
        // Relay-metadata enrichment is optional presentation state. A damaged
        // grant cache must not block the core NSE snapshot and key update.
        let grants = (try? endpointGrantStore.records()) ?? []
        let enriched = communities.map { community -> [String: Any] in
          var community = community
          guard let relayURL = community["relayUrl"] as? String,
            let relayMetadataPubkey = Self.relayMetadataPubkey(
              relayURL: relayURL,
              grants: grants
            )
          else { return community }
          community["relayMetadataPubkey"] = relayMetadataPubkey
          return community
        }
        let data = try JSONSerialization.data(withJSONObject: enriched, options: [.sortedKeys])
        let decoded = try JSONDecoder().decode([PushLeaseCommunity].self, from: data)
        // Ordinary snapshot maintenance never changes age access.
        let savedScopes = try store.replaceCommunities(decoded)
        try replaceSigningKeys(signingKeys, keychainAccessGroup)
        // No receipt on a partial failure or for a scope without its matching key.
        // Use the scopes this write installed rather than rereading the file.
        let receipts = savedScopes.compactMapValues { scope in
          scope.matchesAccountKey(signingKeys[scope.communityID]) ? scope.sessionID : nil
        }
        // Reclaim verified names for sign-ins this write ended, after any frame
        // already queued. The sweep rereads the saved snapshot itself.
        verifiedNameWriter?.sweep()
        Self.complete(result, value: receipts)
      } catch {
        Self.complete(
          result,
          value: FlutterError(
            code: "snapshot_sync_failed",
            message: "Unable to sync push community state.",
            details: error.localizedDescription
          )
        )
      }
    }
  }

  static func relayMetadataPubkey(
    relayURL: String,
    grants: [BuzzPushEndpointGrantRecord]
  ) -> String? {
    guard let origin = BuzzPushPresentationCacheStore.canonicalRelayOrigin(relayURL) else {
      return nil
    }
    return grants.filter {
      BuzzPushPresentationCacheStore.canonicalRelayOrigin($0.relayOrigin) == origin
    }.max {
      $0.generation < $1.generation
    }?.relayMetadataPubkey
  }

  private static func complete(_ result: @escaping FlutterResult, value: Any?) {
    DispatchQueue.main.async {
      result(value)
    }
  }
}
