import Foundation
import XCTest

@testable import BuzzPushKit

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

final class BuzzGenericNotificationRepairTests: XCTestCase {
  private typealias Fixtures = BuzzPushNotificationResolverTests
  private typealias Relays = BuzzPushNotificationResolverTests.URLProtocolStub
  private static let genericBody = "You have a new message."
  private static let restrictedBody = "Open Buzz to view this message."

  override func setUp() {
    super.setUp()
    Relays.reset()
  }

  override func tearDown() {
    Relays.reset()
    super.tearDown()
  }

  /// Notification Center, as the extension and the person holding the phone see it.
  private final class NotificationCenterFake: BuzzGenericRepairCenter {
    private struct Entry {
      let identifier: String
      let body: String
      let userInfo: [AnyHashable: Any]
    }
    private let lock = NSLock()
    private var entries: [Entry] = []
    private var added: [(replacement: BuzzGenericRepairReplacement, communicationStyle: Bool)] = []
    private var attempts = 0
    /// Adds that iOS refuses.
    var refusesAdds = false
    var refusesStyledAdds = false
    /// Notifications whose removal doesn't take effect, as when the process is
    /// suspended first.
    var keepsDespiteRemoval: Set<String> = []

    private func locked<T>(_ body: () -> T) -> T {
      lock.lock()
      defer { lock.unlock() }
      return body()
    }

    /// Identifiers of the generic notifications showing, in the order they arrived.
    var generics: [String] {
      locked { entries.filter { $0.body == genericBody }.map(\.identifier) }
    }
    /// The text of every other notification showing, in the order it arrived.
    var messages: [String] { locked { entries.filter { $0.body != genericBody }.map(\.body) } }
    /// Every replacement iOS accepted, in order.
    var replacements: [(replacement: BuzzGenericRepairReplacement, communicationStyle: Bool)] {
      locked { added }
    }
    var addAttempts: Int { locked { attempts } }
    func marker(_ identifier: String) -> BuzzGenericNotificationMarker? {
      locked {
        entries.first { $0.identifier == identifier }.flatMap {
          BuzzGenericNotificationMarker.decodeIfPresent(from: $0.userInfo)
        }
      }
    }

    /// iOS shows the content the extension handed back for a push.
    func deliver(_ identifier: String, body: String, userInfo: [AnyHashable: Any] = [:]) {
      locked { entries.append(Entry(identifier: identifier, body: body, userInfo: userInfo)) }
    }

    /// The person swipes a notification away.
    func dismiss(_ identifier: String) {
      locked { entries.removeAll { $0.identifier == identifier } }
    }

    func deliveredNotifications(completion: @escaping ([BuzzDeliveredNotification]) -> Void) {
      completion(
        locked {
          entries.map { BuzzDeliveredNotification(identifier: $0.identifier, userInfo: $0.userInfo) }
        })
    }

    func post(
      _ replacement: BuzzGenericRepairReplacement, communicationStyle: Bool,
      completion: @escaping (Error?) -> Void
    ) {
      let accepted: Bool = locked {
        attempts += 1
        guard !refusesAdds, !(refusesStyledAdds && communicationStyle) else { return false }
        entries.removeAll { $0.identifier == replacement.identifier }
        entries.append(
          Entry(
            identifier: replacement.identifier, body: replacement.resolution.body, userInfo: [:]))
        added.append((replacement, communicationStyle))
        return true
      }
      completion(accepted ? nil : URLError(.unknown))
    }

    func removeDelivered(identifiers: [String]) {
      locked {
        entries.removeAll {
          identifiers.contains($0.identifier) && !keepsDespiteRemoval.contains($0.identifier)
        }
      }
    }
  }

  /// Two relays that answer `/query` the way a relay does: each filter returns its
  /// newest `limit` messages between `since` and `until`, so a message that matches two
  /// filters comes back twice.
  private final class RelaysFake {
    private let lock = NSLock()
    private var messages: [String: [VerifiedNostrEvent]] = [:]
    private var unreachable: Set<String> = []
    private var windowed: Set<String> = []

    /// Hosts that were asked for a bounded range of time as well as their newest.
    var hostsAskedForAWindow: Set<String> {
      lock.lock()
      defer { lock.unlock() }
      return windowed
    }

    func setUnreachable(_ hosts: Set<String>) {
      lock.lock()
      unreachable = hosts
      lock.unlock()
    }

    func add(_ message: VerifiedNostrEvent, to host: String) {
      lock.lock()
      messages[host, default: []].append(message)
      lock.unlock()
    }

    func delete(_ message: VerifiedNostrEvent, from host: String) {
      lock.lock()
      messages[host]?.removeAll { $0.id == message.id }
      lock.unlock()
    }

    func answer(_ request: URLRequest) throws -> (HTTPURLResponse, Data) {
      let host = request.url?.host ?? ""
      let filters =
        (try JSONSerialization.jsonObject(with: Fixtures.body(of: request)) as? [[String: Any]])
        ?? []
      lock.lock()
      defer { lock.unlock() }
      if filters.contains(where: { $0["until"] != nil }) { windowed.insert(host) }
      guard !unreachable.contains(host) else {
        return Fixtures.response(request, status: 500, data: Data())
      }
      let found = filters.flatMap { filter -> [VerifiedNostrEvent] in
        let kinds = filter["kinds"] as? [Int] ?? []
        let since = filter["since"] as? Int ?? .min
        let until = filter["until"] as? Int ?? .max
        return (messages[host] ?? []).filter {
          kinds.contains($0.kind) && (since...until).contains($0.createdAt)
        }.sorted { $0.createdAt > $1.createdAt }.prefix(filter["limit"] as? Int ?? .max).map { $0 }
      }
      return Fixtures.response(request, status: 200, data: try JSONEncoder().encode(found))
    }
  }

  func testGenericNotificationsAreReplacedByTheMessagesTheyStoodFor() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let container = root.appendingPathComponent("group", isDirectory: true)
    try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    let communities = ["a", "b"].map {
      PushLeaseCommunity(
        id: "community-\($0)", name: $0, relayUrl: "https://\($0).example",
        pubkey: Fixtures.ownPubkey,
        policies: [
          PushResolutionPolicy(filter: PushLeaseFilter(kinds: [9], hTags: [Fixtures.channelID]))
        ],
        notificationSessionID: "test-session")
    }
    let snapshot = try JSONEncoder().encode(PushLeaseSnapshot(communities: communities))
    let suite = "generic-repair-\(UUID().uuidString)"
    let groupDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    addTeardownBlock { groupDefaults.removePersistentDomain(forName: suite) }
    var clock = Int(Date().timeIntervalSince1970)
    let environment = BuzzNotificationEnvironment(
      loadSnapshotData: { snapshot },
      loadPrivateKey: { _ in Fixtures.privateKey },
      assertionIssuer: nil,
      cacheRoot: root.appendingPathComponent("cache", isDirectory: true),
      containerURL: { container },
      selectedCommunityID: { nil },
      foregroundSeenDefaults: groupDefaults,
      now: { Date(timeIntervalSince1970: TimeInterval(clock)) })
    let center = NotificationCenterFake()
    let relays = RelaysFake()
    Relays.handler = relays.answer
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [Relays.self]

    /// Someone sends a message, ten seconds after the last.
    func send(_ text: String, to host: String = "a.example") throws -> VerifiedNostrEvent {
      clock += 10
      let message = try Fixtures.signedEvent(
        privateKey: Fixtures.profilePrivateKey, createdAt: clock, kind: 9,
        tags: [["h", Fixtures.channelID]], content: text)
      relays.add(message, to: host)
      return message
    }
    var pushes = 0
    var budgetRunsOutAtOnce = false
    /// A push arrives. The extension runs a pass and iOS shows what it hands back.
    /// Returns the message the push itself showed, or nil when it stayed generic.
    func push(file: StaticString = #filePath, line: UInt = #line) -> String? {
      pushes += 1
      let receivedAt = Date(timeIntervalSince1970: TimeInterval(clock))
      let repair = environment.makeRepair(
        resolver: environment.makeResolver(session: URLSession(configuration: configuration)),
        center: center,
        schedule: { delay, action in
          // Removal checks run at once. Of the two timeouts, only the budget ever
          // fires, and only when a step says so.
          if delay == BuzzGenericRepairPlatform.removalCheckInterval
            || (budgetRunsOutAtOnce && delay == BuzzGenericNotificationRepair.defaultBudget)
          {
            action()
          }
        })
      let attemptsBefore = center.addAttempts
      var own: BuzzPushResolveOutcome?
      let finished = expectation(description: "pass finished")
      repair.run(
        ownPush: { outcome in
          own = outcome
          XCTAssertEqual(
            center.addAttempts, attemptsBefore,
            "the push's own content is ready before anything is repaired", file: file, line: line)
        },
        completion: { _ in finished.fulfill() })
      wait(for: [finished], timeout: 10)
      guard let outcome = own else {
        XCTFail("the pass finished without resolving its push", file: file, line: line)
        return nil
      }
      let identifier = "push-\(pushes)"
      if BuzzAgeRestrictionSession.isRestricted(containerURL: container) {
        center.deliver(identifier, body: Self.restrictedBody)
        return nil
      }
      guard let resolution = outcome.resolution else {
        center.deliver(
          identifier, body: Self.genericBody,
          userInfo: BuzzGenericNotificationMarker.setting(
            BuzzGenericNotificationMarker(outcome: outcome, receivedAt: receivedAt), in: [:]))
        return nil
      }
      center.deliver(identifier, body: resolution.body)
      return resolution.body
    }
    /// The person opens the app a little later, and it connects to a community's
    /// relay.
    func openApp(connectedTo communityID: String) {
      clock += 10
      let handedOver = expectation(description: "generic notifications handed over")
      environment.makeForegroundHandoff(center: center).communitySeen(communityID) { _ in
        handedOver.fulfill()
      }
      wait(for: [handedOver], timeout: 10)
    }

    // A's relay can't be reached while two messages arrive there. Each push is left
    // generic and says which community it is waiting on. Nothing else changes.
    relays.setUnreachable(["a.example"])
    let first = try send("First missed")
    XCTAssertNil(push())
    _ = try send("Second missed")
    XCTAssertNil(push())
    XCTAssertEqual(center.generics, ["push-1", "push-2"])
    XCTAssertEqual(center.marker("push-1")?.reason, .relayFailed)
    XCTAssertEqual(center.marker("push-1")?.waitingOn, ["community-a"])
    XCTAssertEqual(center.addAttempts, 0)

    // The relay is back for the next message. That push shows its own message, and
    // the two generic notifications are replaced, oldest first, by the messages they
    // stood for. The first one's removal doesn't take effect.
    relays.setUnreachable([])
    center.keepsDespiteRemoval = ["push-1"]
    _ = try send("New")
    XCTAssertEqual(push(), "New")
    XCTAssertEqual(center.generics, ["push-1"])
    XCTAssertEqual(center.messages, ["First missed", "Second missed", "New"])
    XCTAssertEqual(center.replacements.map(\.communicationStyle), [true, true])
    let replacement = try XCTUnwrap(center.replacements.first?.replacement)
    XCTAssertEqual(
      replacement.identifier, "buzz.message.\(first.id)", "named after its message, not the push")
    XCTAssertEqual(replacement.resolution.navigationTarget?.eventID, first.id)
    XCTAssertEqual(
      replacement.resolution.threadIdentifier,
      BuzzPushPresentationIdentity.notificationThread(
        communityID: "community-a", channelID: Fixtures.channelID))
    XCTAssertEqual(
      relays.hostsAskedForAWindow, ["a.example"],
      "only the community a generic notification waits on is asked for more")

    // A push with nothing new of its own doesn't show a repaired message again, and
    // the generic notification that was left behind is removed without a second copy
    // of its replacement.
    center.keepsDespiteRemoval = []
    XCTAssertNil(push(), "a repaired message is not offered to a later push")
    XCTAssertEqual(center.generics, ["push-4"])
    XCTAssertEqual(center.marker("push-4")?.reason, .nothingNew)
    XCTAssertEqual(center.messages, ["First missed", "Second missed", "New"])
    XCTAssertEqual(center.addAttempts, 2, "a repeated repair adds nothing")

    // B's relay goes away for a message. A answered, so the notification that was
    // waiting on nothing is cleared, and the new one waits on B alone.
    relays.setUnreachable(["b.example"])
    let inB = try send("In B", to: "b.example")
    XCTAssertNil(push())
    XCTAssertEqual(center.generics, ["push-5"])
    XCTAssertEqual(center.marker("push-5")?.waitingOn, ["community-b"])
    // A push for A leaves it alone while B still can't be reached.
    _ = try send("While B is down")
    XCTAssertEqual(push(), "While B is down")
    XCTAssertEqual(center.generics, ["push-5"])
    // B answers, but the message has been deleted: the notification has nothing left
    // to stand for and goes.
    relays.setUnreachable([])
    relays.delete(inB, from: "b.example")
    XCTAssertNil(push())
    XCTAssertEqual(center.generics, ["push-7"])
    XCTAssertEqual(center.addAttempts, 2)

    // A generic notification stays until its replacement is in Notification Center.
    relays.setUnreachable(["a.example"])
    _ = try send("Slow to post")
    XCTAssertNil(push())
    XCTAssertEqual(center.generics, ["push-8"], "the one waiting on nothing is cleared again")
    relays.setUnreachable([])
    // The pass runs out of time before it adds anything.
    budgetRunsOutAtOnce = true
    _ = try send("Out of time")
    XCTAssertEqual(push(), "Out of time")
    XCTAssertEqual(center.addAttempts, 2)
    XCTAssertEqual(center.generics, ["push-8"])
    budgetRunsOutAtOnce = false
    // iOS refuses the add, with and without communication styling.
    center.refusesAdds = true
    _ = try send("Refused")
    XCTAssertEqual(push(), "Refused")
    XCTAssertEqual(center.addAttempts, 4, "tried once with each styling")
    XCTAssertEqual(center.generics, ["push-8"], "a failed add removes nothing")
    // iOS refuses communication styling only, so the message is added without it.
    center.refusesAdds = false
    center.refusesStyledAdds = true
    _ = try send("Plain")
    XCTAssertEqual(push(), "Plain")
    XCTAssertEqual(center.replacements.last?.replacement.resolution.body, "Slow to post")
    XCTAssertEqual(center.replacements.last?.communicationStyle, false)
    XCTAssertEqual(center.generics, [])
    center.refusesStyledAdds = false

    // A long outage leaves more generic notifications than one pass repairs, and more
    // messages than a relay's newest few. Each pass replaces the five oldest; a push
    // with nothing newer shows a missed message itself; every message is shown once.
    relays.setUnreachable(["a.example"])
    let missed = (1...12).map { "Missed \($0)" }
    for text in missed {
      _ = try send(text)
      XCTAssertNil(push())
    }
    XCTAssertEqual(center.generics.count, 12)
    relays.setUnreachable([])
    let before = center.replacements.count
    _ = try send("After the outage")
    XCTAssertEqual(push(), "After the outage")
    XCTAssertEqual(
      center.replacements.dropFirst(before).map(\.replacement.resolution.body),
      Array(missed[0..<5]), "the oldest five, which the relay's newest ten no longer include")
    XCTAssertEqual(center.generics.count, 7)
    XCTAssertEqual(push(), "Missed 12")
    XCTAssertEqual(
      center.replacements.dropFirst(before + 5).map(\.replacement.resolution.body),
      Array(missed[5..<10]))
    XCTAssertEqual(center.generics.count, 2)
    XCTAssertEqual(push(), "Missed 11")
    XCTAssertEqual(center.generics, [], "nothing unshown is left for the last two to stand for")
    XCTAssertEqual(center.replacements.count, before + 10)
    for text in missed {
      XCTAssertEqual(center.messages.filter { $0 == text }.count, 1, text)
    }

    // While an age restriction is in force nothing is added, and the generic
    // notification is left for the extension's own clean-up. Once it lifts, the
    // message is added.
    relays.setUnreachable(["a.example"])
    _ = try send("Held back")
    XCTAssertNil(push())
    relays.setUnreachable([])
    let restriction = BuzzAgeRestrictionSession()
    try restriction.restrict(containerURL: container)
    let attempts = center.addAttempts
    _ = try send("Under restriction")
    XCTAssertNil(push())
    XCTAssertEqual(center.addAttempts, attempts, "a restricted session posts nothing")
    XCTAssertEqual(center.generics.count, 1)
    restriction.release()
    _ = try send("Restriction lifted")
    XCTAssertEqual(push(), "Restriction lifted")
    XCTAssertEqual(center.replacements.last?.replacement.resolution.body, "Held back")
    XCTAssertEqual(center.generics, [])

    // A generic notification the person dismissed is not brought back as a message.
    relays.setUnreachable(["a.example"])
    _ = try send("Dismissed")
    XCTAssertNil(push())
    center.dismiss(try XCTUnwrap(center.generics.last))
    relays.setUnreachable([])
    let total = center.addAttempts
    _ = try send("Later")
    XCTAssertEqual(push(), "Later")
    XCTAssertEqual(center.addAttempts, total)
    XCTAssertFalse(center.messages.contains("Dismissed"))

    // The person opens the app. A generic notification stays until the app has
    // connected to the community it waits on. Then the app shows what is unread
    // there and the notification goes, with nothing added in its place.
    relays.setUnreachable(["a.example"])
    _ = try send("Read in the app")
    XCTAssertNil(push())
    let waitingOnA = center.generics
    XCTAssertEqual(waitingOnA.count, 1)
    openApp(connectedTo: "community-b")
    XCTAssertEqual(center.generics, waitingOnA)
    openApp(connectedTo: "community-a")
    XCTAssertEqual(center.generics, [])
    XCTAssertEqual(center.addAttempts, total)

    // The app is closed, and A's relay is still out of reach for the next message.
    // Once it is back, that message replaces its generic notification. The older
    // ones in A that the app has shown are never added, though they are unshown as
    // far as notifications go and the oldest of them would otherwise be picked.
    _ = try send("After the visit")
    XCTAssertNil(push())
    relays.setUnreachable([])
    _ = try send("Back again")
    XCTAssertEqual(push(), "Back again")
    XCTAssertEqual(center.replacements.last?.replacement.resolution.body, "After the visit")
    XCTAssertEqual(center.addAttempts, total + 1)
    XCTAssertEqual(center.generics, [])

    // Neither relay can be reached, so the next generic notification waits on both.
    // Opening the app with only A connected leaves it. A push that reaches B alone
    // then removes it: the app has had A's messages and B has nothing else for it.
    relays.setUnreachable(["a.example", "b.example"])
    _ = try send("During the outage")
    XCTAssertNil(push())
    let waitingOnBoth = center.generics
    XCTAssertEqual(
      waitingOnBoth.first.flatMap(center.marker)?.waitingOn, ["community-a", "community-b"])
    openApp(connectedTo: "community-a")
    XCTAssertEqual(center.generics, waitingOnBoth)
    relays.setUnreachable(["a.example"])
    _ = try send("From B", to: "b.example")
    XCTAssertEqual(push(), "From B")
    XCTAssertEqual(center.generics, [])
    XCTAssertEqual(center.addAttempts, total + 1)
  }

  func testAGenericNotificationIsKeptUntilEverythingItWaitsOnHasAnswered() {
    typealias Reason = BuzzGenericNotificationMarker.Reason
    enum Fate { case replaced, alreadyReplaced, settled, kept }
    // `claim` is what the cache says when it is asked about the notification, and
    // `openInApp` when the app was last open and connected to a community, in
    // seconds after the notification arrived.
    let rows:
      [(
        name: String, reason: Reason, waitingOn: [String], configured: Set<String>,
        answered: Set<String>, openInApp: [String: Int], claim: Fate, expected: Fate
      )] = [
        ("its relay answered with nothing", .relayFailed, ["a"], ["a", "b"], ["a", "b"], [:], .settled, .settled),
        ("its relay failed again", .relayFailed, ["a"], ["a", "b"], ["b"], [:], .settled, .kept),
        ("its community was removed", .relayFailed, ["a"], ["b"], ["b"], [:], .settled, .settled),
        ("no relay was reached", .relayFailed, ["a"], ["b"], [], [:], .settled, .kept),
        ("its outcome was never known and one relay failed", .expired, [], ["a", "b"], ["a"], [:], .settled, .kept),
        ("its outcome was never known and all answered", .expired, [], ["a", "b"], ["a", "b"], [:], .settled, .settled),
        ("nothing was queried and one community still can't be", .notQueried, [], ["a", "b"], ["a"], [:], .settled, .kept),
        ("it waited on nothing", .nothingNew, [], ["a"], ["a"], [:], .settled, .settled),
        ("it waited on nothing and no relay was reached", .nothingNew, [], ["a"], [], [:], .settled, .kept),
        ("the cache could not decide", .relayFailed, ["a"], ["a"], ["a"], [:], .kept, .kept),
        ("it has a message", .relayFailed, ["a"], ["a"], ["a"], [:], .replaced, .replaced),
        ("its message is already showing", .relayFailed, ["a"], ["a"], ["a"], [:], .alreadyReplaced, .alreadyReplaced),
        ("its relay failed again, but the app has been open there since", .relayFailed, ["a"], ["a", "b"], ["b"], ["a": 0], .settled, .settled),
        ("its relay failed again, and the app was last open there before", .relayFailed, ["a"], ["a", "b"], ["b"], ["a": -1], .settled, .kept),
        ("the app has been open there since, but no relay was reached", .relayFailed, ["a"], ["a"], [], ["a": 5], .settled, .kept),
        ("its outcome was never known; one relay answered and the app was open in the other", .expired, [], ["a", "b"], ["a"], ["b": 5], .settled, .settled),
        ("a message is on offer, but the app has been open there since", .relayFailed, ["a"], ["a"], ["a"], ["a": 5], .replaced, .settled),
        ("a message is on offer, and the app was last open there before", .relayFailed, ["a"], ["a"], ["a"], ["a": -1], .replaced, .replaced),
      ]
    for row in rows {
      let arrived = 1_700_000_000
      let placeholder = BuzzNotificationRepairPlaceholder(
        identifier: "p",
        marker: BuzzGenericNotificationMarker(
          reason: row.reason, receivedAt: Date(timeIntervalSince1970: TimeInterval(arrived)),
          waitingOn: row.waitingOn))
      let seen = BuzzForegroundSeen(seenAt: row.openInApp.mapValues { arrived + $0 })
      // The cache is asked only about what a pass may find a message for.
      let asked = !BuzzGenericRepairPlan.claimable(
        [placeholder], answered: row.answered, configured: row.configured, seen: seen
      ).isEmpty
      let paired = asked && [.replaced, .alreadyReplaced].contains(row.claim)
      let plan = BuzzGenericRepairPlan(
        placeholders: [placeholder],
        claim: BuzzNotificationRepairClaim(
          pairings: paired
            ? [BuzzNotificationRepairPairing(placeholderIdentifier: "p", candidate: 0)] : [],
          undecided: asked && row.claim == .kept ? ["p"] : []),
        candidateEventIDs: ["event"],
        delivered: row.claim == .alreadyReplaced ? ["p", "buzz.message.event"] : ["p"],
        configured: row.configured, answered: row.answered, seen: seen)
      let fate: Fate =
        plan.settled == ["p"]
        ? .settled
        : plan.replacements.first.map { $0.isDelivered ? .alreadyReplaced : .replaced } ?? .kept
      XCTAssertEqual(fate, row.expected, row.name)
    }
  }
}
