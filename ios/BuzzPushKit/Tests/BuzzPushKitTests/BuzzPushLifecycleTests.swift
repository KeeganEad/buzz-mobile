import DeviceCheck
import Foundation
import Testing

@testable import BuzzPushKit

struct BuzzPushLifecycleTests {
  @Test(arguments: [false, true])
  func `Upgrade pins successful grant key and never follows rollover or token changes`(
    historicalRollover: Bool
  ) async throws {
    let store = LifecycleMemoryStore()
    // Expired grants still prove successful native enrollment. Array order is
    // deliberately not probe order; the repeated dead key must be tried once.
    let records = historicalRollover
      ? [
        grant(key: "attested-anchor", installationID: "previous-address", generation: 99),
        grant(key: "a-invalid-old", relay: "wss://a.example"),
        grant(key: "a-invalid-old", relay: "wss://b.example"),
        grant(key: "attested-anchor"),
      ]
      : [grant(key: "attested-anchor")]
    store.grants = records
    let probes = ProbeLog()
    let lifecycle = BuzzPushLifecycle(store: store) { key in
      await probes.append(key)
      if key == "a-invalid-old" { throw DCError(.invalidKey) }
    }
    let adopted = try await lifecycle.resolve()
    #expect(adopted.adoptLegacy)
    #expect(adopted.anchorKeyID == "attested-anchor")
    var expectedIDs = ["wss://relay.example": "legacy-address"]
    if historicalRollover {
      expectedIDs["wss://a.example"] = "legacy-address"
      expectedIDs["wss://b.example"] = "legacy-address"
    }
    #expect(adopted.installationIds == expectedIDs)
    // Adoption is a local continuity probe only: no enrollment/renewal, grant
    // replacement or quarantine; all historical IDs remain grandfathered.
    #expect(store.grants == records)
    #expect(store.saves == 1)
    store.grants = [grant(key: "rolled-over-key")]
    let restarted = BuzzPushLifecycle(store: store) { await probes.append($0) }
    #expect(try await restarted.resolve() == adopted)
    let expectedProbes = historicalRollover
      ? ["a-invalid-old", "attested-anchor", "attested-anchor"]
      : ["attested-anchor", "attested-anchor"]
    #expect(await probes.keys == expectedProbes)
    #expect(store.resets == 0)

    // With no pinned lifecycle yet, only loss of every historical candidate
    // permits fresh authority. No transient failure may take this path.
    let restored = LifecycleMemoryStore()
    restored.grants = records
    let lostProbes = ProbeLog()
    let lost = BuzzPushLifecycle(store: restored) { key in
      await lostProbes.append(key)
      throw DCError(.invalidKey)
    }
    let fresh = try await lost.resolve()
    #expect(!fresh.adoptLegacy)
    #expect(fresh.anchorKeyID == nil)
    #expect(fresh.installationIds.isEmpty)
    #expect(restored.resets == 1)
    #expect(await lostProbes.keys == (historicalRollover
      ? ["a-invalid-old", "attested-anchor"] : ["attested-anchor"]))
  }

  @Test func `Lost established anchor rotates once and reset retries keep the committed epoch`()
    async throws
  {
    let store = LifecycleMemoryStore()
    store.grants = [grant(key: "old-key"), grant(key: "other-usable-key")]
    store.state = BuzzPushLifecycleState(
      epoch: UUID().uuidString,
      anchorKeyID: "old-key", adoptLegacy: true, installationIds: ["wss://relay.example": "old"],
      resetPending: false)
    let oldEpoch = store.state!.epoch
    store.failReset = true
    let probes = ProbeLog()
    let lifecycle = BuzzPushLifecycle(store: store) { key in
      await probes.append(key)
      if key == "old-key" { throw DCError(.invalidKey) }
      Issue.record("Established anchor must never hand off to another usable grant key")
    }
    await #expect(throws: LifecycleFailure.self) { try await lifecycle.resolve() }
    #expect(await probes.keys == ["old-key"])
    let committed = try #require(store.state)
    #expect(committed.epoch != oldEpoch)
    #expect(committed.resetPending)
    store.failReset = false
    let restarted = BuzzPushLifecycle(store: store) { _ in
      Issue.record("Must not probe an initializing key")
    }
    let ready = try await restarted.resolve()
    #expect(ready.epoch == committed.epoch)
    #expect(!ready.adoptLegacy)
    #expect(ready.installationIds.isEmpty)
    #expect(!ready.resetPending)
    #expect(store.grants.isEmpty)
    #expect(try await restarted.resolve() == ready)
  }

  @Test func `Missing native authority initializes without probing generated but unattested keys`()
    async throws
  {
    let store = LifecycleMemoryStore()
    let lifecycle = BuzzPushLifecycle(store: store) { _ in throw DCError(.invalidKey) }
    let initial = try await lifecycle.resolve()
    #expect(!initial.adoptLegacy)
    #expect(store.resets == 1)
    // Failed enrollment/unsupported App Attest never creates another epoch.
    await #expect(throws: DCError.self) {
      try await lifecycle.enroll { throw DCError(.invalidKey) }
    }
    #expect(try await lifecycle.resolve() == initial)
    await #expect(throws: BuzzPushLifecycleError.self) {
      try await lifecycle.enroll(expectedEpoch: "stale-epoch") {
        Issue.record("Stale caller must not enroll")
        return grant(key: "unreachable")
      }
    }
    let record = grant(key: "new-successful-key")
    _ = try await lifecycle.enroll {
      store.grants = [record]
      return record
    }
    #expect(store.state?.epoch == initial.epoch)
    #expect(store.state?.anchorKeyID == "new-successful-key")

    // Crash between saving a grant and pinning it recovers that successful
    // authority rather than ever probing a mutable generateKey slot.
    store.state?.anchorKeyID = nil
    let recovery = BuzzPushLifecycle(store: store) { key in
      #expect(key == "new-successful-key")
    }
    let recovered = try await recovery.resolve()
    #expect(recovered.epoch == initial.epoch)
    #expect(recovered.anchorKeyID == "new-successful-key")
  }

  @Test func `Unavailable reads and transient or unsupported probes never authorize push or reset`()
    async throws
  {
    for failure in [
      LifecycleFailure.unavailable as Error,
      DCError(.serverUnavailable), BuzzDevPushEnrollmentError.appAttestUnsupported,
    ] {
      for invalidFirst in [false, true] {
        let store = LifecycleMemoryStore()
        store.grants = [
          grant(key: "old", relay: "wss://b.example"),
          grant(key: "usable", relay: "wss://c.example"),
        ]
        if invalidFirst { store.grants.append(grant(key: "invalid", relay: "wss://a.example")) }
        let probes = ProbeLog()
        let lifecycle = BuzzPushLifecycle(store: store) { key in
          await probes.append(key)
          if key == "invalid" { throw DCError(.invalidKey) }
          if key == "old" { throw failure }
          Issue.record("Transient or unsupported failure must not skip to a usable key")
        }
        var exposed = false
        do {
          _ = try await lifecycle.withVerifiedLifecycle { _ in exposed = true }
          Issue.record("Probe must fail closed")
        } catch {}
        #expect(!exposed)
        #expect(await probes.keys == (invalidFirst ? ["invalid", "old"] : ["old"]))
        #expect(store.state == nil)
        #expect(store.resets == 0)
      }
    }
    let store = LifecycleMemoryStore()
    store.failRead = true
    let lifecycle = BuzzPushLifecycle(store: store) { _ in Issue.record("Read failed before probe")
    }
    await #expect(throws: LifecycleFailure.self) { try await lifecycle.resolve() }
    #expect(store.state == nil)
    #expect(store.resets == 0)
    store.failRead = false
    store.failGrantsRead = true
    await #expect(throws: LifecycleFailure.self) { try await lifecycle.resolve() }
    #expect(store.state == nil)
    #expect(store.resets == 0)
    store.failGrantsRead = false

    // The failed cleanup callback runs inside the same serialized gate; it
    // cannot race a later verified export.
    store.failRead = false
    store.grants = [grant(key: "anchor")]
    let unavailable = BuzzPushLifecycle(store: store) { _ in throw DCError(.serverUnavailable) }
    var suppressed = false
    do {
      _ = try await unavailable.withVerifiedLifecycle(onUnavailable: { suppressed = true }) { _ in
        Issue.record("Unverified export must not execute")
      }
    } catch {}
    #expect(suppressed)
  }

  @Test func `Continuity probe cannot interleave with enrollment assertion work`() async throws {
    let store = LifecycleMemoryStore()
    let probes = ProbeLog()
    let lifecycle = BuzzPushLifecycle(store: store) { await probes.append($0) }
    _ = try await lifecycle.resolve()
    let gate = SuspensionGate()
    let enrollment = Task {
      try await lifecycle.enroll {
        await gate.enterAndWait()
        let enrolled = grant(key: "new-anchor")
        store.grants = [enrolled]
        return enrolled
      }
    }
    await gate.waitUntilEntered()
    let resolve = Task { try await lifecycle.resolve() }
    // A second gate call cannot execute until enrollment has completed. No
    // sleeps/timers: completion after release observes the serialized count.
    #expect(await probes.keys.isEmpty)
    await gate.release()
    _ = try await enrollment.value
    _ = try await resolve.value
    #expect(await probes.keys == ["new-anchor"])
    #expect(store.state?.anchorKeyID == "new-anchor")
  }

  @Test func `Successful continuity is cached only for the durable epoch and pinned anchor`() async throws {
    let store = LifecycleMemoryStore()
    store.grants = [grant(key: "anchor")]
    let probes = ProbeLog()
    let lifecycle = BuzzPushLifecycle(store: store) { await probes.append($0) }
    let initial = try await lifecycle.resolve()
    _ = try await lifecycle.resolve()
    _ = try await lifecycle.enroll { grant(key: "rollover") }
    _ = try await lifecycle.withVerifiedLifecycle { $0 }
    #expect(await probes.keys == ["anchor"])
    #expect(store.reads == 4)
    #expect(store.state == initial)

    // A cached success is never a cached Keychain read or an epoch fence.
    store.failRead = true
    await #expect(throws: LifecycleFailure.self) {
      try await lifecycle.withVerifiedLifecycle { _ in Issue.record("Locked storage exposed authority") }
    }
    await #expect(throws: LifecycleFailure.self) {
      try await lifecycle.enroll {
        Issue.record("Locked storage enrolled using cached continuity")
        return grant(key: "unreachable")
      }
    }
    store.failRead = false
    await #expect(throws: BuzzPushLifecycleError.self) {
      try await lifecycle.enroll(expectedEpoch: "stale") {
        Issue.record("Stale caller enrolled using cached continuity")
        return grant(key: "unreachable")
      }
    }
    #expect(try await lifecycle.resolve() == initial)
    #expect(await probes.keys == ["anchor"])

    store.state?.epoch = UUID().uuidString
    _ = try await lifecycle.resolve()
    store.state?.anchorKeyID = "other-anchor"
    _ = try await lifecycle.resolve()
    #expect(await probes.keys == ["anchor", "anchor", "other-anchor"])
    // Missing storage cannot resurrect cached authority, either.
    store.state = nil
    store.grants = []
    let fresh = try await lifecycle.resolve()
    #expect(fresh.epoch != initial.epoch)
    #expect(!fresh.adoptLegacy)
    #expect(fresh.anchorKeyID == nil)
    #expect(store.resets == 1)
  }

  @Test func `Failed continuity is retried and never cached`() async throws {
    let store = LifecycleMemoryStore()
    store.grants = [grant(key: "anchor")]
    let probes = ProbeLog()
    let lifecycle = BuzzPushLifecycle(store: store) { key in
      await probes.append(key)
      if await probes.keys.count < 3 { throw DCError(.serverUnavailable) }
    }
    for _ in 0..<2 {
      await #expect(throws: DCError.self) { try await lifecycle.resolve() }
      #expect(store.state == nil)
    }
    let ready = try await lifecycle.resolve()
    #expect(try await lifecycle.resolve() == ready)
    #expect(await probes.keys == ["anchor", "anchor", "anchor"])
    #expect(store.resets == 0)
  }

  @Test func `Epoch and anchor commits fail closed and resume without exposing uncommitted state`() async throws {
    // Both initial adoption and lost-key rotation must commit before use.
    for adopting in [false, true] {
      let store = LifecycleMemoryStore()
      store.grants = [grant(key: "anchor")]
      if !adopting {
        store.state = BuzzPushLifecycleState(
          epoch: UUID().uuidString, anchorKeyID: "anchor", adoptLegacy: true,
          installationIds: ["wss://relay.example": "old"], resetPending: false)
      }
      let original = store.state
      let lifecycle = BuzzPushLifecycle(store: store) { _ in
        if !adopting { throw DCError(.invalidKey) }
      }
      store.failSave = true
      await #expect(throws: LifecycleFailure.self) {
        try await lifecycle.withVerifiedLifecycle { _ in Issue.record("Uncommitted epoch exposed") }
      }
      #expect(store.state == original)
      #expect(store.resets == 0)
      store.failSave = false
      let ready = try await lifecycle.resolve()
      #expect(ready.adoptLegacy == adopting)
      #expect(store.state == ready)
    }

    // A failed post-reset commit leaves resetPending durable, so retry reuses
    // the already committed epoch even if the earlier clear partly succeeded.
    let store = LifecycleMemoryStore()
    store.failSaveAt = 2
    let lifecycle = BuzzPushLifecycle(store: store) { _ in Issue.record("No anchor yet") }
    await #expect(throws: LifecycleFailure.self) { try await lifecycle.resolve() }
    let pending = try #require(store.state)
    #expect(pending.resetPending)
    let ready = try await lifecycle.resolve()
    #expect(ready.epoch == pending.epoch)
    #expect(!ready.resetPending)

    // Response-loss recovery: a grant may be saved before pinning fails.
    store.failSave = true
    await #expect(throws: LifecycleFailure.self) {
      try await lifecycle.enroll {
        let enrolled = grant(key: "successful-key")
        store.grants = [enrolled]
        return enrolled
      }
    }
    #expect(store.state == ready)
    store.failSave = false
    let recovered = BuzzPushLifecycle(store: store) { key in #expect(key == "successful-key") }
    let pinned = try await recovered.resolve()
    #expect(pinned.epoch == ready.epoch)
    #expect(pinned.anchorKeyID == "successful-key")
  }

  private func grant(
    key: String, relay: String = "wss://relay.example",
    installationID: String = "legacy-address", generation: Int64 = 1
  ) -> BuzzPushEndpointGrantRecord {
    BuzzPushEndpointGrantRecord(
      gatewayOrigin: "https://push.example",
      relayOrigin: relay, relayPubkey: String(repeating: "a", count: 64),
      appAttestKeyId: key, installationId: installationID, endpointGrant: "opaque",
      endpointHash: "hash", endpointEpoch: 1, generation: generation, expiresAt: 1)
  }
}

private enum LifecycleFailure: Error { case unavailable }

private final class LifecycleMemoryStore: BuzzPushLifecycleStoring {
  var state: BuzzPushLifecycleState?
  var grants: [BuzzPushEndpointGrantRecord] = []
  var resets = 0
  var failReset = false
  var failRead = false
  var failGrantsRead = false
  var failSave = false
  var failSaveAt: Int?
  var reads = 0
  var saves = 0
  func lifecycleState() throws -> BuzzPushLifecycleState? {
    reads += 1
    if failRead { throw LifecycleFailure.unavailable }
    return state
  }
  func saveLifecycleState(_ state: BuzzPushLifecycleState) throws {
    saves += 1
    if failSave || saves == failSaveAt { throw LifecycleFailure.unavailable }
    self.state = state
  }
  func legacyLifecycleGrants() throws -> [BuzzPushEndpointGrantRecord] {
    if failGrantsRead { throw LifecycleFailure.unavailable }
    return grants
  }
  func resetLifecycleAuthority() throws {
    resets += 1
    if failReset { throw LifecycleFailure.unavailable }
    grants = []
  }
}

private actor ProbeLog {
  var keys: [String] = []
  func append(_ key: String) { keys.append(key) }
}

private actor SuspensionGate {
  private var entered = false
  private var start: CheckedContinuation<Void, Never>?
  private var finish: CheckedContinuation<Void, Never>?
  func enterAndWait() async {
    entered = true
    start?.resume()
    await withCheckedContinuation { finish = $0 }
  }
  func waitUntilEntered() async {
    if !entered { await withCheckedContinuation { start = $0 } }
  }
  func release() { finish?.resume() }
}
