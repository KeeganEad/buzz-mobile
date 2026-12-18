import Foundation
import XCTest

@testable import BuzzPushKit

/// A lease that opted into group push is woken for mentions of a group the reader is in.
/// The extension finds them by reading mentions of the reader, and shows each as the relay
/// matched it: as if it tagged the reader with `p`.
extension BuzzPushNotificationResolverTests {
  private static let mutedChannelID = "223e4567-e89b-42d3-a456-426614174000"

  private func groupCommunity(groups: Bool) -> PushLeaseCommunity {
    let own = Self.ownPubkey
    return PushLeaseCommunity(
      id: "community-id", name: "Community", relayUrl: "https://relay.example", pubkey: own,
      policies: [
        PushResolutionPolicy(
          filter: PushLeaseFilter(kinds: [9, 40002, 45001, 45003], pTags: [own]),
          ignore: [
            PushLeaseFilter(kinds: [9, 40002, 45001, 45003], authors: [own]),
            PushLeaseFilter(kinds: [9, 40002, 45001, 45003], hTags: [Self.mutedChannelID]),
          ],
          suppress: PushLeaseSuppression(pTagsMax: 20),
          groups: groups ? true : nil)
      ],
      notificationSessionID: "test-session")
  }

  /// Answers the policies' query with `policies` and the mentions read with `mentions`,
  /// and records each mentions read.
  private func serve(
    policies: [VerifiedNostrEvent], mentions: @escaping () -> (Int, [VerifiedNostrEvent])
  ) -> () -> [[[String: Any]]] {
    let lock = NSLock()
    var reads: [[[String: Any]]] = []
    URLProtocolStub.handler = { request in
      let filters =
        try JSONSerialization.jsonObject(with: Self.body(of: request)) as? [[String: Any]] ?? []
      guard filters.contains(where: { $0["#t"] != nil }) else {
        return Self.response(request, status: 200, data: try JSONEncoder().encode(policies))
      }
      lock.lock()
      reads.append(filters)
      lock.unlock()
      let (status, events) = mentions()
      return Self.response(request, status: status, data: try JSONEncoder().encode(events))
    }
    return {
      lock.lock()
      defer { lock.unlock() }
      return reads
    }
  }

  private func pushes(_ community: PushLeaseCommunity) throws -> () -> String? {
    let snapshot = try snapshotData([community])
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: TimeInterval(Self.now))
    let cache = BuzzNotificationCache(directory: root, now: { now }, isCurrent: { _ in true })
    return {
      self.resolve(self.makeResolver(communitiesData: snapshot, cacheOverride: cache, now: now))?
        .body
    }
  }

  private func message(
    _ content: String, secondsAgo: Int, channel: String = channelID, tags: [[String]],
    author: String = profilePrivateKey
  ) throws -> VerifiedNostrEvent {
    try Self.signedEvent(
      privateKey: author, createdAt: Self.now - secondsAgo, kind: 9,
      tags: [["h", channel]] + tags, content: content)
  }

  func testGroupMentionAlertsOnceBesideAMentionByName() throws {
    let mention = try message("You", secondsAgo: 20, tags: [["p", Self.ownPubkey]])
    let group = try message("The team", secondsAgo: 10, tags: [["g", "team"]])
    // My own group mention from another device never shows.
    let own = try message("From my laptop", secondsAgo: 5, tags: [["g", "team"]],
      author: Self.privateKey)
    let reads = serve(policies: [mention]) { (200, [own, group, mention]) }
    let push = try pushes(groupCommunity(groups: true))

    XCTAssertEqual(push(), "The team")
    XCTAssertEqual(push(), "You")
    XCTAssertNil(push(), "neither is shown twice")
    XCTAssertEqual(reads().count, 3, "every push reads mentions")
    let read = try XCTUnwrap(reads().first)
    XCTAssertEqual(read.count, 1, "the mentions read is alone in its request")
    XCTAssertEqual(
      NSDictionary(dictionary: read[0]),
      NSDictionary(dictionary: [
        "#t": ["buzz:mentions", "buzz:mentions-groups"], "#p": [Self.ownPubkey],
        "since": Self.now - 3_600, "limit": 10,
      ]))
  }

  func testGroupMentionInAMutedConversationIsNotShown() throws {
    let muted = try message("Muted team", secondsAgo: 5, channel: Self.mutedChannelID,
      tags: [["g", "team"]])
    _ = serve(policies: []) { (200, [muted]) }
    XCTAssertNil(try pushes(groupCommunity(groups: true))())
  }

  func testLeaseThatDidNotOptInMakesNoMentionsRead() throws {
    let mention = try message("You", secondsAgo: 20, tags: [["p", Self.ownPubkey]])
    let group = try message("The team", secondsAgo: 10, tags: [["g", "team"]])
    let reads = serve(policies: [mention]) { (200, [group]) }
    let push = try pushes(groupCommunity(groups: false))

    XCTAssertEqual(push(), "You")
    XCTAssertNil(push())
    XCTAssertTrue(reads().isEmpty)
  }

  func testFailedMentionsReadResolvesAsWithoutIt() throws {
    let mention = try message("You", secondsAgo: 20, tags: [["p", Self.ownPubkey]])
    let group = try message("The team", secondsAgo: 10, tags: [["g", "team"]])
    var status = 400
    _ = serve(policies: [mention]) { (status, [group]) }
    let push = try pushes(groupCommunity(groups: true))

    XCTAssertEqual(push(), "You")
    XCTAssertNil(push())
    // Nothing was claimed for it, so a later push shows it.
    status = 200
    XCTAssertEqual(push(), "The team")
  }
}
