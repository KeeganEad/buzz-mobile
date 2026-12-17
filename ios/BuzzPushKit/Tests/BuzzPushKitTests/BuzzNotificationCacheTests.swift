import CryptoKit
import Foundation
import Testing

@testable import BuzzPushKit

@Suite("Extension-owned notification cache")
struct BuzzNotificationCacheTests {
  private let key = String(repeating: "0", count: 63) + "1"

  private func scope(_ session: String = "login-one") throws -> BuzzNotificationCacheScope {
    try #require(
      BuzzNotificationCacheScope(
        community: PushLeaseCommunity(
          id: "community", name: "Test", relayUrl: "wss://relay.example",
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

  @Test("Group mentions never push the ordinary messages' newest out of the shown record")
  func groupMentionsKeepTheirOwnNewest() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let scope = try scope()
    let now = 1_700_000_000
    let cache = BuzzNotificationCache(
      directory: root, now: { Date(timeIntervalSince1970: TimeInterval(now)) },
      isCurrent: { $0 == scope })
    func message(_ n: Int, at createdAt: Int) throws -> VerifiedNostrEvent {
      try signedEvent(privateKey: key, createdAt: createdAt, kind: 9, content: "\(n)")
    }
    // One ordinary message, then more group mentions than the record keeps.
    _ = try cache.claimFirstUnpresented([(try message(0, at: now - 60), scope)], scopes: [scope])
    for n in 1...(BuzzNotificationCache.maximumPresentedMessages + 10) {
      _ = try cache.claimFirstUnpresented(
        [(try message(n, at: now - 30 + n % 30), scope)], scopes: [scope], groupMentions: true)
    }
    // The ordinary message's reorder window still rejects an older one.
    let old = try message(-1, at: now - 60 - BuzzNotificationCache.presentationReorderWindow - 1)
    #expect(try cache.claimFirstUnpresented([(old, scope)], scopes: [scope]) == nil)
  }

  @Test("A quiet entry from an earlier development build never holds back an ordinary claim")
  func legacyQuietEntriesAreDropped() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let scope = try scope()
    let now = 1_700_000_000
    let message = try signedEvent(privateKey: key, createdAt: now - 60, kind: 9, content: "hi")
    let directory = root.appendingPathComponent(scope.directoryName, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let legacy: [String: Any] = [
      "version": 1, "metadata": [], "avatars": [],
      "presented": [[
        "id": message.id, "createdAt": now - 60, "watermark": now - 60,
        "group": true, "quiet": true,
      ]],
    ]
    try JSONSerialization.data(withJSONObject: legacy).write(
      to: directory.appendingPathComponent("metadata.json"))
    let cache = BuzzNotificationCache(
      directory: root, now: { Date(timeIntervalSince1970: TimeInterval(now)) },
      isCurrent: { $0 == scope })

    #expect(!cache.isPresented(message, scope: scope))
    #expect(try cache.claimFirstUnpresented([(message, scope)], scopes: [scope]) == 0)
    #expect(try cache.claimFirstUnpresented([(message, scope)], scopes: [scope]) == nil)
  }

  @Test("A group mention shown while the clock ran fast doesn't move group reads into the future")
  func futureGroupWatermarkIsIgnored() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let scope = try scope()
    let now = 1_700_000_000
    let ahead = now + 3600
    let mention = try signedEvent(privateKey: key, createdAt: ahead, kind: 9, content: "@eng")
    // Shown while the clock ran an hour fast.
    let fast = BuzzNotificationCache(
      directory: root, now: { Date(timeIntervalSince1970: TimeInterval(ahead)) },
      isCurrent: { $0 == scope })
    #expect(try fast.claimFirstUnpresented([(mention, scope)], scopes: [scope], groupMentions: true) == 0)

    let cache = BuzzNotificationCache(
      directory: root, now: { Date(timeIntervalSince1970: TimeInterval(now)) },
      isCurrent: { $0 == scope })
    let read = cache.groupRead(scope: scope, key: "relay", enabledAt: now - 600)
    #expect(read.start == now - 600)
    #expect(read.presented.contains(mention.id))
  }

  @Test("A claim whose time runs out during an unreadable read returns nothing")
  func expiryDuringAnUnreadableReadReturnsNothing() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let scope = try scope()
    let now = 1_700_000_000
    let directory = root.appendingPathComponent(scope.directoryName, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data("not json".utf8).write(to: directory.appendingPathComponent("metadata.json"))
    var expired = false
    // The time runs out as the corrupt record is read.
    let cache = BuzzNotificationCache(
      directory: root, now: { Date(timeIntervalSince1970: TimeInterval(now)) },
      isCurrent: { candidate in
        expired = true
        return candidate == scope
      })
    let message = try signedEvent(privateKey: key, createdAt: now - 10, kind: 9, content: "m")
    #expect(
      try cache.claimFirstUnpresented(
        [(message, scope)], scopes: [scope], groupMentions: true, expired: { expired }) == nil)
    // With time left, unreadable storage still returns it, undeduped.
    try Data("not json".utf8).write(to: directory.appendingPathComponent("metadata.json"))
    #expect(
      try cache.claimFirstUnpresented(
        [(message, scope)], scopes: [scope], groupMentions: true, expired: { false }) == 0)
  }

  @Test("A claim whose time runs out as its write preparation fails returns nothing")
  func expiryDuringAFailedWritePreparationReturnsNothing() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let scope = try scope()
    let now = 1_700_000_000
    let file = root.appendingPathComponent(scope.directoryName, isDirectory: true)
      .appendingPathComponent("metadata.json")
    var expired = false
    var checks = 0
    // The read of what was shown checks the scope twice; the third check
    // starts the write's preparation, whose read then fails, as the time runs
    // out.
    let cache = BuzzNotificationCache(
      directory: root, now: { Date(timeIntervalSince1970: TimeInterval(now)) },
      isCurrent: { candidate in
        checks += 1
        if checks == 3 {
          try? FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
          try? Data("not json".utf8).write(to: file)
          expired = true
        }
        return candidate == scope
      })
    let message = try signedEvent(privateKey: key, createdAt: now - 10, kind: 9, content: "m")
    #expect(
      try cache.claimFirstUnpresented(
        [(message, scope)], scopes: [scope], groupMentions: true, expired: { expired }) == nil)
    #expect(checks == 3)
  }

  @Test("A claim scan ends at its deadline, and a later wake claims what it left")
  func claimScanEndsAtTheDeadline() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let scope = try scope()
    let now = 1_700_000_000
    let cache = BuzzNotificationCache(
      directory: root, now: { Date(timeIntervalSince1970: TimeInterval(now)) },
      isCurrent: { $0 == scope })
    let first = try signedEvent(privateKey: key, createdAt: now - 10, kind: 9, content: "first")
    let second = try signedEvent(privateKey: key, createdAt: now - 20, kind: 9, content: "second")
    // Time runs out while the first candidate's write is refused; the scan
    // ends there.
    var expired = false
    var commits = 0
    let claimed = try cache.claimFirstUnpresented(
      [(first, scope), (second, scope)], scopes: [scope], groupMentions: true,
      expired: { expired },
      commit: { _, _ in
        commits += 1
        expired = true
        return false
      })
    #expect(claimed == nil)
    #expect(commits == 1)

    // A later wake claims both, one at a time.
    #expect(try cache.claimFirstUnpresented([(first, scope), (second, scope)], scopes: [scope], groupMentions: true) == 0)
    #expect(try cache.claimFirstUnpresented([(first, scope), (second, scope)], scopes: [scope], groupMentions: true) == 1)
  }

  @Test("A claim whose time runs out during its read prepares no write")
  func expiryDuringTheReadPreparesNoWrite() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let scope = try scope()
    let now = 1_700_000_000
    var expired = false
    var accesses = 0
    // Each access of the scope checks it; the first check, in the read of what
    // was shown, is where the time runs out.
    let cache = BuzzNotificationCache(
      directory: root, now: { Date(timeIntervalSince1970: TimeInterval(now)) },
      isCurrent: { candidate in
        accesses += 1
        expired = true
        return candidate == scope
      })
    let message = try signedEvent(privateKey: key, createdAt: now - 10, kind: 9, content: "m")
    var commits = 0
    let claimed = try cache.claimFirstUnpresented(
      [(message, scope)], scopes: [scope], groupMentions: true,
      expired: { expired },
      commit: { _, _ in
        commits += 1
        return false
      })
    #expect(claimed == nil)
    #expect(commits == 0)
    // Only the read's own checks, before and after it: no second access began.
    #expect(accesses == 2)
  }

  @Test("The viewer's groups are remembered per sign-in and relay key")
  func groupMemoryBelongsToOneSignInAndKey() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let first = try scope("login-one")
    let second = try scope("login-two")
    let cache = BuzzNotificationCache(directory: root, isCurrent: { _ in true })
    let memory = BuzzNotificationCache.GroupMemory(key: "relay-a", asOf: 1_000, joined: ["eng": 900])
    cache.saveGroupMemory(memory, scope: first)
    #expect(cache.groupMemory(scope: first, key: "relay-a") == memory)
    // Another relay key, or another sign-in, inherits nothing.
    #expect(cache.groupMemory(scope: first, key: "relay-b") == nil)
    #expect(cache.groupMemory(scope: second, key: "relay-a") == nil)
  }

  @Test("With only group mentions shown, entries no read can reach are still pruned")
  func groupOnlyEntriesArePruned() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let scope = try scope()
    let now = 1_700_000_000
    let cache = BuzzNotificationCache(
      directory: root, now: { Date(timeIntervalSince1970: TimeInterval(now)) },
      isCurrent: { $0 == scope })
    let old = try signedEvent(privateKey: key, createdAt: now - 2 * 3600, kind: 9, content: "old")
    let fresh = try signedEvent(privateKey: key, createdAt: now, kind: 9, content: "fresh")
    // Shown when it was new.
    let then = BuzzNotificationCache(
      directory: root, now: { Date(timeIntervalSince1970: TimeInterval(now - 2 * 3600)) },
      isCurrent: { $0 == scope })
    _ = try then.claimFirstUnpresented([(old, scope)], scopes: [scope], groupMentions: true)
    #expect(then.isPresented(old, scope: scope))
    _ = try cache.claimFirstUnpresented([(fresh, scope)], scopes: [scope], groupMentions: true)
    #expect(!cache.isPresented(old, scope: scope))
    #expect(cache.isPresented(fresh, scope: scope))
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

  @Test("A removed sign-in's group state goes with it; the locks and the kept one stay")
  func removedAccountGroupState() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let old = try scope()
    let new = try scope("login-two")
    let memory = BuzzNotificationCache.GroupMemory(key: "relay", asOf: 1_000, joined: ["eng": 900])
    let both = BuzzNotificationCache(directory: root, isCurrent: { _ in true })
    both.saveGroupMemory(memory, scope: old)
    both.saveGroupMemory(memory, scope: new)
    try BuzzNotificationCache(directory: root, isCurrent: { $0 == new })
      .removeRevokedScopes(keeping: [new])
    // Checked first: any later read opens them again.
    for lock in ["cache.lock", "groups.lock"] {
      #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(lock).path))
    }
    #expect(both.groupMemory(scope: old, key: "relay") == nil)
    #expect(both.groupMemory(scope: new, key: "relay") == memory)
  }

  @Test("Incomplete cache file is reported, removed, and can be fetched again")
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
