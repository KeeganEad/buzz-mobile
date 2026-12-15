import DeviceCheck
import Foundation

/// Durable installation authority, deliberately separate from portable member keys.
public struct BuzzPushLifecycleState: Codable, Equatable, Sendable {
  public var epoch: String
  public var anchorKeyID: String?
  public var adoptLegacy: Bool
  public var installationIds: [String: String]
  public var resetPending: Bool

  public init(
    epoch: String, anchorKeyID: String?, adoptLegacy: Bool,
    installationIds: [String: String], resetPending: Bool
  ) {
    self.epoch = epoch
    self.anchorKeyID = anchorKeyID
    self.adoptLegacy = adoptLegacy
    self.installationIds = installationIds
    self.resetPending = resetPending
  }
}

public enum BuzzPushLifecycleError: Error {
  case staleEpoch
  case invalidInstallationOrigins
}

public protocol BuzzPushLifecycleStoring {
  /// Missing is distinct from a failed, locked or malformed read.
  func lifecycleState() throws -> BuzzPushLifecycleState?
  func saveLifecycleState(_ state: BuzzPushLifecycleState) throws
  func legacyLifecycleGrants() throws -> [BuzzPushEndpointGrantRecord]
  /// Local quarantine only. Never revoke gateway or relay authority here.
  func resetLifecycleAuthority() throws
}

/// One process-wide instance is shared by foreground and headless bridges.
/// The explicit FIFO lock spans suspension points (actor isolation alone does
/// not serialize App Attest counters or enrollment response-loss journals).
public actor BuzzPushLifecycle {
  private let store: BuzzPushLifecycleStoring
  private let probe: (String) async throws -> Void
  // Cache only successful continuity for this exact durable epoch/anchor.
  // Storage is still read on every operation: a locked/corrupt read, pending
  // reset or changed epoch must never be hidden by a process-local success.
  private var verifiedAnchor: (epoch: String, keyID: String)?
  private var busy = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  public init(store: BuzzPushLifecycleStoring, accessGroup: String?) {
    self.store = store
    let provider = BuzzDCAppAttestProvider(
      keyIdStore: BuzzAppAttestKeyIdKeychainStore(accessGroup: accessGroup))
    self.probe = { keyID in
      // Fresh local, domain-separated challenge; no network or delegation renewal.
      let challenge = Data(("buzz.push.lifecycle-continuity.v1:" + UUID().uuidString).utf8)
      _ = try await provider.assertion(keyId: keyID, clientData: challenge)
    }
  }

  init(store: BuzzPushLifecycleStoring, probe: @escaping (String) async throws -> Void) {
    self.store = store
    self.probe = probe
  }

  public func resolve() async throws -> BuzzPushLifecycleState {
    try await withVerifiedLifecycle { $0 }
  }

  /// All grant reads, enrollment and snapshot push-policy exports use this gate.
  public func withVerifiedLifecycle<T>(
    onUnavailable: () -> Void = {},
    _ operation: (BuzzPushLifecycleState) async throws -> T
  ) async throws -> T {
    await acquire()
    defer { release() }
    do {
      let state = try await resolveUnlocked()
      return try await operation(state)
    } catch {
      onUnavailable()
      throw error
    }
  }

  /// Enrollment runs inside the same critical section, including pinning the
  /// first successfully enrolled key before exposing its grant. Never replace
  /// an established anchor just because the mutable key-ID slot rolled over.
  public func enroll(
    expectedEpoch: String? = nil,
    _ operation: () async throws -> BuzzPushEndpointGrantRecord
  ) async throws -> BuzzPushEndpointGrantRecord {
    await acquire()
    defer { release() }
    var state = try await resolveUnlocked()
    if let expectedEpoch, expectedEpoch != state.epoch {
      throw BuzzPushLifecycleError.staleEpoch
    }
    let record = try await operation()
    if state.anchorKeyID == nil {
      state.anchorKeyID = record.appAttestKeyId
      try store.saveLifecycleState(state)
    }
    return record
  }

  private func resolveUnlocked() async throws -> BuzzPushLifecycleState {
    var state = try store.lifecycleState()
    if verifiedAnchor?.epoch != state?.epoch || verifiedAnchor?.keyID != state?.anchorKeyID {
      verifiedAnchor = nil
    }
    if state == nil {
      let records = try store.legacyLifecycleGrants()
      let epoch = UUID().uuidString
      var adoptedKeyID: String?
      var triedKeys = Set<String>()
      // Only first adoption may consider multiple historically attested keys.
      // Stable, unique probes are bounded by the stored successful grants;
      // expired grants still prove enrollment, not current delivery authority.
      for candidate in records.sorted(by: {
        ($0.relayOrigin, $0.gatewayOrigin, $0.appAttestKeyId)
          < ($1.relayOrigin, $1.gatewayOrigin, $1.appAttestKeyId)
      }) {
        guard triedKeys.insert(candidate.appAttestKeyId).inserted else { continue }
        do {
          try await verifyAnchor(epoch: epoch, keyID: candidate.appAttestKeyId)
          adoptedKeyID = candidate.appAttestKeyId
          break
        } catch {
          // Transient/unsupported failures fail closed, never skip to another
          // key or authorize rotation. Only definitive invalidKey can advance.
          guard Self.isEstablishedKeyLoss(error) else { throw error }
        }
      }
      if let adoptedKeyID {
        var ids: [String: String] = [:]
        // Storage appends replacements: keep the latest stored ID per relay.
        // Generations from different gateways are not a shared clock. All
        // adopted IDs are legacy-grandfathered, not exclusive ownership claims.
        for record in records {
          let origin = try Self.canonicalRelayOrigin(record.relayOrigin)
          ids[origin] = record.installationId
        }
        state = BuzzPushLifecycleState(
          epoch: epoch,
          anchorKeyID: adoptedKeyID, adoptLegacy: true,
          installationIds: ids, resetPending: false)
      } else {
        state = freshState()
      }
      try store.saveLifecycleState(state!)
    } else if let anchor = state?.anchorKeyID {
      do {
        try await verifyAnchor(epoch: state!.epoch, keyID: anchor)
      } catch {
        guard Self.isEstablishedKeyLoss(error) else { throw error }
        state = freshState()
        // Commit the new epoch before clearing anything; retry completes this
        // same reset, rather than allocating another installation identity.
        try store.saveLifecycleState(state!)
      }
    } else if state?.resetPending == false, let record = try store.legacyLifecycleGrants().first {
      // Enrollment may have saved a successful grant just before process death
      // prevented pinning. This is not an unattested generateKey identifier.
      do {
        try await verifyAnchor(epoch: state!.epoch, keyID: record.appAttestKeyId)
        state!.anchorKeyID = record.appAttestKeyId
      } catch {
        guard Self.isEstablishedKeyLoss(error) else { throw error }
        state = freshState()
      }
      try store.saveLifecycleState(state!)
    }
    if state!.resetPending {
      try store.resetLifecycleAuthority()
      state!.resetPending = false
      try store.saveLifecycleState(state!)
    }
    // Older builds froze raw relay URLs. Repair only that representation,
    // after continuity succeeds, and commit before exposing authority to Dart.
    let repaired = try canonicalInstallationIds(state!.installationIds)
    if repaired != state!.installationIds {
      state!.installationIds = repaired
      try store.saveLifecycleState(state!)
    }
    return state!
  }

  private func canonicalInstallationIds(_ saved: [String: String]) throws -> [String: String] {
    var candidates: [String: Set<String>] = [:]
    for (relay, id) in saved {
      let origin = try Self.canonicalRelayOrigin(relay)
      candidates[origin, default: []].insert(id)
    }
    var result = candidates.compactMapValues { $0.count == 1 ? $0.first : nil }
    let conflicts = candidates.filter { $0.value.count > 1 }
    if !conflicts.isEmpty {
      // A dictionary has lost historical order. Recover the old latest-stored
      // rule only from grants whose exact raw origin/ID pair was frozen here.
      // Never import a new origin or ID from mutable post-adoption grants.
      for record in try store.legacyLifecycleGrants() {
        guard saved[record.relayOrigin] == record.installationId else { continue }
        let origin = try Self.canonicalRelayOrigin(record.relayOrigin)
        if conflicts[origin] != nil { result[origin] = record.installationId }
      }
      guard conflicts.keys.allSatisfy({ result[$0] != nil }) else {
        throw BuzzPushLifecycleError.invalidInstallationOrigins
      }
    }
    return result
  }

  /// Matches Dart canonicalBuzzPushRelayOrigin: HTTP aliases become WebSocket
  /// origins, host/scheme are lowercase, and only the mapped default port drops.
  private static func canonicalRelayOrigin(_ value: String) throws -> String {
    guard var components = URLComponents(string: value),
      let host = components.host, !host.isEmpty,
      components.user == nil, components.password == nil,
      components.query == nil, components.fragment == nil,
      components.path.isEmpty || components.path == "/"
    else { throw BuzzPushLifecycleError.invalidInstallationOrigins }
    let defaultPort: Int
    switch components.scheme?.lowercased() {
    case "wss", "https":
      components.scheme = "wss"
      defaultPort = 443
    case "ws", "http":
      components.scheme = "ws"
      defaultPort = 80
    default: throw BuzzPushLifecycleError.invalidInstallationOrigins
    }
    components.host = host.lowercased()
    if components.port == defaultPort { components.port = nil }
    components.path = ""
    guard let origin = components.string else {
      throw BuzzPushLifecycleError.invalidInstallationOrigins
    }
    return origin
  }

  private func verifyAnchor(epoch: String, keyID: String) async throws {
    if let verifiedAnchor, verifiedAnchor.epoch == epoch, verifiedAnchor.keyID == keyID { return }
    // Never cache a failed probe, including transient/unsupported failures.
    verifiedAnchor = nil
    try await probe(keyID)
    verifiedAnchor = (epoch, keyID)
  }

  private func freshState() -> BuzzPushLifecycleState {
    verifiedAnchor = nil
    return BuzzPushLifecycleState(
      epoch: UUID().uuidString, anchorKeyID: nil,
      adoptLegacy: false, installationIds: [:], resetPending: true)
  }

  private static func isEstablishedKeyLoss(_ error: Error) -> Bool {
    let error = error as NSError
    return error.domain == DCError.errorDomain && error.code == DCError.invalidKey.rawValue
  }

  private func acquire() async {
    if !busy {
      busy = true
      return
    }
    await withCheckedContinuation { waiters.append($0) }
  }

  private func release() {
    if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
  }
}
