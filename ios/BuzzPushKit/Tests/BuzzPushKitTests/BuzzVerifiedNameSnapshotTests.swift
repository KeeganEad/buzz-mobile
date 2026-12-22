import CryptoKit
import Foundation
import Testing

@testable import BuzzPushKit

@Suite("Persisted verified-name display window")
struct BuzzVerifiedNameSnapshotTests {
  @Test("The next 256 subjects mask a previously exported name across reopen")
  func windowAndReopen() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let primary = fixture.primary
    let signer = try Fixture.Signer(1)
    let from = Fixture.sender(0)
    let other = Fixture.sender(1)
    let winner = try signer.head(subject: from, name: "Verified Alice", seconds: 100)
    let older = try signer.head(subject: from, name: "Older Alice", seconds: 99)
    let otherHead = try signer.head(subject: other, name: "Verified Bob", seconds: 100)
    let oldFrame = try fixture.frame(primary, signer, found: 20, heads: [(winner, 10)])
    let siblingFrame = try fixture.frame(fixture.sibling, signer, found: 20, heads: [(otherHead, 10)])
    try fixture.commit(oldFrame)
    try fixture.commit(siblingFrame)
    #expect(try fixture.label(from, scope: primary)?.name == "Verified Alice")
    let siblingFile = BuzzVerifiedNamePublication.fileURL(containerURL: fixture.root,
      scope: fixture.sibling)
    let siblingBefore = try Data(contentsOf: siblingFile)
    let required = fixture.root.appendingPathComponent(BuzzPushPresentationCacheStore.fileName)
    let requiredBefore = try Data(contentsOf: required)
    let slot = BuzzVerifiedNamePublication.fileURL(containerURL: fixture.root, scope: primary)
    let prior = try Data(contentsOf: slot)

    let page = try fixture.frame(primary, signer, found: 30,
      absent: (2...257).map { (Fixture.sender($0), 30) })
    try #require(page.subjects.count == 256)
    // Admit the frame, then lose the key at the final fence after staging.
    var keyReads = 0
    let refused = try fixture.store.apply(page) { id in
      keyReads += 1
      return keyReads == 1 ? fixture.loadKey(id) : nil
    }
    #expect(!refused && keyReads == 2)
    #expect(try Data(contentsOf: slot) == prior)
    #expect(try fixture.label(from, scope: primary)?.name == "Verified Alice")
    try fixture.commit(page)
    #expect(try fixture.label(from, scope: primary) == nil)
    let reopened = BuzzVerifiedNameSnapshotStore(containerURL: fixture.root)
    #expect(try reopened.snapshot(for: primary)?.windowLabel(for: from) == nil)
    #expect(try reopened.snapshot(for: primary)?.orderingCount == 257)
    #expect(try Data(contentsOf: siblingFile) == siblingBefore)
    #expect(try reopened.snapshot(for: fixture.sibling)?.windowLabel(for: other)?.name == "Verified Bob")

    for frame in [oldFrame, try fixture.frame(primary, signer, found: 31, heads: [(older, 31)])] {
      #expect(try reopened.apply(frame, loadPrivateKey: fixture.loadKey))
      #expect(try reopened.snapshot(for: primary)?.windowLabel(for: from) == nil)
    }
    // Omission wasn't a new absence or confirmation at 30. A genuine check
    // newer than the existing subject fence may re-enable the same signed head.
    let reconfirmed = try fixture.frame(primary, signer, found: 31, heads: [(winner, 15)])
    #expect(try reopened.apply(reconfirmed, loadPrivateKey: fixture.loadKey))
    #expect(try reopened.snapshot(for: primary)?.windowLabel(for: from)?.confirmedAtMilliseconds == 15)
    #expect(try Data(contentsOf: siblingFile) == siblingBefore)
    #expect(try Data(contentsOf: required) == requiredBefore)
  }

  @Test("A changed name choice re-labels the same evidence without renewing it")
  func nameChoice() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let primary = fixture.primary
    let signer = try Fixture.Signer(1)
    let from = Fixture.sender(0)
    let hidden = Fixture.sender(1)
    let head = try signer.head(subject: from, name: "Alice", fullName: "Alice Example",
      seconds: 100)
    let hiddenHead = try signer.head(subject: hidden, name: "Bob", fullName: "Bob Example",
      seconds: 100)
    func send(fullNames: Bool) throws {
      try fixture.commit(try fixture.frame(primary, signer, found: 20,
        heads: [(head, 10), (hiddenHead, 10)], fullNames: fullNames))
    }
    try send(fullNames: false)
    #expect(try fixture.label(from, scope: primary)?.name == "Alice")
    try send(fullNames: true)
    let full = try fixture.label(from, scope: primary)
    #expect(full?.name == "Alice Example")
    #expect(full?.confirmedAtMilliseconds == 10, "The same confirmation, not a renewal")
    #expect(try fixture.label(from, scope: fixture.sibling) == nil, "Only this sign-in")
    try send(fullNames: false)
    #expect(try fixture.label(from, scope: primary)?.name == "Alice")

    // A newer absence hides Bob; the same older head in the other form can't
    // bring him back.
    try fixture.commit(try fixture.frame(primary, signer, found: 21,
      heads: [(head, 10)], absent: [(hidden, 30)]))
    #expect(try fixture.label(hidden, scope: primary) == nil)
    try fixture.commit(try fixture.frame(primary, signer, found: 22,
      heads: [(head, 10), (hiddenHead, 10)], fullNames: true))
    #expect(try fixture.label(hidden, scope: primary) == nil)
    #expect(try fixture.label(from, scope: primary)?.name == "Alice Example")
  }

  @Test("A frame naming no one keeps this sign-in's labels until a new window")
  func authorityOnlyRefresh() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let primary = fixture.primary
    let a = try Fixture.Signer(1)
    let b = try Fixture.Signer(2)
    let from = Fixture.sender(0)
    let other = Fixture.sender(1)
    let head = try a.head(subject: from, name: "Verified Alice", seconds: 100)
    let otherHead = try a.head(subject: other, name: "Verified Bob", seconds: 100)
    try fixture.commit(fixture.frame(primary, a, found: 20, heads: [(head, 10), (otherHead, 10)]))
    try fixture.commit(fixture.frame(fixture.sibling, a, found: 20, heads: [(otherHead, 10)]))

    // Batch, late receipt, then the first discovery refresh: the signer again,
    // with no names yet. The labels on disk stay, with their own times.
    try fixture.commit(fixture.frame(primary, a, found: 40))
    let kept = try fixture.label(from, scope: primary)
    #expect(kept?.name == "Verified Alice")
    #expect(kept?.confirmedAtMilliseconds == 10, "Kept, not renewed")
    #expect(try fixture.label(other, scope: primary)?.name == "Verified Bob")
    let reopened = BuzzVerifiedNameSnapshotStore(containerURL: fixture.root)
    #expect(try reopened.snapshot(for: primary)?.windowLabel(for: from)?.name == "Verified Alice")

    // The next frame that names someone is the new window.
    try fixture.commit(fixture.frame(primary, a, found: 41, heads: [(head, 41)]))
    #expect(try fixture.label(from, scope: primary)?.confirmedAtMilliseconds == 41)
    #expect(try fixture.label(other, scope: primary) == nil)
    #expect(try fixture.label(other, scope: fixture.sibling)?.name == "Verified Bob",
      "Another sign-in's window is its own")

    // A new signer or a disable naming no one still clears.
    try fixture.commit(fixture.frame(primary, b, found: 50))
    #expect(try fixture.label(from, scope: primary) == nil)
    try fixture.commit(fixture.frame(fixture.sibling, nil, found: 50))
    #expect(try fixture.label(other, scope: fixture.sibling) == nil)
  }

  @Test("Empty frames, absence and signed negative heads preserve replay fences")
  func termsOfRevocation() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let scope = fixture.primary
    let a = try Fixture.Signer(1)
    let b = try Fixture.Signer(2)
    let from = Fixture.sender(0)
    let notYetStored = Fixture.sender(1)
    let old = try a.head(subject: from, name: "Verified Alice", seconds: 100)
    let unsent = try a.head(subject: notYetStored, name: "Prior Signer Confirmation", seconds: 100)
    let fromB = try b.head(subject: from, name: "Signer B", seconds: 100)
    try fixture.commit(fixture.frame(scope, a, found: 50, heads: [(old, 51)]))
    // This serial reset is deliberately older than A's prior observation.
    try fixture.commit(fixture.frame(scope, b, found: 49))
    #expect(try fixture.label(from, scope: scope) == nil)
    try fixture.commit(fixture.frame(scope, b, found: 49, heads: [(fromB, 52)]))
    #expect(try fixture.label(from, scope: scope)?.name == "Signer B")
    try fixture.commit(fixture.frame(scope, a, found: 50, heads: [(old, 51), (unsent, 51)]))
    #expect(try fixture.label(from, scope: scope) == nil)
    #expect(try fixture.label(notYetStored, scope: scope) == nil,
      "A rolled-back reset cannot admit a prior confirmation absent from the stored page")
    try fixture.commit(fixture.frame(scope, a, found: 53, heads: [(old, 54)]))
    #expect(try fixture.label(from, scope: scope)?.name == "Verified Alice")

    try fixture.commit(fixture.frame(scope, nil, found: 55))
    #expect(try fixture.label(from, scope: scope) == nil)
    try fixture.commit(fixture.frame(scope, a, found: 56, heads: [(old, 56)]))
    #expect(try fixture.label(from, scope: scope) == nil, "Ties cannot cross a signer boundary")
    try fixture.commit(fixture.frame(scope, a, found: 56, heads: [(old, 57)]))
    // Discovery refresh alone cannot renew the subject time.
    try fixture.commit(fixture.frame(scope, a, found: 58, heads: [(old, 57)]))
    #expect(try fixture.label(from, scope: scope)?.confirmedAtMilliseconds == 57)
    // A frame naming no one keeps the window; one that moves the window on
    // hides Alice, and the same evidence can't bring her back.
    try fixture.commit(fixture.frame(scope, a, found: 58))
    #expect(try fixture.label(from, scope: scope)?.confirmedAtMilliseconds == 57)
    try fixture.commit(fixture.frame(scope, a, found: 58, absent: [(notYetStored, 58)]))
    #expect(try fixture.label(from, scope: scope) == nil)
    try fixture.commit(fixture.frame(scope, a, found: 58, heads: [(old, 57)]))
    #expect(try fixture.label(from, scope: scope) == nil)
    try fixture.commit(fixture.frame(scope, a, found: 58, heads: [(old, 59)]))
    #expect(try fixture.label(from, scope: scope)?.name == "Verified Alice")
    try fixture.commit(fixture.frame(scope, a, found: 58, absent: [(from, 59)]))
    try fixture.commit(fixture.frame(scope, a, found: 58, heads: [(old, 59)]))
    #expect(try fixture.label(from, scope: scope) == nil)
    try fixture.commit(fixture.frame(scope, a, found: 58, heads: [(old, 60)]))
    #expect(try fixture.label(from, scope: scope)?.name == "Verified Alice")

    let clear = try a.head(subject: from, name: nil, seconds: 101)
    try fixture.commit(fixture.frame(scope, a, found: 58, heads: [(clear, 58)]))
    try fixture.commit(fixture.frame(scope, a, found: 63, heads: [(old, 63)]))
    #expect(try fixture.label(from, scope: scope) == nil,
      "A higher authenticated withdrawal clears even when the observation clock moved backwards")
    let malformed = try a.head(subject: from, name: " trailing ", seconds: 102)
    let later = try a.head(subject: from, name: "Later Valid", seconds: 101)
    try fixture.commit(fixture.frame(scope, a, found: 63, heads: [(malformed, 64)]))
    try fixture.commit(fixture.frame(scope, a, found: 63, heads: [(later, 65)]))
    #expect(try fixture.label(from, scope: scope) == nil)
    let new = try a.head(subject: from, name: "New Verified Alice", seconds: 103)
    try fixture.commit(fixture.frame(scope, a, found: 63, heads: [(new, 66)]))
    #expect(try fixture.label(from, scope: scope)?.name == "New Verified Alice")

    let tied = try a.head(subject: from, name: "Tied Name", seconds: 103)
    let newID = try #require(new["id"] as? String)
    let tiedID = try #require(tied["id"] as? String)
    let better = newID < tiedID ? new : tied
    let worse = newID < tiedID ? tied : new
    try fixture.commit(fixture.frame(scope, a, found: 63, heads: [(better, 67)]))
    #expect(try fixture.label(from, scope: scope)?.name ==
      (newID < tiedID ? "New Verified Alice" : "Tied Name"))
    try fixture.commit(fixture.frame(scope, a, found: 63, heads: [(worse, 68)]))
    #expect(try fixture.label(from, scope: scope) == nil, "Ties go to the lower event ID")
  }

  @Test("At capacity, old withdrawal fences survive new subjects and replacement writes")
  func saturationKeepsFences() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let scope = fixture.primary
    let signer = try Fixture.Signer(1)
    let from = Fixture.sender(0)
    let old = try signer.head(subject: from, name: "Verified Alice", seconds: 100)
    let clear = try signer.head(subject: from, name: nil, seconds: 101)
    try fixture.commit(fixture.frame(scope, signer, found: 10, heads: [(old, 10)]))
    try fixture.commit(fixture.frame(scope, signer, found: 10, heads: [(clear, 11)]))
    let cap = BuzzVerifiedNameSnapshotStore.maximumOrderingRecords
    for start in stride(from: 1, to: cap, by: 256) {
      try fixture.commit(fixture.frame(scope, signer, found: 20,
        absent: (start..<min(start + 256, cap)).map { (Fixture.sender($0), 20) }))
    }
    #expect(try fixture.store.snapshot(for: scope)?.orderingCount == cap)
    let overflow = try signer.head(subject: Fixture.sender(cap), name: "New Sender", seconds: 101)
    let known = try signer.head(subject: Fixture.sender(1), name: "Known Sender", seconds: 101)
    try fixture.commit(fixture.frame(scope, signer, found: 30,
      heads: [(overflow, 30), (old, 30), (known, 30)]))
    #expect(try fixture.store.snapshot(for: scope)?.orderingCount == cap)
    #expect(try fixture.label(Fixture.sender(cap), scope: scope) == nil)
    #expect(try fixture.label(from, scope: scope) == nil)
    #expect(try fixture.label(Fixture.sender(1), scope: scope)?.name == "Known Sender")
    try fixture.commit(fixture.frame(scope, signer, found: 31, absent: [(Fixture.sender(1), 31)]))
    #expect(try fixture.label(Fixture.sender(1), scope: scope) == nil)
  }

  @Test("At capacity, a head the store can't add isn't verified, and held subjects still update")
  func fullRecordSkipsUnadmittableSignatures() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let scope = fixture.primary
    let signer = try Fixture.Signer(1)
    let held = Fixture.sender(0)
    let first = try signer.head(subject: held, name: "Verified Alice", seconds: 100)
    try fixture.commit(fixture.frame(scope, signer, found: 10, heads: [(first, 10)]))
    let cap = BuzzVerifiedNameSnapshotStore.maximumOrderingRecords
    for start in stride(from: 1, to: cap, by: 256) {
      try fixture.commit(fixture.frame(scope, signer, found: 20,
        absent: (start..<min(start + 256, cap)).map { (Fixture.sender($0), 20) }))
    }
    #expect(try fixture.store.snapshot(for: scope)?.orderingCount == cap)
    func apply(heads: [([String: Any], Int64)] = [], absent: [(String, Int64)] = [], found: Int64)
      throws -> Bool
    {
      try fixture.store.apply(
        arguments: fixture.arguments(scope, signer, found: found, heads: heads, absent: absent),
        loadPrivateKey: fixture.loadKey)
    }
    // Well formed, but not a signature of the event.
    func unsigned(_ head: [String: Any]) -> [String: Any] {
      var head = head
      head["sig"] = String(repeating: "ab", count: 64)
      return head
    }

    // A new subject has no room, so its head is dropped without a signature check.
    let newcomer = Fixture.sender(cap)
    let overflow = try signer.head(subject: newcomer, name: "New Sender", seconds: 100)
    #expect(try apply(heads: [(unsigned(overflow), 30)], found: 30))
    #expect(try fixture.store.snapshot(for: scope)?.orderingCount == cap)
    #expect(try fixture.label(newcomer, scope: scope) == nil)

    // A subject with a record still gets the full check, and still updates and clears.
    let renamed = try signer.head(subject: held, name: "Renamed Alice", seconds: 101)
    #expect(throws: BuzzVerifiedNameSnapshotStore.Failure.invalidFrame) {
      try apply(heads: [(unsigned(renamed), 31)], found: 31)
    }
    #expect(try apply(heads: [(renamed, 32)], found: 32))
    #expect(try fixture.label(held, scope: scope)?.name == "Renamed Alice")
    #expect(try apply(absent: [(held, 33)], found: 33))
    #expect(try fixture.label(held, scope: scope) == nil)
    #expect(try fixture.store.snapshot(for: scope)?.orderingCount == cap)
  }

  @Test("The candidate byte cap fits a full window and 1,024 signed fences")
  func encodedCapacity() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    // One four-byte Unicode scalar per letter. On disk only the display name,
    // time and signed ordering information survive; not the wire proof/tags.
    let longestName = String(repeating: "𐐀", count: 64)
    let cap = BuzzVerifiedNameSnapshotStore.maximumOrderingRecords
    let window = BuzzVerifiedNameExport.maximumSubjects
    let nearLimit = Int64.max - Int64(cap) - 512
    var previous: BuzzVerifiedNameSnapshot?
    // Maximize dictionary overhead with 768 one-entry signer maps, then
    // a final signer with the full 256-label window. Write only once.
    for start in 0...(cap - window) {
      let signer = try Fixture.Signer(start + 1)
      let end = start == cap - window ? cap : start + 1
      let time = nearLimit + Int64(start)
      let heads = try (start..<end).map { index in
        (try signer.head(subject: Fixture.sender(index), name: longestName, seconds: Int.max), time + 1)
      }
      let frame = try fixture.frame(fixture.primary, signer, found: time, heads: heads)
      previous = BuzzVerifiedNameSnapshot(frame: frame, scope: fixture.primary, previous: previous,
        maximumOrderingRecords: cap)
    }
    let snapshot = try #require(previous)
    #expect(snapshot.orderingCount == cap)
    #expect(snapshot.windowLabel(for: Fixture.sender(0)) == nil)
    #expect(snapshot.windowLabel(for: Fixture.sender(cap - 1))?.name == longestName)
    let encoded = try JSONEncoder().encode(snapshot)
    let publication = try BuzzVerifiedNamePublication(encoding: encoded,
      maximumBytes: BuzzVerifiedNameSnapshotStore.maximumSnapshotBytes,
      containerURL: fixture.root, scope: fixture.primary)
    #expect(try publication.publish(loadPrivateKey: fixture.loadKey))
    #expect(try fixture.store.snapshot(for: fixture.primary)?.orderingCount == cap)
  }

  @Test("A bad record cannot be mistaken for an empty ordering history")
  func unreadableRecord() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let scope = fixture.primary
    let signer = try Fixture.Signer(1)
    let from = Fixture.sender(0)
    let old = try signer.head(subject: from, name: "Name", seconds: 100)
    let frame = try fixture.frame(scope, signer, found: 10, heads: [(old, 10)])
    try fixture.commit(frame)
    let slot = BuzzVerifiedNamePublication.fileURL(containerURL: fixture.root, scope: scope)
    let persisted = try Data(contentsOf: slot)
    var future = try #require(JSONSerialization.jsonObject(with: persisted) as? [String: Any])
    future["version"] = BuzzVerifiedNameSnapshot.currentVersion + 1
    let unknownVersion = try JSONSerialization.data(withJSONObject: future)
    var invalid = fixture.arguments(scope, signer, found: 11)
    invalid["disabled"] = "not a boolean"
    for bad in [Data("incomplete".utf8), unknownVersion] {
      try bad.write(to: slot, options: .atomic)
      #expect(throws: BuzzVerifiedNameSnapshotStore.Failure.unreadableSnapshot) {
        try fixture.store.snapshot(for: scope)
      }
      #expect(throws: BuzzVerifiedNameSnapshotStore.Failure.unreadableSnapshot) {
        try fixture.store.apply(frame, loadPrivateKey: fixture.loadKey)
      }
      #expect(throws: BuzzVerifiedNameSnapshotStore.Failure.invalidFrameMaskNotPublished) {
        try fixture.store.apply(arguments: invalid, loadPrivateKey: fixture.loadKey)
      }
      #expect(try Data(contentsOf: slot) == bad)
    }
  }

  @Test("A malformed frame hides the current window without writing new evidence")
  func rejectedFrameMasksOnlyLabels() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let scope = fixture.primary
    let signer = try Fixture.Signer(1)
    let priorSigner = try Fixture.Signer(2)
    let alice = Fixture.sender(0)
    let bob = Fixture.sender(1)
    let active = try signer.head(subject: alice, name: "Verified Alice", seconds: 100)
    let stale = try signer.head(subject: bob, name: "Withdrawn Bob", seconds: 100)
    let withdrawal = try signer.head(subject: bob, name: nil, seconds: 101)
    let siblingHead = try signer.head(subject: bob, name: "Sibling Bob", seconds: 100)
    let authorityTime: Int64 = 20
    try fixture.commit(fixture.frame(scope, priorSigner, found: 19))
    let accepted = fixture.arguments(scope, signer, found: authorityTime,
      heads: [(active, 23), (withdrawal, 24)])
    #expect(try fixture.store.apply(arguments: accepted, loadPrivateKey: fixture.loadKey))
    try fixture.commit(fixture.frame(fixture.sibling, signer, found: authorityTime,
      heads: [(siblingHead, 23)]))
    let old = try Data(contentsOf: fixture.file(for: scope))
    let sibling = try Data(contentsOf: fixture.file(for: fixture.sibling))
    let required = try Data(contentsOf: fixture.requiredFile)
    #expect(try fixture.label(alice, scope: scope)?.name == "Verified Alice")

    var invalid = fixture.arguments(scope, signer, found: Int64.max,
      heads: [(active, Int64.max), (withdrawal, Int64.max)])
    invalid["heads"] = [
      ["event": active, "confirmedAt": Int64.max],
      ["event": stale.merging(["sig": String(repeating: "0", count: 128)]) { _, new in new },
       "confirmedAt": Int64.max],
    ]
    try #require(BuzzVerifiedNameExport(arguments: invalid) == nil)
    #expect(throws: BuzzVerifiedNameSnapshotStore.Failure.invalidFrame) {
      try fixture.store.apply(arguments: invalid, loadPrivateKey: fixture.loadKey)
    }
    let reopened = BuzzVerifiedNameSnapshotStore(containerURL: fixture.root)
    #expect(try reopened.snapshot(for: scope)?.windowLabel(for: alice) == nil)
    let masked = try Data(contentsOf: fixture.file(for: scope))
    #expect(try evidence(in: old) == evidence(in: masked))

    let inode = try fixture.inode(for: scope)
    #expect(throws: BuzzVerifiedNameSnapshotStore.Failure.invalidFrame) {
      try reopened.apply(arguments: invalid, loadPrivateKey: fixture.loadKey)
    }
    #expect(try fixture.inode(for: scope) == inode, "An empty window needs no replacement file")
    #expect(try Data(contentsOf: fixture.file(for: scope)) == masked)

    let replay = fixture.arguments(scope, signer, found: 21, heads: [(active, 23), (stale, 25)])
    #expect(try reopened.apply(arguments: replay, loadPrivateKey: fixture.loadKey))
    #expect(try reopened.snapshot(for: scope)?.windowLabel(for: alice) == nil)
    #expect(try reopened.snapshot(for: scope)?.windowLabel(for: bob) == nil)
    let fresh = fixture.arguments(scope, signer, found: 21, heads: [(active, 26)])
    #expect(try reopened.apply(arguments: fresh, loadPrivateKey: fixture.loadKey))
    #expect(try reopened.snapshot(for: scope)?.windowLabel(for: alice)?.name == "Verified Alice")
    #expect(try Data(contentsOf: fixture.file(for: fixture.sibling)) == sibling)
    #expect(try Data(contentsOf: fixture.requiredFile) == required)
  }

  @Test("A rejected export cannot mask a replacement or another sign-in")
  func rejectedFrameStaysInItsSignIn() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let scope = fixture.primary
    let signer = try Fixture.Signer(1)
    let sender = Fixture.sender(0)
    let active = try signer.head(subject: sender, name: "Verified Alice", seconds: 100)
    try fixture.commit(fixture.frame(scope, signer, found: 20, heads: [(active, 21)]))
    try fixture.commit(fixture.frame(fixture.sibling, signer, found: 20, heads: [(active, 21)]))
    let bytes = try Data(contentsOf: fixture.file(for: scope))
    let siblingBytes = try Data(contentsOf: fixture.file(for: fixture.sibling))
    var bad = fixture.arguments(scope, signer, found: 22)
    bad["heads"] = [false]
    for (field, value) in [
      ("section", "other"), ("communityId", ""), ("relayUrl", "no origin"),
      ("account", "not an account"), ("notificationSessionId", "not a receipt"),
    ] {
      var unattributable = bad
      unattributable[field] = value
      #expect(throws: BuzzVerifiedNameSnapshotStore.Failure.invalidFrame) {
        try fixture.store.apply(arguments: unattributable, loadPrivateKey: fixture.loadKey)
      }
    }
    #expect(try !fixture.store.apply(arguments: bad) { _ in nil })
    let anotherAccount = try Fixture.Signer(4)
    #expect(try !fixture.store.apply(arguments: bad) { _ in
      VerifiedNostrEvent.hex(anotherAccount.secret)
    })
    #expect(try Data(contentsOf: fixture.file(for: scope)) == bytes)

    let rows = try #require(BuzzVerifiedNameAdmission.persistedCommunities(containerURL: fixture.root))
    let bootstrap = BuzzPushPresentationCacheStore(containerURL: fixture.root)
    var rejoin: Result<[String: BuzzNotificationCacheScope], Error>?
    // Replace the sign-in after the initial snapshot read, before the rejected
    // frame can publish. Keep using the matching account key throughout.
    #expect(throws: BuzzVerifiedNameSnapshotStore.Failure.invalidFrameMaskNotPublished) {
      try fixture.store.apply(arguments: bad) { id in
        if rejoin == nil {
          rejoin = Result {
            try bootstrap.replaceCommunities(rows.filter { $0.id != scope.communityID })
            return try bootstrap.replaceCommunities(rows)
          }
        }
        return fixture.loadKey(id)
      }
    }
    let rejoinResult = try #require(rejoin)
    let replacement = try #require(try rejoinResult.get()[scope.communityID])
    #expect(scope.sessionID != replacement.sessionID)
    #expect(try Data(contentsOf: fixture.file(for: scope)) == bytes)
    #expect(try fixture.store.snapshot(for: replacement) == nil)
    try fixture.commit(fixture.frame(replacement, signer, found: 23, heads: [(active, 23)]))
    let replacementBytes = try Data(contentsOf: fixture.file(for: replacement))
    #expect(try !fixture.store.apply(arguments: bad, loadPrivateKey: fixture.loadKey))
    #expect(try Data(contentsOf: fixture.file(for: replacement)) == replacementBytes)
    #expect(try Data(contentsOf: fixture.file(for: fixture.sibling)) == siblingBytes)
  }

  @Test("An invalid export reports when its display mask could not reach disk")
  func rejectedFrameMaskWriteFailure() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let scope = fixture.primary
    let signer = try Fixture.Signer(1)
    let sender = Fixture.sender(0)
    let active = try signer.head(subject: sender, name: "Verified Alice", seconds: 100)
    var bad = fixture.arguments(scope, signer, found: 20, heads: [(active, 21)])
    bad["authorityConfirmedAt"] = false
    #expect(throws: BuzzVerifiedNameSnapshotStore.Failure.invalidFrame) {
      try fixture.store.apply(arguments: bad, loadPrivateKey: fixture.loadKey)
    }
    #expect(try fixture.store.snapshot(for: scope) == nil, "Don't create a masked record from nothing")
    try fixture.commit(fixture.frame(scope, signer, found: 20, heads: [(active, 21)]))
    let original = try Data(contentsOf: fixture.file(for: scope))
    let directory = fixture.file(for: scope).deletingLastPathComponent()
    let fm = FileManager.default
    let before = try fm.contentsOfDirectory(atPath: directory.path)
    var removedStage: Result<Void, Error>?
    var keyReads = 0
    #expect(throws: BuzzVerifiedNameSnapshotStore.Failure.invalidFrameMaskNotPublished) {
      try fixture.store.apply(arguments: bad) { id in
        keyReads += 1
        if keyReads == 2 {
          // Simulate a storage failure at the final rename, not a rejected key.
          removedStage = Result {
            let entries = try fm.contentsOfDirectory(atPath: directory.path)
            let pending = try #require(entries.first {
              $0.hasPrefix(BuzzVerifiedNamePublication.stagingPrefix)
            })
            let stage = directory.appendingPathComponent(pending)
              .appendingPathComponent(BuzzVerifiedNamePublication.stagedFileName)
            try fm.removeItem(at: stage)
          }
        }
        return fixture.loadKey(id)
      }
    }
    let failedCommit = try #require(removedStage)
    try failedCommit.get()
    #expect(try Data(contentsOf: fixture.file(for: scope)) == original)
    #expect(try fm.contentsOfDirectory(atPath: directory.path) == before)
    #expect(try fixture.label(sender, scope: scope)?.name == "Verified Alice")
    #expect(throws: BuzzVerifiedNameSnapshotStore.Failure.invalidFrame) {
      try fixture.store.apply(arguments: bad, loadPrivateKey: fixture.loadKey)
    }
    #expect(try fixture.label(sender, scope: scope) == nil)
  }

  @Test("A head the record already holds under the same signer isn't verified again")
  func admittedHeadsSkipTheSignatureCheck() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let scope = fixture.primary
    let signer = try Fixture.Signer(1)
    let other = try Fixture.Signer(2)
    let sender = Fixture.sender(0)
    let head = try signer.head(subject: sender, name: "Verified Alice", seconds: 100)
    try fixture.commit(fixture.frame(scope, signer, found: 20, heads: [(head, 21)]))
    // Well formed, but not a signature of this event.
    var unsigned = head
    unsigned["sig"] = String(repeating: "ab", count: 64)
    func apply(_ signer: Fixture.Signer, _ event: [String: Any], at time: Int64) throws -> Bool {
      try fixture.store.apply(
        arguments: fixture.arguments(scope, signer, found: 30, heads: [(event, time)]),
        loadPrivateKey: fixture.loadKey)
    }

    // The held head commits on its id alone, and its newer confirmation renews it.
    #expect(try apply(signer, unsigned, at: 31))
    #expect(try fixture.label(sender, scope: scope)?.confirmedAtMilliseconds == 31)

    // Changed content no longer matches the held id.
    var altered = unsigned
    altered["content"] = "changed"
    #expect(throws: BuzzVerifiedNameSnapshotStore.Failure.invalidFrame) {
      try apply(signer, altered, at: 32)
    }

    // A head the record doesn't hold gets the full check.
    let newer = try signer.head(subject: sender, name: "Renamed Alice", seconds: 101)
    var newerUnsigned = newer
    newerUnsigned["sig"] = String(repeating: "ab", count: 64)
    #expect(throws: BuzzVerifiedNameSnapshotStore.Failure.invalidFrame) {
      try apply(signer, newerUnsigned, at: 33)
    }

    // So does the same subject under another signer.
    let elsewhere = try other.head(subject: sender, name: "Verified Alice", seconds: 100)
    try fixture.commit(fixture.frame(scope, signer, found: 40, heads: [(head, 41)]))
    var elsewhereUnsigned = elsewhere
    elsewhereUnsigned["sig"] = String(repeating: "ab", count: 64)
    #expect(throws: BuzzVerifiedNameSnapshotStore.Failure.invalidFrame) {
      try apply(other, elsewhereUnsigned, at: 42)
    }
  }

  private func evidence(in data: Data) throws -> Data {
    var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    try #require(object.removeValue(forKey: "eligible") != nil)
    return try JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
  }

  private struct Fixture {
    struct Signer {
      let secret: [UInt8]
      let key: String

      init(_ scalar: Int) throws {
        secret = Array(repeating: 0, count: 30) + [UInt8(scalar >> 8), UInt8(truncatingIfNeeded: scalar)]
        key = VerifiedNostrEvent.hex(try NostrSchnorr.publicKey(secret: secret))
      }

      func head(subject: String, name: String?, fullName: String? = nil, seconds: Int) throws
        -> [String: Any]
      {
        let tags = [["d", subject], ["p", subject]] + (name.map { name in
          [["active", "true"], ["display_name", name], ["username", "example"],
           ["issuer_label", "Example Org"], ["verified_at", "1"]]
            + (fullName.map { [["full_name", $0]] } ?? [])
        } ?? [["active", "false"]])
        let encoded = try VerifiedNostrEvent.canonicalSerialization(pubkey: key,
          createdAt: seconds, kind: 30382, tags: tags, content: "")
        let digest = Array(SHA256.hash(data: encoded))
        let signature = try NostrSchnorr.sign(message: digest, secret: secret,
          auxiliaryRandomness: Array(repeating: 0, count: 32))
        return ["id": VerifiedNostrEvent.hex(digest), "pubkey": key, "created_at": seconds,
          "kind": 30382, "tags": tags, "content": "", "sig": VerifiedNostrEvent.hex(signature)]
      }
    }

    let root: URL
    let store: BuzzVerifiedNameSnapshotStore
    let primary: BuzzNotificationCacheScope
    let sibling: BuzzNotificationCacheScope
    let privateKey: String

    init() throws {
      let account = try Signer(3)
      privateKey = VerifiedNostrEvent.hex(account.secret)
      root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      store = BuzzVerifiedNameSnapshotStore(containerURL: root)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
      let communities = ["primary", "sibling"].map { id in
        PushLeaseCommunity(id: id, name: id, relayUrl: "wss://\(id).example.org",
          pubkey: account.key, policies: [])
      }
      let saved = try BuzzPushPresentationCacheStore(containerURL: root).replaceCommunities(communities)
      primary = try #require(saved["primary"])
      sibling = try #require(saved["sibling"])
    }

    static func sender(_ index: Int) -> String { String(format: "%064x", index + 1) }
    func loadKey(_ id: String) -> String? { id == "primary" || id == "sibling" ? privateKey : nil }
    func remove() { try? FileManager.default.removeItem(at: root) }

    func file(for scope: BuzzNotificationCacheScope) -> URL {
      BuzzVerifiedNamePublication.fileURL(containerURL: root, scope: scope)
    }

    var requiredFile: URL { root.appendingPathComponent(BuzzPushPresentationCacheStore.fileName) }

    func inode(for scope: BuzzNotificationCacheScope) throws -> NSNumber {
      let attributes = try FileManager.default.attributesOfItem(atPath: file(for: scope).path)
      return try #require(attributes[.systemFileNumber] as? NSNumber)
    }

    func arguments(
      _ scope: BuzzNotificationCacheScope, _ signer: Signer?, found: Int64,
      heads: [([String: Any], Int64)] = [], absent: [(String, Int64)] = [], fullNames: Bool = false
    ) -> [String: Any] {
      [
        "section": "verifiedNames", "communityId": scope.communityID, "relayUrl": scope.relayOrigin,
        "account": scope.account, "notificationSessionId": scope.sessionID,
        "discoveryOrigin": scope.relayOrigin, "authority": signer.map { $0.key as Any } ?? NSNull(),
        "disabled": signer == nil, "fullNames": fullNames, "authorityConfirmedAt": found,
        "heads": heads.map { ["event": $0.0, "confirmedAt": $0.1] },
        "absent": absent.map { ["pubkey": $0.0, "confirmedAt": $0.1] },
      ]
    }

    func frame(
      _ scope: BuzzNotificationCacheScope, _ signer: Signer?, found: Int64,
      heads: [([String: Any], Int64)] = [], absent: [(String, Int64)] = [], fullNames: Bool = false
    ) throws -> BuzzVerifiedNameExport {
      let wire = arguments(scope, signer, found: found, heads: heads, absent: absent,
        fullNames: fullNames)
      return try #require(BuzzVerifiedNameExport(arguments: wire))
    }

    func commit(_ frame: BuzzVerifiedNameExport) throws {
      try #require(try store.apply(frame, loadPrivateKey: loadKey))
    }

    func label(_ subject: String, scope: BuzzNotificationCacheScope) throws
      -> BuzzVerifiedNameSnapshot.Label?
    {
      try store.snapshot(for: scope)?.windowLabel(for: subject)
    }
  }
}
