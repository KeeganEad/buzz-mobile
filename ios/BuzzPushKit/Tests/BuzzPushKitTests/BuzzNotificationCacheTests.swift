import CryptoKit
import Foundation
import Testing

@testable import BuzzPushKit

@Suite("Extension-owned notification cache")
struct BuzzNotificationCacheTests {
  private let key = String(repeating: "0", count: 63) + "1"

  private func scope(
    _ session: String = "login-one", community: String = "community"
  ) throws -> BuzzNotificationCacheScope {
    try #require(
      BuzzNotificationCacheScope(
        community: PushLeaseCommunity(
          id: community, name: "Test", relayUrl: "wss://relay.example",
          pubkey: "account", policies: [], notificationSessionID: session)))
  }

  private func directory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  @Test("Replacement retains the previous avatar; removal rejects a late replacement")
  func replacementAndRemoval() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let scope = try scope()
    let cache = BuzzNotificationCache(directory: root, isCurrent: { $0 == scope })
    let first = try signedEvent(
      privateKey: key, createdAt: 1, kind: 0,
      content: #"{"name":"A","picture":"https://image.example/a.png"}"#)
    try cache.save(event: first, scope: scope)
    let firstRequest = try #require(
      try cache.beginAvatarRequest(
        profileID: first.id, pubkey: first.pubkey, scope: scope))
    let bytes = Data([1, 2, 3])
    try cache.saveAvatar(
      bytes, source: "https://image.example/a.png",
      profileID: first.id, requestID: firstRequest, pubkey: first.pubkey, scope: scope)
    let replacement = try signedEvent(
      privateKey: key, createdAt: 2, kind: 0,
      content: #"{"name":"A","picture":"https://image.example/b.png"}"#)
    try cache.save(event: replacement, scope: scope)
    #expect(try cache.avatar(scope: scope, pubkey: first.pubkey)?.data == bytes)
    let replacementRequest = try #require(
      try cache.beginAvatarRequest(
        profileID: replacement.id, pubkey: first.pubkey, scope: scope))
    let removal = try signedEvent(privateKey: key, createdAt: 3, kind: 0, content: #"{"name":"A"}"#)
    try cache.save(event: removal, scope: scope)
    try cache.saveAvatar(
      bytes, source: "https://image.example/b.png",
      profileID: replacement.id, requestID: replacementRequest, pubkey: first.pubkey, scope: scope)
    #expect(try cache.avatar(scope: scope, pubkey: first.pubkey) == nil)
    try cache.save(event: first, scope: scope)
    #expect(try cache.metadata(scope: scope, kind: 0, author: first.pubkey)?.event.id == removal.id)
  }

  @Test("Two cache objects preserve each other's records and data survives reopening")
  func multipleInstances() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let scope = try scope()
    let first = BuzzNotificationCache(directory: root, isCurrent: { $0 == scope })
    let second = BuzzNotificationCache(directory: root, isCurrent: { $0 == scope })
    let profile = try signedEvent(privateKey: key, kind: 0, content: #"{"name":"A"}"#)
    let channel = try signedEvent(
      privateKey: key, kind: 39000, tags: [["d", "room"], ["name", "General"]])
    try first.save(event: profile, scope: scope)
    try second.save(event: channel, scope: scope)
    #expect(
      try first.metadata(scope: scope, kind: 39000, author: channel.pubkey, identifier: "room")?
        .event == channel)
    #expect(try second.metadata(scope: scope, kind: 0, author: profile.pubkey)?.event == profile)
  }

  @Test("Concurrent notification writers preserve every independent record")
  func concurrentWriters() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let scope = try scope()
    let events = try (0..<24).map { index in
      try signedEvent(
        privateKey: key, kind: 39000,
        tags: [["d", "room-\(index)"], ["name", "Room \(index)"]])
    }
    let errorLock = NSLock()
    var failures: [String] = []
    DispatchQueue.concurrentPerform(iterations: events.count) { index in
      let cache = BuzzNotificationCache(directory: root, isCurrent: { $0 == scope })
      do {
        try cache.save(event: events[index], scope: scope)
        let record = try cache.metadata(
          scope: scope, kind: 39000,
          author: events[index].pubkey, identifier: "room-\(index)")
        if record?.event != events[index] {
          errorLock.lock()
          failures.append("Missing record \(index)")
          errorLock.unlock()
        }
      } catch {
        errorLock.lock()
        failures.append(String(describing: error))
        errorLock.unlock()
      }
    }
    #expect(failures.isEmpty)
    let reopened = BuzzNotificationCache(directory: root, isCurrent: { $0 == scope })
    for (index, event) in events.enumerated() {
      #expect(
        try reopened.metadata(
          scope: scope, kind: 39000,
          author: event.pubkey, identifier: "room-\(index)")?.event == event)
    }
  }

  @Test("A failed batch cannot publish only its channel metadata")
  func atomicBatchFailure() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let scope = try scope()
    let cache = BuzzNotificationCache(directory: root, isCurrent: { $0 == scope })
    let channel = try signedEvent(
      privateKey: key, createdAt: 1, kind: 39000, tags: [["d", "room"]])
    let members = try signedEvent(
      privateKey: key, createdAt: 1, kind: 39002, tags: [["d", "room"]])
    try cache.save(events: [channel, members], scope: scope)
    let newer = try signedEvent(privateKey: key, createdAt: 2, kind: 39000, tags: [["d", "room"]])
    let invalid = try signedEvent(privateKey: key, createdAt: 2, kind: 9)
    #expect(throws: BuzzNotificationCacheError.self) {
      try cache.save(events: [newer, invalid], scope: scope)
    }
    let snapshot = try cache.presentation(
      scope: scope, sender: channel.pubkey,
      channelID: "room", authority: channel.pubkey)
    #expect(snapshot.channel?.event == channel)
    #expect(snapshot.membership?.event == members)
  }

  @Test("Partial channel refreshes cannot reuse an old counterpart")
  func partialChannelRefresh() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let scope = try scope()
    let cache = BuzzNotificationCache(directory: root, isCurrent: { $0 == scope })
    for refreshedKind in [39000, 39002] {
      let old = try [39000, 39002].map {
        try signedEvent(privateKey: key, createdAt: 1, kind: $0, tags: [["d", "room-\(refreshedKind)"]])
      }
      try cache.saveChannel(channel: old[0], membership: old[1], scope: scope)
      let newer = try signedEvent(
        privateKey: key, createdAt: 2, kind: refreshedKind,
        tags: [["d", "room-\(refreshedKind)"]])
      try cache.saveChannel(
        channel: refreshedKind == 39000 ? newer : nil,
        membership: refreshedKind == 39002 ? newer : nil, scope: scope)
      let snapshot = try cache.presentation(
        scope: scope, sender: newer.pubkey,
        channelID: "room-\(refreshedKind)", authority: newer.pubkey)
      #expect(snapshot.channel?.event == (refreshedKind == 39000 ? newer : nil))
      #expect(snapshot.membership?.event == (refreshedKind == 39002 ? newer : nil))
    }
  }

  @Test("Older channel responses cannot invalidate or partly replace a newer pair")
  func olderChannelRefresh() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let scope = try scope()
    let cache = BuzzNotificationCache(directory: root, isCurrent: { $0 == scope })
    let current = try [39000, 39002].map {
      try signedEvent(privateKey: key, createdAt: 2, kind: $0, tags: [["d", "room"]])
    }
    try cache.saveChannel(channel: current[0], membership: current[1], scope: scope)
    let older = try signedEvent(privateKey: key, createdAt: 1, kind: 39000, tags: [["d", "room"]])
    let newer = try signedEvent(privateKey: key, createdAt: 3, kind: 39002, tags: [["d", "room"]])
    try cache.saveChannel(channel: older, membership: nil, scope: scope)
    try cache.saveChannel(channel: older, membership: newer, scope: scope)
    try cache.saveChannel(channel: nil, membership: nil, scope: scope)
    let snapshot = try cache.presentation(
      scope: scope, sender: current[0].pubkey, channelID: "room", authority: current[0].pubkey)
    #expect(snapshot.channel?.event == current[0])
    #expect(snapshot.membership?.event == current[1])
  }

  @Test("Concurrent channel readers see one complete refresh")
  func atomicBatchReaders() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let scope = try scope()
    let pairs = try (1...20).map { version in
      try [39000, 39002].map { kind in
        try signedEvent(privateKey: key, createdAt: version, kind: kind, tags: [["d", "room"]])
      }
    }
    let errorsLock = NSLock()
    var errors: [String] = []
    DispatchQueue.concurrentPerform(iterations: pairs.count) { index in
      let cache = BuzzNotificationCache(directory: root, isCurrent: { $0 == scope })
      do {
        try cache.save(events: pairs[index], scope: scope)
        let snapshot = try cache.presentation(
          scope: scope, sender: pairs[index][0].pubkey,
          channelID: "room", authority: pairs[index][0].pubkey)
        if snapshot.channel?.event.createdAt != snapshot.membership?.event.createdAt {
          errorsLock.lock()
          errors.append("Mixed channel refresh")
          errorsLock.unlock()
        }
      } catch {
        errorsLock.lock()
        errors.append(String(describing: error))
        errorsLock.unlock()
      }
    }
    #expect(errors.isEmpty)
  }

  @Test("Reads do not extend freshness; a successful recheck does")
  func freshness() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let scope = try scope()
    let event = try signedEvent(privateKey: key, kind: 0, content: #"{"name":"A"}"#)
    let first = BuzzNotificationCache(
      directory: root,
      now: { Date(timeIntervalSince1970: 100) }, isCurrent: { $0 == scope })
    try first.save(event: event, scope: scope)
    let cached = try #require(try first.metadata(scope: scope, kind: 0, author: event.pubkey))
    #expect(cached.isFresh(at: Date(timeIntervalSince1970: 3699)))
    #expect(!cached.isFresh(at: Date(timeIntervalSince1970: 3700)))
    let next = BuzzNotificationCache(
      directory: root,
      now: { Date(timeIntervalSince1970: 4000) }, isCurrent: { $0 == scope })
    #expect(
      try next.metadata(scope: scope, kind: 0, author: event.pubkey)?.checkedAt == cached.checkedAt)
    try next.save(event: event, scope: scope)
    #expect(
      try next.metadata(scope: scope, kind: 0, author: event.pubkey)?.checkedAt
        == Date(timeIntervalSince1970: 4000))
  }

  @Test("Removed account is inaccessible and a new sign-in cannot reuse its cache")
  func removedAccount() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let old = try scope()
    let new = try scope("login-two")
    let event = try signedEvent(privateKey: key, kind: 0, content: #"{"name":"A"}"#)
    try BuzzNotificationCache(directory: root, isCurrent: { $0 == old }).save(
      event: event, scope: old)
    let cache = BuzzNotificationCache(directory: root, isCurrent: { $0 == new })
    #expect(throws: BuzzNotificationCacheError.self) {
      try cache.metadata(scope: old, kind: 0, author: event.pubkey)
    }
    #expect(throws: BuzzNotificationCacheError.self) { try cache.save(event: event, scope: old) }
    #expect(try cache.metadata(scope: new, kind: 0, author: event.pubkey) == nil)
    try cache.removeRevokedScopes(keeping: [new])
    #expect(
      !FileManager.default.fileExists(atPath: root.appendingPathComponent(old.directoryName).path))
  }

  @Test("A push's claim leaves a message whose key can't be read, and says whose it is")
  func claimWhileAKeyCantBeRead() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let scope = try scope()
    let message = try signedEvent(privateKey: key, kind: 9, content: "Hello")
    // What the cache is told of the store at each check a claim makes, the last one
    // repeating: two around the read of what was shown, then two around the write
    // that records the claim.
    let rows:
      [(name: String, checks: [BuzzNotificationCacheStanding], claimed: Bool, reported: Bool)] = [
        ("the key can't be read", [.keyUnavailable], false, true),
        (
          "the key stops being readable before the claim is recorded",
          [.current, .current, .keyUnavailable], false, true
        ),
        ("the sign-in is gone", [.revoked], false, false),
        (
          "the sign-in goes before the claim is recorded",
          [.current, .current, .revoked], false, false
        ),
        // Every row above left the message for this one.
        ("the key can be read", [.current], true, false),
        ("the message was claimed", [.current], false, false),
      ]
    for row in rows {
      var checks = row.checks
      let cache = BuzzNotificationCache(
        directory: root, standing: { _ in checks.count > 1 ? checks.removeFirst() : checks[0] })
      var reported: [BuzzNotificationCacheScope] = []
      let index = try cache.claimFirstUnpresented(
        [(event: message, scope: scope)], scopes: [scope],
        keyUnavailable: { reported.append($0) })
      #expect(index == (row.claimed ? 0 : nil), "\(row.name)")
      #expect(reported == (row.reported ? [scope] : []), "\(row.name)")
    }
  }

  @Test("Incomplete cache file is reported, replaced, and can be fetched again")
  func interruptedWriteRecovery() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let scope = try scope()
    let cache = BuzzNotificationCache(directory: root, isCurrent: { $0 == scope })
    let event = try signedEvent(privateKey: key, kind: 0, content: #"{"name":"A"}"#)
    try cache.save(event: event, scope: scope)
    let file = root.appendingPathComponent(scope.directoryName).appendingPathComponent(
      "metadata.json")
    try Data("{broken".utf8).write(to: file)
    #expect(throws: BuzzNotificationCacheError.self) {
      try cache.metadata(scope: scope, kind: 0, author: event.pubkey)
    }
    try cache.save(event: event, scope: scope)
    #expect(try cache.metadata(scope: scope, kind: 0, author: event.pubkey)?.event == event)
  }

  @Test("Bootstrap keeps a session across updates but renews it after removal")
  func bootstrapSession() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let bootstrap = BuzzPushPresentationCacheStore(containerURL: root)
    let community = PushLeaseCommunity(
      id: "community", name: "Test", relayUrl: "wss://relay.example",
      pubkey: "account", policies: [])
    func session() throws -> String? {
      let data = try Data(
        contentsOf: root.appendingPathComponent(BuzzPushPresentationCacheStore.fileName))
      return BuzzPushPresentationCacheSnapshot.decode(data).communities.first?.notificationSessionID
    }
    try bootstrap.replaceCommunities([community])
    let first = try #require(try session())
    try bootstrap.replaceCommunities([community])
    #expect(try session() == first)
    try bootstrap.replaceCommunities([])
    try bootstrap.replaceCommunities([community])
    #expect(try session() != first)
  }

  // MARK: Repairing generic notifications

  private static let start = 1_700_000_000
  private typealias Candidate = (event: VerifiedNostrEvent, scope: BuzzNotificationCacheScope)

  /// A message as the relay would return it. Claims go by id and time only.
  private func message(_ id: String, at createdAt: Int) -> VerifiedNostrEvent {
    VerifiedNostrEvent(
      id: id, pubkey: "sender", createdAt: createdAt, kind: 9, tags: [], content: id, sig: "")
  }

  /// A generic notification delivered at `receivedAt` because `waitingOn` didn't answer.
  private func placeholder(
    _ identifier: String, at receivedAt: Int,
    reason: BuzzGenericNotificationMarker.Reason = .relayFailed,
    waitingOn: [String] = ["community"]
  ) -> BuzzNotificationRepairPlaceholder {
    BuzzNotificationRepairPlaceholder(
      identifier: identifier,
      marker: BuzzGenericNotificationMarker(
        reason: reason, receivedAt: Date(timeIntervalSince1970: TimeInterval(receivedAt)),
        waitingOn: waitingOn))
  }

  /// Claims repairs and names each pairing "placeholder>message", in the order returned,
  /// then each placeholder the claim left undecided as "placeholder?", then each one
  /// whose message was not offered as "placeholder!community".
  private func repairs(
    _ cache: BuzzNotificationCache, _ placeholders: [BuzzNotificationRepairPlaceholder],
    _ candidates: [Candidate], scopes: [BuzzNotificationCacheScope] = [],
    unavailable: Set<String> = [], limit: Int = .max
  ) throws -> [String] {
    let claim = try cache.claimRepairs(
      for: placeholders, from: candidates, scopes: scopes + candidates.map(\.scope),
      unavailable: unavailable, limit: limit)
    return claim.pairings.map {
      "\($0.placeholderIdentifier)>\(candidates[$0.candidate].event.id)"
    } + claim.undecided.sorted().map { "\($0)?" }
      + claim.unoffered.map { "\($0.placeholderIdentifier)!\($0.communityID)" }
  }

  @Test("A repair takes a message from the placeholder's time window and its failed relays")
  func repairEligibility() throws {
    typealias Reason = BuzzGenericNotificationMarker.Reason
    let lookBack = BuzzNotificationCache.repairLookBack
    #expect(lookBack == 75 * 60)
    let rows: [(name: String, offset: Int, reason: Reason, waitingOn: [String], paired: Bool)] = [
      ("created 75 minutes before", -lookBack, .relayFailed, ["community"], true),
      ("created a second earlier still", -lookBack - 1, .relayFailed, ["community"], false),
      ("created a minute after", 60, .relayFailed, ["community"], true),
      ("created a second later still", 61, .relayFailed, ["community"], false),
      ("another relay failed", -10, .relayFailed, ["elsewhere"], false),
      ("every relay answered, so one may have been behind", -10, .nothingNew, [], true),
      ("the outcome was never known", -10, .expired, [], true),
      ("no relay was queried", -10, .notQueried, [], true),
    ]
    for row in rows {
      let root = try directory()
      defer { try? FileManager.default.removeItem(at: root) }
      let scope = try scope()
      let cache = BuzzNotificationCache(directory: root, isCurrent: { $0 == scope })
      let pairings = try repairs(
        cache,
        [placeholder("p", at: Self.start, reason: row.reason, waitingOn: row.waitingOn)],
        [(message("m", at: Self.start + row.offset), scope)])
      #expect(pairings == (row.paired ? ["p>m"] : []), "\(row.name)")
    }
    #expect(
      BuzzNotificationCache.repairWindow(receivedAt: Date(timeIntervalSince1970: .infinity)) == nil)
  }

  @Test("Each placeholder is repaired once, oldest first, and never with a shown message")
  func repairJourney() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let scope = try scope()
    var clock = Self.start
    // A cache per run models the separate processes that may repair.
    func cache() -> BuzzNotificationCache {
      let now = Date(timeIntervalSince1970: TimeInterval(clock))
      return BuzzNotificationCache(directory: root, now: { now }, isCurrent: { $0 == scope })
    }
    func candidates(_ events: VerifiedNostrEvent...) -> [Candidate] { events.map { ($0, scope) } }
    let minute = 60

    // A message is shown, but the push for one sent just before it fails. Then the
    // relay becomes unreachable and two more pushes fail.
    let shown = message("shown", at: clock)
    #expect(try cache().claimFirstUnpresented(candidates(shown), scopes: [scope]) == 0)
    let early = message("early", at: clock - 30)
    let p0 = placeholder("p0", at: clock + 5)
    let unnoticed = message("unnoticed", at: clock + 10 * minute)
    let first = message("first", at: clock + 20 * minute - 5)
    let second = message("second", at: clock + 40 * minute - 5)
    let p1 = placeholder("p1", at: clock + 20 * minute)
    let p2 = placeholder("p2", at: clock + 40 * minute)

    // Hours later a push gets through and shows its own message.
    clock += 600 * minute
    let latest = message("latest", at: clock)
    #expect(
      try cache().claimFirstUnpresented(candidates(latest, second, first, shown), scopes: [scope])
        == 0)
    #expect(
      try repairs(cache(), [p2, p1, p0], candidates(latest, second, first, shown, early))
        == ["p0>early", "p1>first", "p2>second"],
      "oldest first, skipping only the message shown before the relay went away")

    // A second run agrees, even when the relay now offers an older unshown message.
    #expect(
      try repairs(cache(), [p1, p2], candidates(latest, second, first, unnoticed, shown))
        == ["p1>first", "p2>second"])
    // A placeholder whose message is not offered is not given another one. The claim
    // says which community its message is in, also when that community offers nothing.
    #expect(
      try repairs(cache(), [p2], candidates(latest, first, unnoticed, shown)) == ["p2!community"])
    #expect(try repairs(cache(), [p2, p1], [], scopes: [scope]) == ["p1!community", "p2!community"])
    // Later placeholders get what is left, one message each. A limit counts the
    // pairings returned and leaves the placeholders after them undecided.
    let p3 = placeholder("p3", at: Self.start + 45 * minute)
    let p4 = placeholder("p4", at: Self.start + 50 * minute)
    #expect(
      try repairs(
        cache(), [p4, p3, p1], candidates(latest, second, first, unnoticed, shown), limit: 1)
        == ["p1>first", "p3?", "p4?"])
    #expect(
      try repairs(cache(), [p4, p3], candidates(latest, second, first, unnoticed, shown))
        == ["p3>unnoticed"])

    // A push doesn't show a message a repair has already posted.
    let recent = message("recent", at: clock + 30)
    clock += minute
    #expect(
      try repairs(cache(), [placeholder("p5", at: clock - 20)], candidates(recent, latest))
        == ["p5>recent"])
    #expect(try cache().claimFirstUnpresented(candidates(recent, latest), scopes: [scope]) == nil)
  }

  @Test("A repair pairs nothing it can't check or record, and its record stays bounded")
  func repairStorage() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let scope = try scope()
    let other = try self.scope(community: "elsewhere")
    var current = [scope, other]
    // Communities that are still signed in and whose key can't be read for now.
    var locked: Set<String> = []
    var clock = Self.start + 60 * 60
    let cache = BuzzNotificationCache(
      directory: root, now: { Date(timeIntervalSince1970: TimeInterval(clock)) },
      standing: {
        locked.contains($0.communityID)
          ? .keyUnavailable : current.contains($0) ? .current : .revoked
      })
    let store = root.appendingPathComponent(scope.directoryName, isDirectory: true)
    let file = store.appendingPathComponent("metadata.json")
    let old = message("old", at: Self.start - 20 * 60)
    let new = message("new", at: Self.start - 10 * 60)

    // A revoked community's messages are passed over.
    current = [other]
    let anywhere = placeholder("anywhere", at: Self.start, reason: .expired, waitingOn: [])
    #expect(try repairs(cache, [anywhere], [(old, scope), (new, other)]) == ["anywhere>new"])
    current = [scope, other]

    // A store from before repairs existed dropped shown messages by age, so anything
    // older than its window may have been shown already.
    try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
    try Data(
      #"{"version":1,"metadata":[],"avatars":[],"presented":[{"id":"shown","createdAt":\#(Self.start),"watermark":\#(Self.start)}]}"#
        .utf8
    ).write(to: file)
    let p = placeholder("p", at: Self.start)
    #expect(try repairs(cache, [p], [(new, scope), (old, scope)]) == ["p>new"])

    // An unreadable store pairs nothing and leaves the placeholder undecided.
    let saved = try Data(contentsOf: file)
    try Data("{broken".utf8).write(to: file)
    let q = placeholder("q", at: Self.start + 60)
    let later = message("later", at: Self.start + 30)
    #expect(try repairs(cache, [q], [(later, scope)]) == ["q?"])
    // That holds for a placeholder that waits on no community too: the store may
    // say the message a relay was late with has been shown.
    try Data("{broken".utf8).write(to: file)
    let behind = placeholder("behind", at: Self.start + 60, reason: .nothingNew, waitingOn: [])
    #expect(try repairs(cache, [behind], [(later, scope)]) == ["behind?"])
    // Nor is it given another community's message meanwhile: the store may hold its
    // pairing, and it would then have two. A placeholder that waits on the other
    // community alone can't be paired in the store, and is given the message.
    try Data("{broken".utf8).write(to: file)
    let nearby = message("nearby", at: Self.start + 40)
    let elsewhere = placeholder("elsewhere", at: Self.start + 60, waitingOn: ["elsewhere"])
    #expect(
      try repairs(cache, [behind, elsewhere], [(nearby, other)], scopes: [scope])
        == ["elsewhere>nearby", "behind?"])
    try saved.write(to: file)
    // The same goes for a community whose store can't be read because its key can't.
    let further = message("further", at: Self.start + 45)
    #expect(
      try repairs(cache, [behind], [(further, other)], unavailable: ["community"]) == ["behind?"])
    #expect(try repairs(cache, [behind], [(further, other)]) == ["behind>further"])

    // A key can stop being readable during a pass, after the caller worked out which
    // communities are unavailable. The store is then unreadable, not revoked. A
    // placeholder paired there stays undecided, whether the other community offers
    // nothing or a message, which would be its second. The pass that asks then
    // leaves it showing, although both relays answered and it waits on neither.
    let paired = message("paired", at: Self.start + 50)
    let nearer = message("nearer", at: Self.start + 55)
    let late = placeholder("late", at: Self.start + 60, reason: .nothingNew, waitingOn: [])
    #expect(try repairs(cache, [late], [(paired, scope)], scopes: [other]) == ["late>paired"])
    /// What a pass does with `late` when both relays answered and offered `offered`:
    /// "kept", "removed", or the message it is replaced with.
    func fate(offered: [Candidate]) throws -> String {
      let claim = try cache.claimRepairs(
        for: [late], from: offered, scopes: [scope, other] + offered.map(\.scope))
      let plan = BuzzGenericRepairPlan(
        placeholders: [late], claim: claim, candidateEventIDs: offered.map(\.event.id),
        delivered: ["late"], answered: ["community", "elsewhere"], unanswered: [],
        seen: BuzzForegroundSeen(seenAt: [:]))
      if let replacement = plan.replacements.first {
        return offered[replacement.candidate].event.id
      }
      return plan.settled == ["late"] ? "removed" : "kept"
    }
    let offers: [(name: String, offered: [Candidate])] = [
      ("the other community offers nothing", [(paired, scope)]),
      ("the other community offers a message", [(paired, scope), (nearer, other)]),
      ("neither offers anything", []),
    ]
    locked = ["community"]
    for (name, offered) in offers {
      #expect(try repairs(cache, [late], offered, scopes: [scope, other]) == ["late?"], "\(name)")
      #expect(try fate(offered: offered) == "kept", "\(name)")
    }
    // A key that is found to be missing is a revoked store, which has nothing to
    // offer: the placeholder is not held for it.
    locked = []
    current = [other]
    #expect(try fate(offered: [(paired, scope)]) == "removed")
    current = [scope, other]
    // Nothing was recorded for it while the key could not be read: once it can, the
    // placeholder still has the message it was paired with.
    #expect(try fate(offered: [(paired, scope), (nearer, other)]) == "paired")
    // A push does not show a message from a community whose key can't be read, and
    // does not record it as shown, so a later push still can.
    let unread = message("unread", at: Self.start + 58)
    locked = ["community"]
    #expect(try cache.claimFirstUnpresented([(unread, scope)], scopes: [scope, other]) == nil)
    locked = []
    #expect(try cache.claimFirstUnpresented([(unread, scope)], scopes: [scope, other]) == 0)

    // A pairing that can't be recorded isn't made.
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: store.path)
    #expect(try repairs(cache, [q], [(later, scope)]) == ["q?"])
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.path)
    #expect(try repairs(cache, [q], [(later, scope)]) == ["q>later"])

    // The record keeps the newest messages, and one it has dropped is not offered again.
    let surplus = 4
    let count = BuzzNotificationCache.maximumRepairedMessages + surplus
    let burst = (0..<count).map { message(String(format: "burst-%04d", $0), at: Self.start + 100 + $0) }
    let waiting = (0..<count).map { placeholder(String(format: "w-%04d", $0), at: Self.start + 600) }
    #expect(try repairs(cache, waiting, burst.map { ($0, scope) }).count == count)
    let state = try #require(
      try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    let recorded = try #require(state["repaired"] as? [[String: Any]])
    #expect(recorded.count == BuzzNotificationCache.maximumRepairedMessages)
    #expect(!recorded.contains { $0["id"] as? String == "burst-0000" })
    #expect(
      try repairs(cache, [placeholder("z", at: Self.start + 600)], burst.map { ($0, scope) }) == [])

    // A push finds the store unreadable. It shows its message all the same, and
    // records that in the store that replaces the unreadable one. The new store says
    // its history is lost. So the repair that follows, as in a real pass, pairs
    // neither the message the push showed nor one from before the replacement, which
    // the lost record may have had as shown. The push's message is dated a second
    // ahead, as by a sender's clock, so only its record keeps it from being paired.
    let damage: [(name: String, contents: Data)] = [
      ("undecodable", Data("{broken".utf8)),
      ("written by another version", Data(#"{"version":2,"metadata":[],"avatars":[]}"#.utf8)),
      ("too large", Data(count: BuzzNotificationCache.maximumBytes + 1)),
    ]
    for (name, contents) in damage {
      clock += 60 * 60
      try contents.write(to: file)
      let claimed = message("claimed, \(name)", at: clock + 1)
      let before = message("before, \(name)", at: clock)
      let r = placeholder("r, \(name)", at: clock)
      #expect(
        try cache.claimFirstUnpresented([(claimed, scope), (before, scope)], scopes: [scope, other])
          == 0, "\(name)")
      #expect(try repairs(cache, [r], [(claimed, scope), (before, scope)]) == [], "\(name)")
      // A later push does not show it again.
      #expect(try cache.claimFirstUnpresented([(claimed, scope)], scopes: [scope]) == nil, "\(name)")
      // A message sent after the replacement is paired.
      clock += 30
      let after = message("after, \(name)", at: clock)
      #expect(
        try repairs(cache, [r], [(after, scope), (claimed, scope), (before, scope)])
          == ["r, \(name)>after, \(name)"], "\(name)")
    }
  }

  @Test("A saved repair answer is read back whole or not at all, and every removal deletes it")
  func savedRepairAnswers() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let container = root.appendingPathComponent("group", isDirectory: true)
    let answers = try #require(BuzzNotificationStorage.repairAnswerRoot(containerURL: container))
    let scope = try scope()
    let other = try self.scope(community: "elsewhere")
    var current = [scope, other]
    var locked: Set<String> = []
    var restricted = false
    var clock = Self.start
    // Runs once, inside the age-restriction gate, after a save has written its file.
    var afterTheWrite: (() -> Void)?
    let cache = BuzzNotificationCache(
      directory: root.appendingPathComponent("cache", isDirectory: true),
      now: { Date(timeIntervalSince1970: TimeInterval(clock)) },
      repairAnswerRoot: { answers },
      ifAllowed: { action in
        guard !restricted else { return false }
        action()
        afterTheWrite?()
        afterTheWrite = nil
        return true
      },
      standing: {
        locked.contains($0.communityID)
          ? .keyUnavailable : current.contains($0) ? .current : .revoked
      })
    func file(_ scope: BuzzNotificationCacheScope) -> URL {
      answers.appendingPathComponent(scope.directoryName + ".json")
    }
    func isSaved(_ scope: BuzzNotificationCacheScope) -> Bool {
      FileManager.default.fileExists(atPath: file(scope).path)
    }
    /// The community `scope` is the sign-in of, as the account snapshot holds it.
    func community(_ scope: BuzzNotificationCacheScope) -> PushLeaseCommunity {
      PushLeaseCommunity(
        id: scope.communityID, name: "Test", relayUrl: "wss://relay.example", pubkey: "account",
        policies: [], notificationSessionID: scope.sessionID)
    }
    let first = message("first", at: Self.start - 60)
    let second = message("second", at: Self.start - 30)

    // An answer comes back as it was saved, an empty one too, each under its own
    // community. The directory is in the app group's container and out of backups.
    #expect(cache.repairAnswers(for: [scope, other]).isEmpty)
    try cache.saveRepairAnswer([second, first], covering: ["p"], scope: scope)
    try cache.saveRepairAnswer([], covering: ["p", "q"], scope: other)
    #expect(
      cache.repairAnswers(for: [scope, other]) == [
        "community": BuzzNotificationRepairAnswer(covers: ["p"], events: [second, first]),
        "elsewhere": BuzzNotificationRepairAnswer(covers: ["p", "q"], events: []),
      ])
    #expect(
      answers
        == container.appendingPathComponent("notification-repair-answers-v1", isDirectory: true))
    #expect(
      try answers.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    // A later answer replaces the earlier one whole: nothing of it is kept.
    try cache.saveRepairAnswer([second], covering: ["q"], scope: scope)
    #expect(
      cache.repairAnswers(for: [scope])
        == ["community": BuzzNotificationRepairAnswer(covers: ["q"], events: [second])])

    // An answer names each generic notification by its identifier and the second it
    // arrived, so one delivered later under the same identifier is not covered.
    #expect(placeholder("p", at: Self.start).savedAnswerKey == "\(Self.start):p")
    #expect(
      placeholder("p", at: Self.start).savedAnswerKey
        != placeholder("p", at: Self.start + 1).savedAnswerKey)
    // What a saved answer offers is decided when it is read: the messages its
    // community's policies match as they stand then, none of the account's own, each
    // once, newest first.
    func said(_ id: String, in channel: String, by pubkey: String = "sender", at createdAt: Int)
      -> VerifiedNostrEvent
    {
      VerifiedNostrEvent(
        id: id, pubkey: pubkey, createdAt: createdAt, kind: 9, tags: [["h", channel]],
        content: id, sig: "")
    }
    let subscribed = PushLeaseCommunity(
      id: "community", name: "Test", relayUrl: "wss://relay.example", pubkey: "account",
      policies: [PushResolutionPolicy(filter: PushLeaseFilter(kinds: [9], hTags: ["kept"]))],
      notificationSessionID: "login-one")
    #expect(
      BuzzPushNotificationResolver.savedMessages(
        [
          said("older", in: "kept", at: 1), said("in a channel since left", in: "left", at: 2),
          said("mine", in: "kept", by: "account", at: 3), said("newer", in: "kept", at: 4),
          said("newer", in: "kept", at: 4),
        ], in: subscribed
      ).map(\.id) == ["newer", "older"])

    // What keeps a saved answer from being used, and whether its file is deleted
    // for it. `read` are the communities whose answer is still returned.
    let padded =
      Data(#"{"version":1,"savedAt":\#(Self.start),"placeholders":["p"],"events":[]}"#.utf8)
      + Data(repeating: 0x20, count: BuzzPushNotificationResolver.maximumRepairResponseBytes)
    let rows: [(name: String, spoil: () throws -> Void, read: [String], kept: Bool)] = [
      ("nothing", {}, ["community", "elsewhere"], true),
      ("its community is signed out", { current = [other] }, ["elsewhere"], false),
      ("its community's key can't be read yet", { locked = ["community"] }, ["elsewhere"], true),
      ("an age restriction holds", { restricted = true }, [], true),
      (
        "it is a second short of an hour old",
        { clock += Int(BuzzNotificationCache.repairAnswerLifetime) - 1 },
        ["community", "elsewhere"], true
      ),
      (
        "it is an hour old", { clock += Int(BuzzNotificationCache.repairAnswerLifetime) }, [],
        false
      ),
      ("it was saved later than now", { clock -= 1 }, [], false),
      ("it can't be decoded", { try Data("{".utf8).write(to: file(scope)) }, ["elsewhere"], false),
      (
        "it is another version",
        {
          try Data(
            #"{"version":2,"savedAt":\#(Self.start),"placeholders":["p"],"events":[]}"#.utf8
          ).write(to: file(scope))
        }, ["elsewhere"], false
      ),
      (
        "it is larger than the repair's answer may be", { try padded.write(to: file(scope)) },
        ["elsewhere"], false
      ),
    ]
    for row in rows {
      current = [scope, other]
      locked = []
      restricted = false
      clock = Self.start
      try cache.saveRepairAnswer([first], covering: ["p"], scope: scope)
      try cache.saveRepairAnswer([second], covering: ["p"], scope: other)
      try row.spoil()
      #expect(cache.repairAnswers(for: [scope, other]).keys.sorted() == row.read, "\(row.name)")
      #expect(isSaved(scope) == row.kept, "\(row.name)")
      // One that was kept is used again once what held it back has passed.
      current = [scope, other]
      locked = []
      restricted = false
      clock = Self.start
      #expect((cache.repairAnswers(for: [scope])["community"] != nil) == row.kept, "\(row.name)")
    }

    // What keeps an answer from being saved. None of these leaves a file.
    try cache.removeRevokedScopes(keeping: [])
    #expect(!FileManager.default.fileExists(atPath: answers.path))
    current = [other]
    #expect(throws: BuzzNotificationCacheError.self) {
      try cache.saveRepairAnswer([first], covering: ["p"], scope: scope)
    }
    current = [scope, other]
    locked = ["community"]
    #expect(throws: BuzzNotificationCacheError.self) {
      try cache.saveRepairAnswer([first], covering: ["p"], scope: scope)
    }
    locked = []
    // The community is signed out while its answer is being written.
    afterTheWrite = { current = [other] }
    #expect(throws: BuzzNotificationCacheError.self) {
      try cache.saveRepairAnswer([first], covering: ["p"], scope: scope)
    }
    current = [scope, other]
    // An age restriction refuses the save without an error.
    restricted = true
    try cache.saveRepairAnswer([first], covering: ["p"], scope: scope)
    restricted = false
    // An answer that would not fit in what the repair's request may return.
    let long = VerifiedNostrEvent(
      id: "long", pubkey: "sender", createdAt: Self.start, kind: 9, tags: [],
      content: String(
        repeating: "a", count: BuzzPushNotificationResolver.maximumRepairResponseBytes),
      sig: "")
    #expect(throws: BuzzNotificationCacheError.self) {
      try cache.saveRepairAnswer([long], covering: ["p"], scope: scope)
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: answers.path).isEmpty)
    // A cache that was given nowhere to save saves nothing and reads nothing.
    let nowhere = BuzzNotificationCache(
      directory: root.appendingPathComponent("cache", isDirectory: true), isCurrent: { _ in true })
    try nowhere.saveRepairAnswer([first], covering: ["p"], scope: scope)
    #expect(nowhere.repairAnswers(for: [scope]).isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: answers.path).isEmpty)

    // Every removal. Each row saves both answers, leaves a file an interrupted
    // write might, and names what is left afterwards.
    let stray = answers.appendingPathComponent(".dat.nosync0001.abcdef")
    typealias Removal = (
      name: String, remove: () throws -> Void, left: [BuzzNotificationCacheScope]
    )
    let removals: [Removal] = [
      ("a pass that needs one of them", { cache.removeRepairAnswers(keeping: [other]) }, [other]),
      ("a pass that needs neither", { cache.removeRepairAnswers(keeping: []) }, []),
      (
        "a pass while an age restriction holds",
        {
          restricted = true
          cache.removeRepairAnswers(keeping: [scope, other])
        }, []
      ),
      (
        "the extension's next push after a sign-out",
        { try cache.removeRevokedScopes(keeping: [other]) }, [other]
      ),
      (
        "the app's sync of a snapshot that community has left",
        {
          // The store names each sign-in itself, so the two are put in the
          // snapshot first, under the names the answers were saved with.
          let store = BuzzPushPresentationCacheStore(containerURL: container)
          try BuzzPushPresentationCacheStore.encodedBoundedSnapshot(
            BuzzPushPresentationCacheSnapshot(communities: [community(scope), community(other)])
          ).write(to: container.appendingPathComponent(BuzzPushPresentationCacheStore.fileName))
          try store.replaceCommunities([community(scope), community(other)])
          #expect(isSaved(scope) && isSaved(other), "a sync that keeps both keeps their answers")
          try store.replaceCommunities([community(other)])
        }, [other]
      ),
      (
        "the age restriction's purge",
        { try BuzzNotificationStorage.removeRepairAnswers(containerURL: container) }, []
      ),
    ]
    for row in removals {
      restricted = false
      try cache.saveRepairAnswer([first], covering: ["p"], scope: scope)
      try cache.saveRepairAnswer([second], covering: ["p"], scope: other)
      try Data("left behind".utf8).write(to: stray)
      try row.remove()
      #expect(isSaved(scope) == row.left.contains(scope), "\(row.name)")
      #expect(isSaved(other) == row.left.contains(other), "\(row.name)")
      #expect(!FileManager.default.fileExists(atPath: stray.path), "\(row.name)")
    }
    // With nothing saved, and no directory, a removal is not an error.
    try BuzzNotificationStorage.removeRepairAnswers(containerURL: container)
    try BuzzNotificationStorage.removeRepairAnswers(containerURL: container, keeping: [other])
    try BuzzNotificationStorage.removeRepairAnswers(containerURL: nil)
  }

  @Test("The cache stays where earlier versions wrote it")
  func cacheLocation() throws {
    let caches = try #require(
      FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
    #expect(
      BuzzNotificationStorage.cacheRoot()
        == caches.appendingPathComponent("notification-enrichment-v1", isDirectory: true))
  }

  private func signedEvent(
    privateKey: String,
    createdAt: Int = 1_700_000_000,
    kind: Int,
    tags: [[String]] = [],
    content: String = ""
  ) throws -> VerifiedNostrEvent {
    let privateKeyBytes = try #require(VerifiedNostrEvent.hexBytes(privateKey))
    let key = privateKeyBytes
    let pubkey = VerifiedNostrEvent.hex(try NostrSchnorr.publicKey(secret: key))
    let serialization = try VerifiedNostrEvent.canonicalSerialization(
      pubkey: pubkey,
      createdAt: createdAt,
      kind: kind,
      tags: tags,
      content: content
    )
    let digest = Array(SHA256.hash(data: serialization))
    let message = digest
    let randomness = [UInt8](repeating: UInt8(truncatingIfNeeded: createdAt), count: 32)
    let signature = try NostrSchnorr.sign(message: message, secret: key, auxiliaryRandomness: randomness)
    return VerifiedNostrEvent(
      id: VerifiedNostrEvent.hex(digest),
      pubkey: pubkey,
      createdAt: createdAt,
      kind: kind,
      tags: tags,
      content: content,
      sig: VerifiedNostrEvent.hex(signature)
    )
  }
}
