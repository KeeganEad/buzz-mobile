import Foundation
import Testing

@testable import BuzzPushKit

@Suite("Verified-name file publication")
struct BuzzVerifiedNamePublicationTests {
  @Test("A staged file cannot publish after removal and same-account rejoin")
  func stagedBeforeRejoin() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let initial = try fixture.bootstrap.replaceCommunities([fixture.joined, fixture.sibling])
    let old = try #require(initial[fixture.joined.id])
    let survivor = try #require(initial[fixture.sibling.id])
    let oldFile = fixture.file(for: old)
    let survivorFile = fixture.file(for: survivor)
    let saved = Data(#"{"name":"Old Sign-In"}"#.utf8)
    let untouched = Data(#"{"name":"Surviving Community"}"#.utf8)
    try fixture.save(saved, for: old)
    try fixture.save(untouched, for: survivor)

    // This write passed initial admission and reached disk, but is not visible yet.
    try #require(fixture.current(old) == old)
    let directory = oldFile.deletingLastPathComponent()
    let visibleBefore = try fixture.entries(in: directory)
    let late = Data(#"{"name":"Held Write"}"#.utf8)
    let held = try fixture.stage(late, for: old)
    let additions = try fixture.entries(in: directory).subtracting(visibleBefore)
    try #require(additions.count == 1)
    let staging = directory.appendingPathComponent(try #require(additions.first))
    #expect(try Data(contentsOf: staging.appendingPathComponent("snapshot")) == late)
    #expect(try Data(contentsOf: oldFile) == saved)

    // Keep the same key available and replace the actual required snapshot twice.
    #expect(try fixture.bootstrap.replaceCommunities([fixture.sibling]) == [
      fixture.sibling.id: survivor
    ])
    let rejoined = try fixture.bootstrap.replaceCommunities([fixture.joined, fixture.sibling])
    let replacement = try #require(rejoined[fixture.joined.id])
    #expect(replacement.sessionID != old.sessionID)
    #expect(rejoined[fixture.sibling.id] == survivor)
    let replacementFile = fixture.file(for: replacement)
    #expect(!FileManager.default.fileExists(atPath: replacementFile.path))
    let new = Data(#"{"name":"New Sign-In"}"#.utf8)
    try fixture.save(new, for: replacement)
    let required = fixture.root.appendingPathComponent(BuzzPushPresentationCacheStore.fileName)
    let savedRequired = try Data(contentsOf: required)

    #expect(try !held.publish(loadPrivateKey: fixture.loadKey))
    #expect(!FileManager.default.fileExists(atPath: staging.path))
    #expect(try Data(contentsOf: oldFile) == saved)
    #expect(try Data(contentsOf: replacementFile) == new)
    #expect(try Data(contentsOf: survivorFile) == untouched)
    #expect(try Data(contentsOf: required) == savedRequired)
  }

  @Test("Loss of the matching key discards a staged write even with the same receipt")
  func keyChangedBeforePublication() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let scopes = try fixture.bootstrap.replaceCommunities([fixture.joined])
    let scope = try #require(scopes[fixture.joined.id])
    let existing = Data(#"{"name":"Original"}"#.utf8)
    try fixture.save(existing, for: scope)
    let file = fixture.file(for: scope)
    let directory = file.deletingLastPathComponent()
    let entries = try fixture.entries(in: directory)
    for key in [nil, String(repeating: "0", count: 63) + "2"] as [String?] {
      let held = try fixture.stage(Data(#"{"name":"Held"}"#.utf8), for: scope)
      #expect(try !held.publish(loadPrivateKey: { _ in key }))
      #expect(try !held.publish(loadPrivateKey: fixture.loadKey), "Rejection consumes the write")
      #expect(try Data(contentsOf: file) == existing)
      #expect(try fixture.entries(in: directory) == entries)
    }
  }

  @Test("Oversize or failed rename leaves unrelated files intact and no pending write")
  func fileErrors() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let scopes = try fixture.bootstrap.replaceCommunities([fixture.joined, fixture.sibling])
    let scope = try #require(scopes[fixture.joined.id])
    let survivor = try #require(scopes[fixture.sibling.id])
    let siblingBytes = Data(#"{"name":"Survivor"}"#.utf8)
    try fixture.save(siblingBytes, for: survivor)
    let destination = fixture.file(for: scope)
    let directory = destination.deletingLastPathComponent()
    // A real rename of a file over an existing directory fails without removing it.
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
    let marker = destination.appendingPathComponent("marker")
    try siblingBytes.write(to: marker)
    let entries = try fixture.entries(in: directory)
    #expect(throws: BuzzVerifiedNamePublication.Failure.self) {
      try fixture.stage(Data(repeating: 0, count: Fixture.byteLimit + 1), for: scope)
    }
    #expect(try fixture.entries(in: directory) == entries)

    let pending = try fixture.stage(Data(#"{"name":"Cannot Publish"}"#.utf8), for: scope)
    #expect(throws: POSIXError.self) { try pending.publish(loadPrivateKey: fixture.loadKey) }
    #expect(try fixture.entries(in: directory) == entries)
    #expect(try Data(contentsOf: marker) == siblingBytes)
    #expect(try Data(contentsOf: fixture.file(for: survivor)) == siblingBytes)

    try FileManager.default.removeItem(at: destination)
    #expect(try !pending.publish(loadPrivateKey: fixture.loadKey), "Failure consumes the write")
    try fixture.save(Data(#"{"name":"First"}"#.utf8), for: scope)
    let recovered = Data(#"{"name":"Replacement"}"#.utf8)
    try fixture.save(recovered, for: scope)
    #expect(try Data(contentsOf: destination) == recovered)
    #expect(try Data(contentsOf: fixture.file(for: survivor)) == siblingBytes)
  }

  @Test("Cleanup removes departed sign-ins, not a same-ID replacement or sibling")
  func retentionAcrossSignIns() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let initial = try fixture.bootstrap.replaceCommunities([fixture.joined, fixture.sibling])
    let first = try #require(initial[fixture.joined.id])
    let sibling = try #require(initial[fixture.sibling.id])
    let old = Data(#"{"name":"Departed"}"#.utf8)
    let kept = Data(#"{"name":"Survivor"}"#.utf8)
    let new = Data(#"{"name":"Replacement"}"#.utf8)
    try fixture.save(old, for: first)
    try fixture.save(kept, for: sibling)

    try fixture.bootstrap.replaceCommunities([fixture.sibling])
    #expect(try fixture.sweep() == .complete)
    #expect(!FileManager.default.fileExists(atPath: fixture.file(for: first).path))
    #expect(try Data(contentsOf: fixture.file(for: sibling)) == kept)

    let rejoined = try fixture.bootstrap.replaceCommunities([fixture.joined, fixture.sibling])
    let second = try #require(rejoined[fixture.joined.id])
    try fixture.save(old, for: second)
    // Cleanup queued at departure can run after rejoin and a successful new write.
    try fixture.bootstrap.replaceCommunities([fixture.sibling])
    let latest = try fixture.bootstrap.replaceCommunities([fixture.joined, fixture.sibling])
    let replacement = try #require(latest[fixture.joined.id])
    try fixture.save(new, for: replacement)
    let required = try Data(contentsOf: fixture.requiredFile)
    #expect(try fixture.sweep() == .complete)
    #expect(!FileManager.default.fileExists(atPath: fixture.file(for: second).path))
    #expect(try Data(contentsOf: fixture.file(for: replacement)) == new)
    #expect(try Data(contentsOf: fixture.file(for: sibling)) == kept)
    #expect(try Data(contentsOf: fixture.requiredFile) == required)

    // Invoke cleanup directly after the real sign-out; no optional export follows it.
    try fixture.bootstrap.replaceCommunities([])
    let signedOut = try Data(contentsOf: fixture.requiredFile)
    #expect(try fixture.sweep() == .complete)
    #expect(try fixture.entries(in: fixture.optionalDirectory).isEmpty)
    #expect(try Data(contentsOf: fixture.requiredFile) == signedOut)
  }

  @Test("Cleanup keeps a persisted scope through transient key loss or duplicate IDs")
  func temporarilyInadmissibleScope() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let initial = try fixture.bootstrap.replaceCommunities([fixture.joined, fixture.sibling])
    let scope = try #require(initial[fixture.joined.id])
    let departed = try #require(initial[fixture.sibling.id])
    let saved = Data(#"{"name":"Keep Entire Record"}"#.utf8)
    try fixture.save(saved, for: scope)
    try fixture.save(saved, for: departed)
    #expect(BuzzVerifiedNameAdmission.currentScope(
      containerURL: fixture.root, communityID: scope.communityID, relayURL: scope.relayOrigin,
      account: scope.account, notificationSessionID: scope.sessionID, loadPrivateKey: { _ in nil }
    ) == nil)
    #expect(try fixture.sweep() == .complete)
    #expect(try Data(contentsOf: fixture.file(for: scope)) == saved)

    try fixture.bootstrap.replaceCommunities([fixture.joined, fixture.joined])
    #expect(fixture.current(scope) == nil)
    #expect(try fixture.sweep() == .complete)
    #expect(!FileManager.default.fileExists(atPath: fixture.file(for: departed).path))
    #expect((try? Data(contentsOf: fixture.file(for: scope))) == saved,
      "A later unambiguous registration can reuse this receipt and its ordering history")
    let resolved = try fixture.bootstrap.replaceCommunities([fixture.joined])
    #expect(resolved[fixture.joined.id] == scope)
    #expect(fixture.current(scope) == scope)
  }

  @Test("An unreadable required snapshot never authorizes deleting a published slot")
  func untrustedRequiredState() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let scopes = try fixture.bootstrap.replaceCommunities([fixture.joined])
    let scope = try #require(scopes[fixture.joined.id])
    let bytes = Data(#"{"name":"Retained"}"#.utf8)
    try fixture.save(bytes, for: scope)
    let required = fixture.requiredFile
    let valid = try Data(contentsOf: required)
    let empty = try JSONEncoder().encode(BuzzPushPresentationCacheSnapshot())
    let wrongVersion = try JSONEncoder().encode(BuzzPushPresentationCacheSnapshot(version: 99))
    let tooManyRows = try JSONEncoder().encode(BuzzPushPresentationCacheSnapshot(
      communities: Array(repeating: fixture.joined,
        count: BuzzPushPresentationCacheStore.maximumCommunities + 1)))
    let tooLarge = empty + Data(repeating: 32,
      count: BuzzPushPresentationCacheStore.maximumSnapshotBytes + 1 - empty.count)
    let cases: [(String, Data?)] = [
      ("missing", nil), ("corrupt", Data("{".utf8)), ("wrong version", wrongVersion),
      ("too many rows", tooManyRows), ("oversized", tooLarge),
    ]
    try FileManager.default.removeItem(at: required)
    for (label, data) in cases {
      if let data { try data.write(to: required, options: .atomic) }
      #expect(try fixture.sweep() == .noReadableSnapshot, "\(label)")
      #expect((try? Data(contentsOf: fixture.file(for: scope))) == bytes, "\(label)")
    }

    try FileManager.default.removeItem(at: required)
    let oldEmpty = fixture.root.appendingPathComponent("unused-empty.json")
    try empty.write(to: oldEmpty)
    try FileManager.default.createSymbolicLink(at: required, withDestinationURL: oldEmpty)
    #expect(try fixture.sweep() == .noReadableSnapshot)
    #expect(try Data(contentsOf: fixture.file(for: scope)) == bytes)
    try FileManager.default.removeItem(at: required)
    try valid.write(to: required, options: .atomic)
    #expect(fixture.current(scope) == scope)
  }

  @Test("Cleanup removes orphan stages without following links or deleting other files")
  func orphanStages() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    try fixture.bootstrap.replaceCommunities([])
    let fm = FileManager.default
    let directory = fixture.optionalDirectory
    try fm.createDirectory(at: directory, withIntermediateDirectories: false)
    func stagePath() -> URL { directory.appendingPathComponent(".pending-\(UUID().uuidString)") }
    let bytes = Data("fixture".utf8)
    let orphan = stagePath()
    let emptyStage = stagePath()
    let mixed = stagePath()
    let directoryNamedLikeSlot = directory.appendingPathComponent(
      String(repeating: "a", count: 64) + ".json")
    for url in [orphan, emptyStage, mixed, directoryNamedLikeSlot] {
      try fm.createDirectory(at: url, withIntermediateDirectories: false)
    }
    let mixedMarker = mixed.appendingPathComponent("other-record")
    let directoryMarker = directoryNamedLikeSlot.appendingPathComponent("keep")
    let unrelated = directory.appendingPathComponent(".pending-not-a-stage")
    for file in [orphan.appendingPathComponent("snapshot"), mixedMarker, directoryMarker, unrelated] {
      try bytes.write(to: file)
    }
    let outside = fixture.root.appendingPathComponent("unrelated", isDirectory: true)
    try fm.createDirectory(at: outside, withIntermediateDirectories: false)
    let outsideFile = outside.appendingPathComponent("snapshot")
    let outsideSlot = outside.appendingPathComponent(String(repeating: "b", count: 64) + ".json")
    try bytes.write(to: outsideFile)
    try bytes.write(to: outsideSlot)
    let stageLink = stagePath()
    let slotLink = directory.appendingPathComponent(String(repeating: "c", count: 64) + ".json")
    try fm.createSymbolicLink(at: stageLink, withDestinationURL: outside)
    try fm.createSymbolicLink(at: slotLink, withDestinationURL: outsideFile)

    #expect(try fixture.sweep() == .complete)
    #expect(!fm.fileExists(atPath: orphan.path))
    #expect(!fm.fileExists(atPath: emptyStage.path))
    for file in [mixedMarker, directoryMarker, unrelated, outsideFile, slotLink] {
      #expect(try Data(contentsOf: file) == bytes)
    }
    #expect(try Data(contentsOf: stageLink.appendingPathComponent("snapshot")) == bytes)

    try fm.moveItem(at: directory, to: fixture.root.appendingPathComponent("original-optional"))
    try fm.createSymbolicLink(at: directory, withDestinationURL: outside)
    #expect(throws: POSIXError.self) { try fixture.sweep() }
    #expect(try Data(contentsOf: outsideSlot) == bytes)
  }

  @Test("Each cleanup pass bounds the number of directory entries it considers")
  func boundedSweep() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    try fixture.bootstrap.replaceCommunities([])
    let directory = fixture.optionalDirectory
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let cap = BuzzVerifiedNameRetention.maximumEntries
    let count = cap + 12
    for index in 0..<count {
      let suffix = String(index, radix: 16)
      let hash = String(repeating: "0", count: 64 - suffix.count) + suffix
      try Data([1]).write(to: directory.appendingPathComponent("\(hash).json"))
    }
    #expect(try fixture.sweep() == .directoryBudgetReached)
    let remaining = try fixture.entries(in: directory).count
    #expect(remaining < count)
    #expect(count - remaining <= cap)
    #expect(try fixture.sweep() == .complete)
    #expect(try fixture.entries(in: directory).isEmpty)
  }

  private struct Fixture {
    static let byteLimit = 128
    private static let key = String(repeating: "0", count: 63) + "1"
    let root: URL
    let bootstrap: BuzzPushPresentationCacheStore
    let joined: PushLeaseCommunity
    let sibling: PushLeaseCommunity

    init() throws {
      let keyBytes = try #require(VerifiedNostrEvent.hexBytes(Self.key))
      let account = VerifiedNostrEvent.hex(try NostrSchnorr.publicKey(secret: keyBytes))
      joined = PushLeaseCommunity(
        id: "joined", name: "Joined", relayUrl: "wss://joined.example.org", pubkey: account,
        policies: [])
      sibling = PushLeaseCommunity(
        id: "sibling", name: "Sibling", relayUrl: "wss://sibling.example.org", pubkey: account,
        policies: [])
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
      self.root = root
      bootstrap = BuzzPushPresentationCacheStore(containerURL: root)
    }

    func loadKey(_ communityID: String) -> String? {
      communityID == joined.id || communityID == sibling.id ? Self.key : nil
    }

    func current(_ scope: BuzzNotificationCacheScope) -> BuzzNotificationCacheScope? {
      BuzzVerifiedNameAdmission.currentScope(
        containerURL: root, communityID: scope.communityID, relayURL: scope.relayOrigin,
        account: scope.account, notificationSessionID: scope.sessionID, loadPrivateKey: loadKey)
    }

    func stage(_ data: Data, for scope: BuzzNotificationCacheScope) throws
      -> BuzzVerifiedNamePublication
    {
      try BuzzVerifiedNamePublication(
        encoding: data, maximumBytes: Self.byteLimit, containerURL: root, scope: scope)
    }

    func save(_ data: Data, for scope: BuzzNotificationCacheScope) throws {
      let write = try stage(data, for: scope)
      try #require(try write.publish(loadPrivateKey: loadKey))
    }

    func file(for scope: BuzzNotificationCacheScope) -> URL {
      BuzzVerifiedNamePublication.fileURL(containerURL: root, scope: scope)
    }

    var requiredFile: URL { root.appendingPathComponent(BuzzPushPresentationCacheStore.fileName) }

    var optionalDirectory: URL { BuzzVerifiedNamePublication.directoryURL(containerURL: root) }

    func sweep() throws -> BuzzVerifiedNameRetention.Outcome {
      try BuzzVerifiedNameRetention.sweep(containerURL: root)
    }

    func entries(in url: URL) throws -> Set<String> {
      Set(try FileManager.default.contentsOfDirectory(atPath: url.path))
    }

    func remove() {
      try? FileManager.default.removeItem(at: root)
    }
  }
}
