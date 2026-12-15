import Foundation
import Security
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
    /// Runs while iOS is still answering an add it refuses, before the error comes
    /// back to the pass.
    var beforeRefusalReturns: (() -> Void)?
    /// Set for adds iOS takes and never answers. Runs as each one arrives.
    var addNeverAnswered: (() -> Void)?
    /// Notifications whose removal doesn't take effect, as when the process is
    /// suspended first.
    var keepsDespiteRemoval: Set<String> = []
    /// What iOS does with a request for the delivered notifications.
    enum ListAnswer {
      case atOnce
      /// It takes the request and never answers.
      case never
      /// It answers when `answerLateLists` is called.
      case late
    }
    var listAnswer = ListAnswer.atOnce
    private var lateLists: [([BuzzDeliveredNotification]) -> Void] = []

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

    private var delivered: [BuzzDeliveredNotification] {
      locked {
        entries.map { BuzzDeliveredNotification(identifier: $0.identifier, userInfo: $0.userInfo) }
      }
    }

    func deliveredNotifications(completion: @escaping ([BuzzDeliveredNotification]) -> Void) {
      switch listAnswer {
      case .atOnce: completion(delivered)
      case .never: break
      case .late: locked { lateLists.append(completion) }
      }
    }

    /// iOS answers the requests for the delivered notifications it had not answered
    /// yet. Returns how many there were.
    func answerLateLists() -> Int {
      let waiting = locked { () -> [([BuzzDeliveredNotification]) -> Void] in
        defer { lateLists = [] }
        return lateLists
      }
      waiting.forEach { $0(delivered) }
      return waiting.count
    }

    func post(
      _ replacement: BuzzGenericRepairReplacement, communicationStyle: Bool,
      completion: @escaping (Error?) -> Void
    ) {
      if let addNeverAnswered {
        locked { attempts += 1 }
        addNeverAnswered()
        return
      }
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
      if !accepted { beforeRefusalReturns?() }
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

  /// The app group's defaults. A pass reads the record of the app's visits from them
  /// once, when its push's own content is ready and it has both relays' answers, just
  /// before it asks the cache to pair anything, so a step can act at that moment.
  private final class GroupDefaults: UserDefaults {
    var whenVisitsAreRead: (() -> Void)?

    override func dictionary(forKey defaultName: String) -> [String: Any]? {
      if defaultName == BuzzForegroundSeenStore.defaultsKey { whenVisitsAreRead?() }
      return super.dictionary(forKey: defaultName)
    }
  }

  /// Stops whatever reads a signing key next, on the thread that reads it, until a
  /// step lets it go. The repair's request reads a community's key twice: to sign
  /// the request when it is set up, and again as the first thing it does with the
  /// answer, before it decodes the events and checks their signatures. A step that
  /// knows which of those comes next can hold it there, and with it the queue that
  /// work runs on.
  private final class KeyReadHold {
    private let lock = NSLock()
    private var reached: XCTestExpectation?
    private var gate: DispatchSemaphore?

    /// The next key read stops until `release`. The expectation is fulfilled when
    /// it has.
    func holdNextRead(_ description: String) -> XCTestExpectation {
      let reached = XCTestExpectation(description: description)
      lock.lock()
      self.reached = reached
      lock.unlock()
      return reached
    }

    /// Called as a key is read.
    func keyIsRead() {
      lock.lock()
      guard let reached else {
        lock.unlock()
        return
      }
      self.reached = nil
      let gate = DispatchSemaphore(value: 0)
      self.gate = gate
      lock.unlock()
      reached.fulfill()
      gate.wait()
    }

    /// Whether a read is stopped now, or the next one will be.
    var isHolding: Bool {
      lock.lock()
      defer { lock.unlock() }
      return reached != nil || gate != nil
    }

    /// The read that was stopped goes on, and none is stopped after it.
    func release() {
      lock.lock()
      reached = nil
      let gate = self.gate
      self.gate = nil
      lock.unlock()
      gate?.signal()
    }
  }

  /// Two relays that answer `/query` the way a relay does: each filter returns its
  /// newest `limit` events of its kinds, and by its authors if it names any, between
  /// `since` and `until`, so a message that matches two filters comes back twice.
  private final class RelaysFake {
    /// The two requests a pass sends a relay for messages: the push's own, for the
    /// newest, and the repair's, for a bounded range of time.
    enum Ask: Hashable {
      case newest, timeRange
    }

    private let lock = NSLock()
    private var messages: [String: [VerifiedNostrEvent]] = [:]
    private var unreachable: Set<String> = []
    private var failing: [Ask: Set<String>] = [:]
    private var behind: Set<String> = []
    private var asked: [String: [Ask]] = [:]
    private var mixed = 0
    private var lookedUp: [String: Int] = [:]
    private var profilesLookedUp: [String: Int] = [:]
    private var padded: Set<String> = []
    private var holding: Set<Ask> = []
    private var heldRequests: [String: Ask] = [:]
    private var heldAnswers: [(ask: Ask, arrive: () -> Void)] = []

    /// Hosts that were asked for a bounded range of time as well as their newest.
    var hostsAskedForAWindow: Set<String> {
      lock.lock()
      defer { lock.unlock() }
      return Set(asked.filter { $0.value.contains(.timeRange) }.keys)
    }

    /// How many requests of one kind a host has been sent, answered or not.
    func requests(_ ask: Ask, at host: String) -> Int {
      lock.lock()
      defer { lock.unlock() }
      return asked[host, default: []].filter { $0 == ask }.count
    }

    /// Requests that asked for the newest messages and for a range of time at once.
    var requestsForBothAtOnce: Int {
      lock.lock()
      defer { lock.unlock() }
      return mixed
    }

    func setUnreachable(_ hosts: Set<String>) {
      lock.lock()
      unreachable = hosts
      lock.unlock()
    }

    /// How many requests a host has been sent that were not for messages: each looks
    /// up a sender or a conversation.
    func lookups(at host: String) -> Int {
      lock.lock()
      defer { lock.unlock() }
      return lookedUp[host, default: 0]
    }

    /// How many times any relay has been asked for the profile of `pubkey`.
    func profileLookups(of pubkey: String) -> Int {
      lock.lock()
      defer { lock.unlock() }
      return profilesLookedUp[pubkey, default: 0]
    }

    /// From now on the relays take requests of one kind and their answers do not
    /// arrive until `release`. A pass uses the answer to its repair's request only if
    /// it has it when its push's own content is ready, so which of the two arrives
    /// first decides what the pass does.
    func hold(_ ask: Ask) {
      lock.lock()
      holding.insert(ask)
      lock.unlock()
    }

    /// The answers that were held arrive, and later ones arrive at once. With `ask`,
    /// only the answers of that kind do, and the other kind is still held.
    func release(_ ask: Ask? = nil) {
      lock.lock()
      holding = ask.map { holding.subtracting([$0]) } ?? []
      heldRequests = heldRequests.filter { ask != nil && $0.value != ask }
      let answers = heldAnswers.filter { ask == nil || $0.ask == ask }
      heldAnswers.removeAll { ask == nil || $0.ask == ask }
      lock.unlock()
      answers.forEach { $0.arrive() }
    }

    /// The answer to `request` is ready: `arrive` delivers it. Each request is signed,
    /// so its authorization names it.
    func deliver(_ request: URLRequest, arrive: @escaping () -> Void) {
      lock.lock()
      let held = heldRequests[request.value(forHTTPHeaderField: "Authorization") ?? ""]
      if let held { heldAnswers.append((held, arrive)) }
      lock.unlock()
      if held == nil { arrive() }
    }

    /// Hosts whose answers about messages are longer than the repair's request
    /// accepts, to either of a pass's two requests. The events in them are the same.
    func setPadded(_ hosts: Set<String>) {
      lock.lock()
      padded = hosts
      lock.unlock()
    }

    /// Hosts that fail one of a pass's two requests and answer the other, as when
    /// one of them times out.
    func setFailing(_ ask: Ask?, at hosts: Set<String> = []) {
      lock.lock()
      failing = ask.map { [$0: hosts] } ?? [:]
      lock.unlock()
    }

    /// Hosts that answer without their newest message, as a relay does when the copy
    /// it reads from has not caught up.
    func setBehind(_ hosts: Set<String>) {
      lock.lock()
      behind = hosts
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
      // Only a request for messages is one of the two. The rest look up a sender or
      // a channel.
      var ask: Ask?
      if filters.contains(where: { ($0["kinds"] as? [Int] ?? []).contains(9) }) {
        let ranged = filters.filter { $0["until"] != nil }.count
        let sent: Ask = ranged == 0 ? .newest : .timeRange
        if ranged != 0, ranged != filters.count { mixed += 1 }
        asked[host, default: []].append(sent)
        ask = sent
      }
      if let ask, holding.contains(ask) {
        heldRequests[request.value(forHTTPHeaderField: "Authorization") ?? ""] = ask
      }
      if ask == nil {
        lookedUp[host, default: 0] += 1
        for filter in filters where (filter["kinds"] as? [Int] ?? []).contains(0) {
          for author in filter["authors"] as? [String] ?? [] {
            profilesLookedUp[author, default: 0] += 1
          }
        }
      }
      guard !unreachable.contains(host), !(ask.flatMap { failing[$0] } ?? []).contains(host) else {
        return Fixtures.response(request, status: 500, data: Data())
      }
      var held = messages[host] ?? []
      if behind.contains(host), let newest = held.map(\.createdAt).max() {
        held.removeAll { $0.createdAt == newest }
      }
      let found = filters.flatMap { filter -> [VerifiedNostrEvent] in
        let kinds = filter["kinds"] as? [Int] ?? []
        let since = filter["since"] as? Int ?? .min
        let until = filter["until"] as? Int ?? .max
        let authors = filter["authors"] as? [String]
        return held.filter {
          kinds.contains($0.kind) && (since...until).contains($0.createdAt)
            && authors?.contains($0.pubkey.lowercased()) != false
        }.sorted { $0.createdAt > $1.createdAt }.prefix(filter["limit"] as? Int ?? .max).map { $0 }
      }
      var body = try JSONEncoder().encode(found)
      if ask != nil, padded.contains(host) {
        // Leading white space, which a decoder skips.
        body =
          Data(repeating: 0x20, count: BuzzPushNotificationResolver.maximumRepairResponseBytes)
          + body
      }
      return Fixtures.response(request, status: 200, data: body)
    }
  }

  func testGenericNotificationsAreReplacedByTheMessagesTheyStoodFor() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let container = root.appendingPathComponent("group", isDirectory: true)
    try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    func community(_ name: String, subscribed: Bool = true) -> PushLeaseCommunity {
      PushLeaseCommunity(
        id: "community-\(name)", name: name, relayUrl: "https://\(name).example",
        pubkey: Fixtures.ownPubkey,
        policies: subscribed
          ? [PushResolutionPolicy(filter: PushLeaseFilter(kinds: [9], hTags: [Fixtures.channelID]))]
          : [],
        notificationSessionID: "test-session")
    }
    // Messages arrive in A and B. C has no key in the keychain until a step says
    // otherwise, and D has push on with nothing subscribed, so neither can be asked.
    let communities = [
      community("a"), community("b"), community("c"), community("d", subscribed: false),
    ]
    var keyReads: [String: BuzzSigningKeyRead] = ["community-c": .missing]
    let snapshot = try JSONEncoder().encode(PushLeaseSnapshot(communities: communities))
    let suite = "generic-repair-\(UUID().uuidString)"
    let groupDefaults = try XCTUnwrap(GroupDefaults(suiteName: suite))
    addTeardownBlock { groupDefaults.removePersistentDomain(forName: suite) }
    var clock = Int(Date().timeIntervalSince1970)
    // Every read of the account snapshot, and whether it was made on the main
    // thread, where this test runs and where the app reports a visit from.
    let snapshotReadsLock = NSLock()
    var snapshotReads: [Bool] = []
    let keyReadHold = KeyReadHold()
    let environment = BuzzNotificationEnvironment(
      loadSnapshotData: {
        snapshotReadsLock.lock()
        snapshotReads.append(Thread.isMainThread)
        snapshotReadsLock.unlock()
        return snapshot
      },
      readPrivateKey: {
        keyReadHold.keyIsRead()
        return keyReads[$0] ?? .key(Fixtures.privateKey)
      },
      assertionIssuer: nil,
      cacheRoot: root.appendingPathComponent("cache", isDirectory: true),
      containerURL: { container },
      selectedCommunityID: { nil },
      foregroundSeenDefaults: groupDefaults,
      now: { Date(timeIntervalSince1970: TimeInterval(clock)) })
    // Where the extension saves each community's answer to the repair's request.
    let savedAnswers = try XCTUnwrap(
      BuzzNotificationStorage.repairAnswerRoot(containerURL: container))
    let scopeA = try XCTUnwrap(BuzzNotificationCacheScope(community: communities[0]))
    let scopeB = try XCTUnwrap(BuzzNotificationCacheScope(community: communities[1]))
    /// The communities that have an answer saved, by host.
    func saved() -> Set<String> {
      Set(
        [("a.example", scopeA), ("b.example", scopeB)].filter {
          FileManager.default.fileExists(
            atPath: savedAnswers.appendingPathComponent($0.1.directoryName + ".json").path)
        }.map(\.0))
    }
    let center = NotificationCenterFake()
    let relays = RelaysFake()
    Relays.handler = relays.answer
    Relays.deliverAnswer = relays.deliver
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [Relays.self]

    /// Someone sends a message, ten seconds after the last. With `mine`, I send it
    /// myself from another device, and no notification shows it. With `from`, the
    /// holder of that key sends it.
    func send(
      _ text: String, to host: String = "a.example", mine: Bool = false, from key: String? = nil
    ) throws -> VerifiedNostrEvent {
      clock += 10
      let message = try Fixtures.signedEvent(
        privateKey: key ?? (mine ? Fixtures.privateKey : Fixtures.profilePrivateKey),
        createdAt: clock,
        kind: 9,
        tags: [["h", Fixtures.channelID]], content: text)
      relays.add(message, to: host)
      return message
    }
    var pushes = 0
    /// Ends the current pass's budget, for a step that picks the moment itself.
    var runOutOfBudget: (() -> Void)?
    /// Set for a step in which another run of the extension takes the cache's lock as
    /// soon as the push's own content is ready, and keeps it until the step lets go.
    /// The pass's time then runs out as it comes to ask the cache.
    var cacheLockIsTaken = false
    var heldCacheLock: Int32?
    var lastPass: BuzzGenericNotificationRepair?
    /// Set for a step in which a relay's answer to the repair's request arrives only
    /// after the push's own content is ready. `repairAnswerArrives` then delivers it.
    var repairAnswerIsLate = false
    /// Runs once, when the next push's own content is ready and before the pass
    /// pairs anything.
    var whenOwnContentIsReady: (() -> Void)?
    /// Set for a step that decides for itself when the relays' answers reach the
    /// next pass. The relays keep both kinds. This runs once the pass has begun, and
    /// lets go of what it chooses. Whatever is still kept arrives when it returns.
    var whileThePassRuns: (() -> Void)?
    /// Waits for `condition`, which something off this thread brings about.
    func waitUntil(
      _ what: String, file: StaticString = #filePath, line: UInt = #line,
      _ condition: () -> Bool
    ) {
      let deadline = Date().addingTimeInterval(10)
      while !condition() {
        guard Date() < deadline else {
          XCTFail("never happened: \(what)", file: file, line: line)
          return
        }
        Thread.sleep(forTimeInterval: 0.001)
      }
    }
    /// Waits until `pass` has the answer to its repair's request.
    func waitForRepairAnswer(
      _ pass: BuzzGenericNotificationRepair, file: StaticString = #filePath, line: UInt = #line
    ) {
      let deadline = Date().addingTimeInterval(10)
      while !pass.queue.sync(execute: { pass.repairAnswer != nil }) {
        guard Date() < deadline else {
          XCTFail("the repair's request was not answered", file: file, line: line)
          return
        }
        Thread.sleep(forTimeInterval: 0.001)
      }
    }
    /// Waits for the key read a step asked `keyReadHold` to stop. If it is never
    /// made, no later read is stopped in its place. The wait is shorter than the 8
    /// seconds after which the push's own query gives up on an answer the step is
    /// keeping back, since trying again reads a key too.
    func waitForHeldRead(
      _ held: XCTestExpectation, _ otherwise: String, file: StaticString = #filePath,
      line: UInt = #line
    ) {
      guard XCTWaiter().wait(for: [held], timeout: 5) != .completed else { return }
      XCTFail(otherwise, file: file, line: line)
      keyReadHold.release()
    }
    /// The answer a step kept back reaches the last pass, which has ended by then.
    /// It has been saved, and whatever else it leads the pass to do has been done.
    func repairAnswerArrives(file: StaticString = #filePath, line: UInt = #line) {
      relays.release()
      guard let lastPass else { return }
      waitForRepairAnswer(lastPass, file: file, line: line)
      lastPass.repairQueue.sync {}
      lastPass.claimQueue.sync {}
      lastPass.queue.sync {}
    }
    /// The other run lets go of the cache's lock. The claim that waited for it
    /// returns, and whatever that leads the pass to do has been done.
    func releaseCacheLock() {
      guard let descriptor = heldCacheLock else { return }
      heldCacheLock = nil
      flock(descriptor, LOCK_UN)
      close(descriptor)
      lastPass?.claimQueue.sync {}
      lastPass?.queue.sync {}
    }
    /// A push arrives. The extension runs a pass and iOS shows what it hands back.
    /// Returns the message the push itself showed, or nil when it stayed generic.
    func push(file: StaticString = #filePath, line: UInt = #line) -> String? {
      pushes += 1
      runOutOfBudget = nil
      // The pass reads the visits once its push's own content is ready and it is
      // about to ask the cache. Ending its time there means the claim is made, and
      // waits for the lock.
      groupDefaults.whenVisitsAreRead = cacheLockIsTaken ? { runOutOfBudget?() } : nil
      defer { groupDefaults.whenVisitsAreRead = nil }
      let receivedAt = Date(timeIntervalSince1970: TimeInterval(clock))
      let session = URLSession(configuration: configuration)
      // A pass repairs only from what it has when its push's own content is ready,
      // so the relays' two answers arrive in an order the step knows. The answer to
      // the push's own query is kept until the pass has the repair's answer. A step
      // can have it the other way round. When iOS does not answer with the delivered
      // list, no repair's request is sent and nothing is kept.
      let stepDecides = whileThePassRuns
      whileThePassRuns = nil
      let ownAnswerWaits =
        stepDecides == nil && center.listAnswer == .atOnce && !repairAnswerIsLate
      if stepDecides != nil {
        relays.hold(.newest)
        relays.hold(.timeRange)
      } else if ownAnswerWaits {
        relays.hold(.newest)
      } else if repairAnswerIsLate {
        relays.hold(.timeRange)
      }
      let repair = environment.makeRepair(
        resolver: environment.makeResolver(session: session),
        center: center,
        schedule: { delay, action in
          // Removal checks run at once. The budget fires only when a step says so,
          // at a moment the step picks.
          if delay == BuzzGenericRepairPlatform.removalCheckInterval {
            action()
          } else if delay == BuzzGenericNotificationRepair.defaultBudget {
            runOutOfBudget = action
          }
        })
      lastPass = repair
      let attemptsBefore = center.addAttempts
      var own: BuzzPushResolveOutcome?
      let finished = expectation(description: "pass finished")
      repair.run(
        ownPush: { outcome in
          own = outcome
          XCTAssertEqual(
            center.addAttempts, attemptsBefore,
            "the push's own content is ready before anything is repaired", file: file, line: line)
          whenOwnContentIsReady?()
          whenOwnContentIsReady = nil
          if cacheLockIsTaken {
            let descriptor = open(
              root.appendingPathComponent("cache", isDirectory: true)
                .appendingPathComponent("cache.lock").path, O_CREAT | O_RDWR, 0o600)
            XCTAssertEqual(flock(descriptor, LOCK_EX), 0, file: file, line: line)
            heldCacheLock = descriptor
          }
        },
        completion: { _ in finished.fulfill() })
      if let stepDecides {
        stepDecides()
        relays.release()
      } else if ownAnswerWaits {
        waitForRepairAnswer(repair, file: file, line: line)
        relays.release()
      }
      // While the step holds the cache's lock, or a read of a key, the pass ends all
      // the same and nothing on its queue waits for either. If that fails they are
      // let go, so that nothing below waits on a pass that is itself waiting.
      let unblocked = expectation(description: "pass's queue free")
      if XCTWaiter().wait(for: [finished], timeout: 10) != .completed {
        XCTFail("the pass did not end", file: file, line: line)
        releaseCacheLock()
        keyReadHold.release()
        relays.release()
        session.invalidateAndCancel()
      }
      repair.queue.async { unblocked.fulfill() }
      if XCTWaiter().wait(for: [unblocked], timeout: 10) != .completed {
        XCTFail("the pass's queue is waiting for the cache's lock", file: file, line: line)
        releaseCacheLock()
      }
      // Whatever the pass had queued when it ended has run before the step looks,
      // apart from a claim that is waiting for a lock the step still holds.
      if heldCacheLock == nil { repair.claimQueue.sync {} }
      repair.queue.sync {}
      // So has what it saves and deletes, which waits for neither. A step that is
      // holding a key read on that queue looks only once it has let go.
      if !keyReadHold.isHolding { repair.repairQueue.sync {} }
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
    /// relay. Returns how many times the hand-off read the account snapshot. None of
    /// those reads is on the main thread, which the app reports the visit from.
    func openApp(
      connectedTo communityID: String, file: StaticString = #filePath, line: UInt = #line
    ) -> Int {
      clock += 10
      let readsBefore = snapshotReadsLock.withLock { snapshotReads.count }
      let handedOver = expectation(description: "generic notifications handed over")
      environment.makeForegroundHandoff(center: center).communitySeen(communityID) { _ in
        handedOver.fulfill()
      }
      XCTAssertEqual(
        groupDefaults.dictionary(forKey: BuzzForegroundSeenStore.defaultsKey)?[communityID]
          as? Int, clock, "the visit is on record before the report returns", file: file,
        line: line)
      wait(for: [handedOver], timeout: 10)
      let reads = snapshotReadsLock.withLock { Array(snapshotReads[readsBefore...]) }
      XCTAssertFalse(
        reads.contains(true), "the account snapshot was read on the main thread", file: file,
        line: line)
      return reads.count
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

    // A push arrives for a message B's relay does not have yet. Both relays answer
    // and neither offers anything new, so the push is left generic and waits on no
    // community. The earlier one like it, which no unshown message is left for, goes.
    relays.setBehind(["b.example"])
    _ = try send("Late to the relay", to: "b.example")
    XCTAssertNil(push())
    XCTAssertEqual(center.generics, ["push-5"])
    XCTAssertEqual(center.marker("push-5")?.reason, .nothingNew)
    // B's relay has caught up by the next push, which shows its own, newer message.
    // The late one is not lost: it replaces the generic notification its push left.
    relays.setBehind([])
    _ = try send("Next")
    XCTAssertEqual(push(), "Next")
    XCTAssertEqual(center.generics, [])
    XCTAssertEqual(
      center.messages, ["First missed", "Second missed", "New", "Late to the relay", "Next"])
    XCTAssertEqual(center.addAttempts, 3)
    XCTAssertEqual(
      relays.hostsAskedForAWindow, ["a.example", "b.example"],
      "either relay may have been the one behind, so both are asked for that time")

    // B's relay is behind again for another message, whose push is left generic and
    // waits on no community. By the next push B has caught up, and that pass pairs
    // the notification with the late message. It runs out of time while iOS has the
    // add, which is never answered, so the message does not appear.
    relays.setBehind(["b.example"])
    _ = try send("Late again", to: "b.example")
    XCTAssertNil(push())
    XCTAssertEqual(center.marker("push-7")?.reason, .nothingNew)
    relays.setBehind([])
    center.addNeverAnswered = { runOutOfBudget?() }
    _ = try send("Cut short")
    XCTAssertEqual(push(), "Cut short")
    center.addNeverAnswered = nil
    XCTAssertEqual(center.generics, ["push-7"])
    XCTAssertEqual(center.addAttempts, 4, "the one add iOS did not answer")
    XCTAssertFalse(center.messages.contains("Late again"))
    // That pass asked both relays for the time the notification arrived, since its
    // message could be in either, and saved what each answered. While the
    // notification waits, no later pass sends either relay that request again.
    XCTAssertEqual(saved(), ["a.example", "b.example"])
    let whileLateAgainWaits = (
      a: relays.requests(.timeRange, at: "a.example"),
      b: relays.requests(.timeRange, at: "b.example")
    )
    // B's relay then fails. The notification waits on no community, but the message
    // it is paired with is B's and no push will show that message, so it stays.
    relays.setUnreachable(["b.example"])
    _ = try send("With B away")
    XCTAssertEqual(push(), "With B away")
    XCTAssertEqual(center.generics, ["push-7"], "its message is still to come from B")
    XCTAssertEqual(center.addAttempts, 4, "what B saved is not shown while B gives no answer")
    // It stays too while B's key can't be read, and with it what B has paired.
    relays.setUnreachable([])
    keyReads["community-b"] = .unavailable
    _ = try send("With B locked")
    XCTAssertEqual(push(), "With B locked")
    XCTAssertEqual(center.generics, ["push-7"], "it may be paired where nothing can be read")
    XCTAssertEqual(saved(), ["a.example", "b.example"], "B's answer is kept for when it can be")
    // Once B answers, the pass that was cut short is finished.
    keyReads["community-b"] = nil
    _ = try send("B is back")
    XCTAssertEqual(push(), "B is back")
    XCTAssertEqual(center.replacements.last?.replacement.resolution.body, "Late again")
    XCTAssertEqual(center.generics, [])
    XCTAssertEqual(center.addAttempts, 5)
    XCTAssertEqual(relays.requests(.timeRange, at: "a.example"), whileLateAgainWaits.a)
    XCTAssertEqual(
      relays.requests(.timeRange, at: "b.example"), whileLateAgainWaits.b,
      "the message came from what B answered three pushes earlier")
    XCTAssertEqual(saved(), [], "nothing is kept once no generic notification is left")

    // B's relay goes away for a message, and the new generic notification waits on B
    // alone.
    relays.setUnreachable(["b.example"])
    let inB = try send("In B", to: "b.example")
    XCTAssertNil(push())
    XCTAssertEqual(center.generics, ["push-12"])
    XCTAssertEqual(center.marker("push-12")?.waitingOn, ["community-b"])
    // A push for A leaves it alone while B still can't be reached.
    _ = try send("While B is down")
    XCTAssertEqual(push(), "While B is down")
    XCTAssertEqual(center.generics, ["push-12"])
    // B answers, but the message has been deleted: the notification has nothing left
    // to stand for and goes.
    relays.setUnreachable([])
    relays.delete(inB, from: "b.example")
    XCTAssertNil(push())
    XCTAssertEqual(center.generics, ["push-14"])
    XCTAssertEqual(center.addAttempts, 5)

    // A generic notification stays until its replacement is in Notification Center.
    relays.setUnreachable(["a.example"])
    _ = try send("Slow to post")
    XCTAssertNil(push())
    XCTAssertEqual(center.generics, ["push-15"], "the one waiting on nothing is cleared again")
    relays.setUnreachable([])
    // The pass runs out of time while iOS has the add, and iOS never answers it.
    // It is the first push since the notification was delivered, and sends A the
    // repair's request for it. A's answer is saved.
    let beforeSlowToPost = relays.requests(.timeRange, at: "a.example")
    center.addNeverAnswered = { runOutOfBudget?() }
    _ = try send("Out of time")
    XCTAssertEqual(push(), "Out of time")
    center.addNeverAnswered = nil
    XCTAssertEqual(center.addAttempts, 6)
    XCTAssertFalse(center.messages.contains("Slow to post"))
    XCTAssertEqual(center.generics, ["push-15"])
    XCTAssertEqual(relays.requests(.timeRange, at: "a.example"), beforeSlowToPost + 1)
    XCTAssertEqual(saved(), ["a.example"])
    // iOS refuses the add, with and without communication styling.
    center.refusesAdds = true
    _ = try send("Refused")
    XCTAssertEqual(push(), "Refused")
    XCTAssertEqual(center.addAttempts, 8, "tried once with each styling")
    XCTAssertEqual(center.generics, ["push-15"], "a failed add removes nothing")
    // That was the second push while the same notification waits. Its pass tried
    // the add again from what the first one saved, and sent A no repair's request.
    XCTAssertEqual(
      relays.requests(.timeRange, at: "a.example"), beforeSlowToPost + 1,
      "a second push asks A for nothing but its own query")
    // iOS refuses communication styling only, so the message is added without it.
    center.refusesAdds = false
    center.refusesStyledAdds = true
    _ = try send("Plain")
    XCTAssertEqual(push(), "Plain")
    XCTAssertEqual(center.replacements.last?.replacement.resolution.body, "Slow to post")
    XCTAssertEqual(center.replacements.last?.communicationStyle, false)
    XCTAssertEqual(center.generics, [])
    // The third push sent none either. Three pushes, and one repair's request.
    XCTAssertEqual(
      relays.requests(.timeRange, at: "a.example"), beforeSlowToPost + 1,
      "a third push asks A for nothing but its own query")
    XCTAssertEqual(saved(), [])
    // The second try is checked like the first, since iOS takes time to refuse the
    // first. Here A's key is removed before the refusal comes back, as when its
    // account is signed out: the message is not added and its generic notification
    // stays.
    relays.setUnreachable(["a.example"])
    _ = try send("Between the two tries")
    XCTAssertNil(push())
    let betweenTries = center.generics
    XCTAssertEqual(betweenTries.count, 1)
    relays.setUnreachable([])
    var tries = center.addAttempts
    center.beforeRefusalReturns = { keyReads["community-a"] = .missing }
    _ = try send("While signing out")
    XCTAssertEqual(push(), "While signing out")
    XCTAssertEqual(center.addAttempts, tries + 1, "no second try for an account that is gone")
    XCTAssertFalse(center.messages.contains("Between the two tries"))
    XCTAssertEqual(center.generics, betweenTries)
    keyReads["community-a"] = nil
    // Here the pass runs out of time before the refusal comes back. Its push has been
    // handed back by then, so the second try is not made either.
    tries = center.addAttempts
    center.beforeRefusalReturns = { runOutOfBudget?() }
    _ = try send("While time runs out")
    XCTAssertEqual(push(), "While time runs out")
    XCTAssertEqual(center.addAttempts, tries + 1, "no second try once the pass has ended")
    XCTAssertFalse(center.messages.contains("Between the two tries"))
    XCTAssertEqual(center.generics, betweenTries)
    // The next pass makes both tries, and the message is added once.
    center.beforeRefusalReturns = nil
    _ = try send("Both tries")
    XCTAssertEqual(push(), "Both tries")
    XCTAssertEqual(center.addAttempts, tries + 3)
    XCTAssertEqual(center.replacements.last?.replacement.resolution.body, "Between the two tries")
    XCTAssertEqual(center.messages.filter { $0 == "Between the two tries" }.count, 1)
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
    let beforeTheOutageEnds = relays.requests(.timeRange, at: "a.example")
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
    XCTAssertEqual(
      relays.requests(.timeRange, at: "a.example"), beforeTheOutageEnds + 1,
      "one request covers all twelve, and the two passes that finish send none")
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
    // A's answer for it arrives after the next pass has ended, and is saved. It
    // holds the text of A's messages.
    repairAnswerIsLate = true
    _ = try send("Before the restriction")
    XCTAssertEqual(push(), "Before the restriction")
    repairAnswerIsLate = false
    repairAnswerArrives()
    XCTAssertEqual(saved(), ["a.example"])
    let restriction = BuzzAgeRestrictionSession()
    try restriction.restrict(containerURL: container)
    // The extension's clean-up, which it runs when the restriction refuses its
    // notification, deletes what was saved, as the app's purge does.
    environment.removeSavedRepairAnswers()
    XCTAssertEqual(saved(), [])
    let attempts = center.addAttempts
    let underRestriction = relays.requests(.timeRange, at: "a.example")
    _ = try send("Under restriction")
    XCTAssertNil(push())
    XCTAssertEqual(center.addAttempts, attempts, "a restricted session posts nothing")
    XCTAssertEqual(center.generics.count, 1)
    // That pass asked A and had its answer in time. It is not saved.
    XCTAssertEqual(relays.requests(.timeRange, at: "a.example"), underRestriction + 1)
    XCTAssertEqual(saved(), [], "nothing is saved while the restriction holds")
    restriction.release()
    _ = try send("Restriction lifted")
    XCTAssertEqual(push(), "Restriction lifted")
    XCTAssertEqual(center.replacements.last?.replacement.resolution.body, "Held back")
    XCTAssertEqual(center.generics, [])
    XCTAssertEqual(
      relays.requests(.timeRange, at: "a.example"), underRestriction + 2,
      "with nothing saved, A is asked again")

    // Two generic notifications wait on A. The person swipes the older one away
    // while the next push's pass is running, after the pass listed them. The pass
    // adds nothing for it. The other one still gets its own message, not the one
    // the dismissed notification stood for.
    relays.setUnreachable(["a.example"])
    _ = try send("Swiped during the pass")
    XCTAssertNil(push())
    _ = try send("Kept during the pass")
    XCTAssertNil(push())
    let duringThePass = center.generics
    XCTAssertEqual(duringThePass.count, 2)
    relays.setUnreachable([])
    let beforeTheSwipe = center.addAttempts
    whenOwnContentIsReady = { center.dismiss(duringThePass[0]) }
    _ = try send("While swiping")
    XCTAssertEqual(push(), "While swiping")
    XCTAssertNil(whenOwnContentIsReady)
    XCTAssertEqual(center.addAttempts, beforeTheSwipe + 1, "no add for the one that was swiped")
    XCTAssertEqual(center.replacements.last?.replacement.resolution.body, "Kept during the pass")
    XCTAssertFalse(center.messages.contains("Swiped during the pass"))
    XCTAssertEqual(center.generics, [])

    // A generic notification the person dismissed between passes is not brought back
    // as a message either.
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
    XCTAssertEqual(openApp(connectedTo: "community-b"), 1)
    XCTAssertEqual(center.generics, waitingOnA)
    XCTAssertEqual(openApp(connectedTo: "community-a"), 1)
    XCTAssertEqual(center.generics, [])
    XCTAssertEqual(center.addAttempts, total)
    // Messages are still showing and no generic notification is. That is the usual
    // case when the app connects, and the account snapshot is not read for it.
    XCTAssertFalse(center.messages.isEmpty)
    XCTAssertEqual(openApp(connectedTo: "community-a"), 0)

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
    XCTAssertEqual(openApp(connectedTo: "community-a"), 1)
    XCTAssertEqual(center.generics, waitingOnBoth)
    relays.setUnreachable(["a.example"])
    _ = try send("From B", to: "b.example")
    XCTAssertEqual(push(), "From B")
    XCTAssertEqual(center.generics, [])
    XCTAssertEqual(center.addAttempts, total + 1)

    // The phone restarts, and a push arrives before it is first unlocked. No key can
    // be read, so no relay is asked and the notification can't say what it waits on.
    keyReads = Dictionary(uniqueKeysWithValues: communities.map { ($0.id, .unavailable) })
    let beforeUnlock = try send("Before the unlock")
    XCTAssertNil(push())
    let waitingOnAll = center.generics
    XCTAssertEqual(waitingOnAll.first.flatMap(center.marker)?.reason, .notQueried)
    // Once unlocked, A and B answer, but the message has been deleted and C's key
    // still can't be read. C may yet be asked, so the notification stays.
    keyReads = ["community-c": .unavailable]
    relays.setUnreachable([])
    relays.delete(beforeUnlock, from: "a.example")
    _ = try send("After the unlock", to: "b.example")
    XCTAssertEqual(push(), "After the unlock")
    XCTAssertEqual(center.generics, waitingOnAll)
    // C turns out to have no key at all. Like D, which has nothing subscribed, no
    // push can ask it, so nothing waits on it: A and B have answered, and the
    // notification goes.
    keyReads = ["community-c": .missing]
    _ = try send("Later still")
    XCTAssertEqual(push(), "Later still")
    XCTAssertEqual(center.generics, [])
    XCTAssertEqual(center.addAttempts, total + 1)

    // A's key alone can't be read while a message arrives there, and B's relay is
    // down. Neither gave an answer, so the generic notification waits on both.
    keyReads["community-a"] = .unavailable
    relays.setUnreachable(["b.example"])
    _ = try send("While A was locked")
    XCTAssertNil(push())
    let waitingOnLocked = center.generics
    XCTAssertEqual(waitingOnLocked.count, 1)
    XCTAssertEqual(waitingOnLocked.first.flatMap(center.marker)?.reason, .relayFailed)
    XCTAssertEqual(
      waitingOnLocked.first.flatMap(center.marker)?.waitingOn, ["community-b", "community-a"])
    // B answers, with a message of its own, while A's key still can't be read. A has
    // not been asked, so the notification stays.
    relays.setUnreachable([])
    _ = try send("From B while A is locked", to: "b.example")
    XCTAssertEqual(push(), "From B while A is locked")
    XCTAssertEqual(center.generics, waitingOnLocked, "its message may still come from A")
    XCTAssertEqual(center.addAttempts, total + 1)
    // Once A's key can be read, its message replaces the notification.
    keyReads["community-a"] = nil
    _ = try send("A is unlocked")
    XCTAssertEqual(push(), "A is unlocked")
    XCTAssertEqual(center.replacements.last?.replacement.resolution.body, "While A was locked")
    XCTAssertEqual(center.generics, [])
    XCTAssertEqual(center.addAttempts, total + 2)

    // A's store in the extension's cache is damaged while a generic notification
    // waits on A. The next push shows its own message and records it in the store
    // that replaces the damaged one, which knows nothing of what the old one had
    // shown. So the generic notification is not given a message from before the
    // damage, which may be showing already: it goes without one, and no message is
    // in Notification Center twice.
    relays.setUnreachable(["a.example"])
    _ = try send("Before the damage")
    XCTAssertNil(push())
    XCTAssertEqual(center.generics.count, 1)
    relays.setUnreachable([])
    try Data("{damaged".utf8).write(
      to: root.appendingPathComponent("cache", isDirectory: true)
        .appendingPathComponent(scopeA.directoryName, isDirectory: true)
        .appendingPathComponent("metadata.json"))
    _ = try send("Despite the damage")
    XCTAssertEqual(push(), "Despite the damage")
    XCTAssertEqual(center.generics, [])
    XCTAssertEqual(center.addAttempts, total + 2, "nothing from before the damage is added")
    XCTAssertEqual(Set(center.messages).count, center.messages.count, "no message shows twice")
    // The push's message is on record, so a push with nothing newer shows the one
    // before it and not the same one again.
    XCTAssertEqual(push(), "Before the damage")
    // A message sent after the damage replaces its generic notification as before.
    relays.setUnreachable(["a.example"])
    _ = try send("After the damage")
    XCTAssertNil(push())
    relays.setUnreachable([])
    _ = try send("With a new store")
    XCTAssertEqual(push(), "With a new store")
    XCTAssertEqual(center.replacements.last?.replacement.resolution.body, "After the damage")
    XCTAssertEqual(center.generics, [])
    XCTAssertEqual(center.addAttempts, total + 3)
    XCTAssertEqual(Set(center.messages).count, center.messages.count, "no message shows twice")

    // Two generic notifications wait on A. The first one's message is then deleted,
    // so a pass that reaches A has one to remove and one to replace.
    relays.setUnreachable(["a.example"])
    let deleted = try send("Deleted meanwhile")
    XCTAssertNil(push())
    _ = try send("Behind the lock")
    XCTAssertNil(push())
    let behindTheLock = center.generics
    XCTAssertEqual(behindTheLock.count, 2)
    relays.setUnreachable([])
    relays.delete(deleted, from: "a.example")
    // Another run of the extension holds the cache's lock when that pass comes to
    // pair them, and keeps it past the pass's time. The pass ends on time all the
    // same, so its push is shown, and it has changed nothing else.
    cacheLockIsTaken = true
    _ = try send("While the lock is held")
    XCTAssertEqual(push(), "While the lock is held")
    cacheLockIsTaken = false
    XCTAssertNotNil(heldCacheLock)
    XCTAssertEqual(center.generics, behindTheLock)
    XCTAssertEqual(center.addAttempts, total + 3)
    // The lock is let go and the cache answers a pass that has ended. Its answer is
    // not acted on: neither notification is removed and nothing is added.
    releaseCacheLock()
    XCTAssertEqual(center.generics, behindTheLock, "a pass that has ended removes nothing")
    XCTAssertEqual(center.addAttempts, total + 3)
    // The next pass does both.
    _ = try send("Lock released")
    XCTAssertEqual(push(), "Lock released")
    XCTAssertEqual(center.replacements.last?.replacement.resolution.body, "Behind the lock")
    XCTAssertEqual(center.generics, [])
    XCTAssertEqual(center.addAttempts, total + 4)
    XCTAssertEqual(Set(center.messages).count, center.messages.count, "no message shows twice")

    // A's relay answers the push's own query at once and is slow with the repair's
    // request, which is still unanswered when the push's own content is ready. The
    // push is not kept waiting for it: the pass ends there, without its time running
    // out, the push's message is shown, and nothing is repaired.
    relays.setUnreachable(["a.example"])
    _ = try send("Behind a slow request")
    XCTAssertNil(push())
    let behindASlowRequest = center.generics
    XCTAssertEqual(behindASlowRequest.count, 1)
    relays.setUnreachable([])
    let slowRequests = relays.requests(.timeRange, at: "a.example")
    repairAnswerIsLate = true
    _ = try send("Not kept waiting")
    XCTAssertEqual(push(), "Not kept waiting")
    repairAnswerIsLate = false
    XCTAssertEqual(center.generics, behindASlowRequest)
    XCTAssertEqual(center.addAttempts, total + 4)
    XCTAssertEqual(saved(), [])
    // The answer then arrives, to a pass that has ended. It changes nothing in
    // Notification Center, and is saved under the generic notification it was
    // asked for.
    repairAnswerArrives()
    XCTAssertEqual(center.generics, behindASlowRequest, "a pass that has ended repairs nothing")
    XCTAssertEqual(center.addAttempts, total + 4)
    XCTAssertEqual(saved(), ["a.example"])
    XCTAssertEqual(relays.requests(.timeRange, at: "a.example"), slowRequests + 1)
    // A's relay fails the next push's own query, for another message in A. The saved
    // answer names the one generic notification there is, so A is not sent the
    // repair's request. Nor is anything shown from what was saved: A has given this
    // pass no answer, so the pass has reached no relay that could have the message.
    relays.setFailing(.newest, at: ["a.example"])
    _ = try send("While A gave no answer")
    XCTAssertNil(push())
    relays.setFailing(nil)
    XCTAssertEqual(center.generics.count, 2)
    XCTAssertEqual(center.addAttempts, total + 4, "nothing saved is shown without A's answer")
    XCTAssertEqual(relays.requests(.timeRange, at: "a.example"), slowRequests + 1)
    // That push left a second generic notification, which the saved answer does not
    // name. So the next pass asks A once more, for both. The answer is late again,
    // and replaces what was saved.
    repairAnswerIsLate = true
    _ = try send("Asked for the new one")
    XCTAssertEqual(push(), "Asked for the new one")
    repairAnswerIsLate = false
    repairAnswerArrives()
    XCTAssertEqual(relays.requests(.timeRange, at: "a.example"), slowRequests + 2)
    XCTAssertEqual(center.generics.count, 2)
    XCTAssertEqual(center.addAttempts, total + 4)
    // The pass after that finds both named in what was saved. It sends A the push's
    // own query and nothing else, and replaces both, oldest first. With no generic
    // notification left to replace from A, what was saved is deleted.
    _ = try send("From what was saved")
    XCTAssertEqual(push(), "From what was saved")
    XCTAssertEqual(
      relays.requests(.timeRange, at: "a.example"), slowRequests + 2,
      "a generic notification is asked for once")
    XCTAssertEqual(
      center.replacements.suffix(2).map(\.replacement.resolution.body),
      ["Behind a slow request", "While A gave no answer"])
    XCTAssertEqual(center.generics, [])
    XCTAssertEqual(center.addAttempts, total + 6)
    XCTAssertEqual(saved(), [])

    // What is saved goes with the generic notification it was saved for, however
    // that one goes. Each time, a push leaves one that waits on A, and the answer
    // for it is late and so is saved.
    func leftWithASavedAnswer(_ body: String) throws -> String {
      relays.setUnreachable(["a.example"])
      _ = try send(body)
      XCTAssertNil(push())
      relays.setUnreachable([])
      repairAnswerIsLate = true
      _ = try send("After: \(body)")
      XCTAssertEqual(push(), "After: \(body)")
      repairAnswerIsLate = false
      repairAnswerArrives()
      XCTAssertEqual(saved(), ["a.example"])
      XCTAssertEqual(center.generics.count, 1)
      return try XCTUnwrap(center.generics.last)
    }
    // The person swipes it away, which iOS tells nobody. The next push finds no
    // generic notification, asks for nothing and deletes what was saved.
    center.dismiss(try leftWithASavedAnswer("Swiped before a push"))
    let afterTheSwipe = relays.requests(.timeRange, at: "a.example")
    _ = try send("Nothing left to replace")
    XCTAssertEqual(push(), "Nothing left to replace")
    XCTAssertEqual(saved(), [])
    XCTAssertEqual(relays.requests(.timeRange, at: "a.example"), afterTheSwipe)
    // The person opens the app. Connected to B, it leaves the notification and what
    // was saved. Connected to A, it removes the notification, and deletes what was
    // saved because no generic notification is left.
    _ = try leftWithASavedAnswer("Opened before a push")
    XCTAssertEqual(openApp(connectedTo: "community-b"), 1)
    XCTAssertEqual(center.generics.count, 1)
    XCTAssertEqual(saved(), ["a.example"])
    XCTAssertEqual(openApp(connectedTo: "community-a"), 1)
    XCTAssertEqual(center.generics, [])
    XCTAssertEqual(saved(), [])
    // The person swipes it away and then opens the app, which finds no generic
    // notification. It reads no snapshot, and deletes what was saved.
    center.dismiss(try leftWithASavedAnswer("Swiped before the app"))
    XCTAssertEqual(openApp(connectedTo: "community-a"), 0)
    XCTAssertEqual(saved(), [])
    XCTAssertEqual(center.addAttempts, total + 6)

    // A's relay is out of reach for a message from someone else, whose push is left
    // generic and waits on A. I then send ten messages in A from another device, so
    // the newest ten there are all mine.
    relays.setUnreachable(["a.example"])
    _ = try send("Under ten of mine")
    XCTAssertNil(push())
    XCTAssertEqual(center.generics.count, 1)
    for number in 1...10 { _ = try send("Mine \(number)", mine: true) }
    // A's relay comes back and B's goes away for a message in B. A is sent two
    // requests, B one. The push's own query finds nothing to show: B gives no answer
    // and A's newest ten are mine. The older message in A comes back only to the
    // repair's request, so it is not the push's own: the push stays generic and waits
    // on B, and that message replaces the generic notification that stood for it,
    // silently.
    relays.setUnreachable(["b.example"])
    _ = try send("In B meanwhile", to: "b.example")
    var asked = (
      newestA: relays.requests(.newest, at: "a.example"),
      rangeA: relays.requests(.timeRange, at: "a.example"),
      newestB: relays.requests(.newest, at: "b.example"),
      rangeB: relays.requests(.timeRange, at: "b.example")
    )
    XCTAssertNil(push(), "a message only the repair's request returned is not the push's own")
    XCTAssertEqual(center.replacements.last?.replacement.resolution.body, "Under ten of mine")
    XCTAssertEqual(center.addAttempts, total + 7)
    let waitingOnB = center.generics
    XCTAssertEqual(waitingOnB.count, 1)
    XCTAssertEqual(waitingOnB.first.flatMap(center.marker)?.reason, .relayFailed)
    XCTAssertEqual(waitingOnB.first.flatMap(center.marker)?.waitingOn, ["community-b"])
    XCTAssertEqual(relays.requests(.newest, at: "a.example"), asked.newestA + 1)
    XCTAssertEqual(relays.requests(.timeRange, at: "a.example"), asked.rangeA + 1)
    XCTAssertEqual(relays.requests(.newest, at: "b.example"), asked.newestB + 1)
    XCTAssertEqual(
      relays.requests(.timeRange, at: "b.example"), asked.rangeB,
      "no generic notification may stand for a message in B")
    // B's relay is back. A push with nothing newer shows B's message, and the
    // generic notification that waited on B has nothing left to stand for.
    relays.setUnreachable([])
    XCTAssertEqual(push(), "In B meanwhile")
    XCTAssertEqual(center.generics, [])
    XCTAssertEqual(center.addAttempts, total + 7)

    // One relay can answer one of a pass's two requests and fail the other. A
    // generic notification waits on A.
    relays.setUnreachable(["a.example"])
    _ = try send("Between two requests")
    XCTAssertNil(push())
    let betweenRequests = center.generics
    XCTAssertEqual(betweenRequests.count, 1)
    relays.setUnreachable([])
    // A answers the push's own query and fails the repair's request. The push shows
    // its message. A has said nothing about the time the generic notification
    // arrived, so it stays, where a relay that answered with nothing would remove it.
    relays.setFailing(.timeRange, at: ["a.example"])
    _ = try send("Own query answered")
    XCTAssertEqual(push(), "Own query answered")
    XCTAssertEqual(center.generics, betweenRequests, "A has not answered for that time")
    XCTAssertEqual(center.addAttempts, total + 7)
    // The other way round: A fails the push's own query and answers the repair's
    // request. The push is left generic, and the earlier one gets its message.
    relays.setFailing(.newest, at: ["a.example"])
    _ = try send("Repair's request answered")
    XCTAssertNil(push())
    XCTAssertEqual(center.replacements.last?.replacement.resolution.body, "Between two requests")
    XCTAssertEqual(center.addAttempts, total + 8)
    XCTAssertEqual(center.generics.count, 1)
    XCTAssertFalse(center.generics.contains(betweenRequests[0]))
    // With both answered, a push with nothing newer shows the message the last one
    // missed, and the generic notification it left goes.
    relays.setFailing(nil)
    XCTAssertEqual(push(), "Repair's request answered")
    XCTAssertEqual(center.generics, [])

    // A generic notification waits on A, and the message it stood for is deleted
    // before A's relay is back, so the oldest unshown message in its time range is
    // the one the next push is for.
    relays.setUnreachable(["a.example"])
    let deletedBeforeTheWrite = try send("Deleted before the write failed")
    XCTAssertNil(push())
    XCTAssertEqual(center.generics.count, 1)
    relays.setUnreachable([])
    relays.delete(deletedBeforeTheWrite, from: "a.example")
    // A's store can't be written when that push claims its message, and can again
    // by the time the pass pairs. The push shows the message all the same, and the
    // cache has no record that it did. The pass keeps it from the generic
    // notification itself: the message shows once, and the generic notification,
    // with nothing else to stand for, goes.
    let storeA = root.appendingPathComponent("cache", isDirectory: true)
      .appendingPathComponent(scopeA.directoryName, isDirectory: true)
    let makeStoreAWritable = {
      try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: storeA.path)
    }
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: storeA.path)
    addTeardownBlock { makeStoreAWritable() }
    whenOwnContentIsReady = {
      XCTAssertFalse(
        FileManager.default.isWritableFile(atPath: storeA.path),
        "the store was read-only for the push's claim")
      makeStoreAWritable()
    }
    let unrecorded = try send("Claim not recorded")
    XCTAssertEqual(push(), "Claim not recorded")
    XCTAssertNil(whenOwnContentIsReady)
    XCTAssertTrue(FileManager.default.isWritableFile(atPath: storeA.path))
    XCTAssertEqual(center.generics, [])
    XCTAssertEqual(center.addAttempts, total + 8, "the push's own message replaces nothing")
    XCTAssertEqual(center.messages.filter { $0 == "Claim not recorded" }.count, 1)
    // The claim is still not on record, so a later push or pass could take the
    // message again, as before repairs existed. It is deleted here so that the
    // steps below are not offered it.
    relays.delete(unrecorded, from: "a.example")

    // A generic notification waits on A, and A is then signed out, so no push can
    // ask it. B is sent the push's own query alone, since the notification can't be
    // replaced from B. B's answer is still a relay reached: the notification has
    // nothing left to wait on and goes.
    relays.setUnreachable(["a.example"])
    _ = try send("Before signing out")
    XCTAssertNil(push())
    XCTAssertEqual(center.generics.count, 1)
    relays.setUnreachable([])
    // A's answer for it is saved first, by a pass it arrives too late for.
    repairAnswerIsLate = true
    _ = try send("While A is signed in", to: "b.example")
    XCTAssertEqual(push(), "While A is signed in")
    repairAnswerIsLate = false
    repairAnswerArrives()
    XCTAssertEqual(saved(), ["a.example"])
    keyReads["community-a"] = .missing
    asked.rangeA = relays.requests(.timeRange, at: "a.example")
    asked.rangeB = relays.requests(.timeRange, at: "b.example")
    _ = try send("From B alone", to: "b.example")
    XCTAssertEqual(push(), "From B alone")
    XCTAssertEqual(center.generics, [])
    XCTAssertEqual(saved(), [], "what A had saved goes with its sign-in")
    XCTAssertEqual(relays.requests(.timeRange, at: "a.example"), asked.rangeA)
    XCTAssertEqual(relays.requests(.timeRange, at: "b.example"), asked.rangeB)
    XCTAssertEqual(center.addAttempts, total + 8)

    // B's relay can't be reached for a message, whose push is left generic and waits
    // on B.
    relays.setUnreachable(["b.example"])
    _ = try send("Before the list went quiet", to: "b.example")
    XCTAssertNil(push())
    let withoutTheList = center.generics
    XCTAssertEqual(withoutTheList.count, 1)
    relays.setUnreachable([])
    asked.newestB = relays.requests(.newest, at: "b.example")
    asked.rangeB = relays.requests(.timeRange, at: "b.example")

    // iOS takes the next pass's request for the delivered notifications and never
    // answers it. The push is not kept waiting: B is sent the push's own query all
    // the same, and the push shows its message. The pass has no list to repair from,
    // so it ends there, having sent no second request and changed nothing.
    center.listAnswer = .never
    _ = try send("Shown without the list", to: "b.example")
    XCTAssertEqual(push(), "Shown without the list")
    XCTAssertEqual(relays.requests(.newest, at: "b.example"), asked.newestB + 1)
    XCTAssertEqual(relays.requests(.timeRange, at: "b.example"), asked.rangeB)
    XCTAssertEqual(center.generics, withoutTheList)
    XCTAssertEqual(center.addAttempts, total + 8)

    // iOS answers the next pass's request only once the push's own content is ready.
    // B had the push's own query before that. The list is too late for this pass:
    // the push is handed back, and nothing is asked for or repaired with the list.
    center.listAnswer = .late
    _ = try send("Shown before the list", to: "b.example")
    whenOwnContentIsReady = {
      XCTAssertEqual(
        relays.requests(.newest, at: "b.example"), asked.newestB + 2,
        "the relay is asked before the delivered list answers")
      XCTAssertEqual(center.answerLateLists(), 1)
    }
    XCTAssertEqual(push(), "Shown before the list")
    XCTAssertEqual(relays.requests(.timeRange, at: "b.example"), asked.rangeB)
    XCTAssertEqual(center.generics, withoutTheList)
    XCTAssertEqual(center.addAttempts, total + 8)

    // The next pass has its list while the relay is still answering, and replaces
    // the generic notification.
    center.listAnswer = .atOnce
    _ = try send("With the list", to: "b.example")
    XCTAssertEqual(push(), "With the list")
    XCTAssertEqual(relays.requests(.timeRange, at: "b.example"), asked.rangeB + 1)
    XCTAssertEqual(
      center.replacements.last?.replacement.resolution.body, "Before the list went quiet")
    XCTAssertEqual(center.generics, [])
    XCTAssertEqual(center.addAttempts, total + 9)

    // A replacement shows its sender and conversation as the extension's cache has
    // them, since looking them up would hold the push for the network. From here B's
    // relay has a profile for the sender of these messages, and one for a stranger.
    let strangerKey = String(repeating: "0", count: 63) + "3"
    let stranger = try Fixtures.pubkey(for: strangerKey)
    for (key, name) in [(Fixtures.profilePrivateKey, "Ada"), (strangerKey, "Grace")] {
      relays.add(
        try Fixtures.signedEvent(
          privateKey: key, createdAt: clock, kind: 0, tags: [], content: #"{"name":"\#(name)"}"#),
        to: "b.example")
    }
    // The next push looks its own sender up, as a push does, which puts the profile
    // in the cache. The message that sender had sent before it is repaired in the
    // same pass, and shows the name.
    relays.setUnreachable(["b.example"])
    _ = try send("Before its sender was known", to: "b.example")
    XCTAssertNil(push())
    relays.setUnreachable([])
    _ = try send("Looks its sender up", to: "b.example")
    XCTAssertEqual(push(), "Looks its sender up")
    XCTAssertEqual(
      center.replacements.last?.replacement.resolution.body, "Before its sender was known")
    XCTAssertEqual(center.replacements.last?.replacement.resolution.title, "Ada")
    // Two hours later the cached profile is older than a push shows without asking
    // again. B's relay fails the next push's own query, so that push looks nothing
    // up. The repair asks the relay for nothing either: the replacement is added
    // with the name the cache has.
    clock += 2 * 60 * 60
    relays.setUnreachable(["b.example"])
    _ = try send("From a sender cached long ago", to: "b.example")
    XCTAssertNil(push())
    relays.setUnreachable([])
    relays.setFailing(.newest, at: ["b.example"])
    let lookups = relays.lookups(at: "b.example")
    _ = try send("Repaired without a lookup", to: "b.example")
    XCTAssertNil(push())
    XCTAssertEqual(
      center.replacements.last?.replacement.resolution.body, "From a sender cached long ago")
    XCTAssertEqual(center.replacements.last?.replacement.resolution.title, "Ada")
    XCTAssertEqual(
      relays.lookups(at: "b.example"), lookups, "a replacement is built without asking the relay")
    relays.setFailing(nil)
    XCTAssertEqual(push(), "Repaired without a lookup")
    XCTAssertEqual(center.generics, [])
    // The extension has never shown the stranger, so its cache has nothing for them.
    // Their message replaces its generic notification all the same, without a name,
    // and the relay, which has one, is not asked for it.
    relays.setUnreachable(["b.example"])
    _ = try send("From a stranger", to: "b.example", from: strangerKey)
    XCTAssertNil(push())
    relays.setUnreachable([])
    _ = try send("After the stranger", to: "b.example")
    XCTAssertEqual(push(), "After the stranger")
    XCTAssertEqual(center.replacements.last?.replacement.resolution.body, "From a stranger")
    XCTAssertEqual(center.replacements.last?.replacement.resolution.title, "")
    XCTAssertEqual(relays.profileLookups(of: stranger), 0)
    XCTAssertEqual(center.generics, [])
    XCTAssertEqual(center.addAttempts, total + 12)

    // B's relay is behind for a message once more, and the pass that pairs the
    // generic notification with it runs out of time before the message is added.
    relays.setBehind(["b.example"])
    _ = try send("Late before the key locked", to: "b.example")
    XCTAssertNil(push())
    let pairedInB = center.generics
    XCTAssertEqual(pairedInB.count, 1)
    XCTAssertEqual(pairedInB.first.flatMap(center.marker)?.reason, .nothingNew)
    relays.setBehind([])
    center.addNeverAnswered = { runOutOfBudget?() }
    _ = try send("Cut short before the key locked", to: "b.example")
    XCTAssertEqual(push(), "Cut short before the key locked")
    center.addNeverAnswered = nil
    XCTAssertEqual(center.generics, pairedInB)
    XCTAssertEqual(center.addAttempts, total + 13, "the one add iOS did not answer")
    // B's key can be read as the next pass begins, so B is asked and answers, and
    // the push shows its message. The key then stops being readable, before the pass
    // asks the cache. B's store can't be read, which is not B signed out: the
    // notification may be paired there, so it stays, although it waits on no
    // community and the one relay answered.
    whenOwnContentIsReady = { keyReads["community-b"] = .unavailable }
    _ = try send("As the key locks", to: "b.example")
    XCTAssertEqual(push(), "As the key locks")
    XCTAssertNil(whenOwnContentIsReady)
    XCTAssertEqual(center.generics, pairedInB, "it is paired where nothing can be read now")
    XCTAssertEqual(center.addAttempts, total + 13)
    // Once the key can be read again, the pass that was cut short is finished.
    keyReads["community-b"] = nil
    _ = try send("The key is back", to: "b.example")
    XCTAssertEqual(push(), "The key is back")
    XCTAssertEqual(
      center.replacements.last?.replacement.resolution.body, "Late before the key locked")
    XCTAssertEqual(center.generics, [])
    XCTAssertEqual(center.addAttempts, total + 14)

    // The repair's request shares nothing with the push's own query. A generic
    // notification waits on B, the one community still signed in, for the steps that
    // show it.
    relays.setUnreachable(["b.example"])
    _ = try send("Behind a request of its own", to: "b.example")
    XCTAssertNil(push())
    let behindItsOwnRequest = center.generics
    XCTAssertEqual(behindItsOwnRequest.count, 1)
    relays.setUnreachable([])
    // B's relay sends more than the repair's request accepts, to both of the next
    // pass's requests. The push's own query has no limit, as before repairs existed,
    // and shows its message. The repair's answer is dropped, which is no answer: the
    // notification stays, where an answer with nothing in it would remove it.
    relays.setPadded(["b.example"])
    var rangeRequests = relays.requests(.timeRange, at: "b.example")
    _ = try send("Shown from a long answer", to: "b.example")
    XCTAssertEqual(push(), "Shown from a long answer")
    relays.setPadded([])
    XCTAssertEqual(relays.requests(.timeRange, at: "b.example"), rangeRequests + 1)
    XCTAssertEqual(center.generics, behindItsOwnRequest, "an answer over the limit is none")
    XCTAssertEqual(center.addAttempts, total + 14)
    XCTAssertEqual(saved(), [], "and none is saved")
    // Setting the repair's request up reads B's key, to sign it. Here that read is
    // held, once the push's own query is with the relay and iOS has answered with
    // the delivered list. The push is not held with it: its own answer arrives, its
    // message is shown and the pass ends, while the repair's request is still unsent.
    center.listAnswer = .late
    rangeRequests = relays.requests(.timeRange, at: "b.example")
    var newestRequests = relays.requests(.newest, at: "b.example")
    whileThePassRuns = {
      waitUntil("the push's own query reaches the relay") {
        relays.requests(.newest, at: "b.example") == newestRequests + 1
      }
      let held = keyReadHold.holdNextRead("the repair's request is being set up")
      XCTAssertEqual(center.answerLateLists(), 1)
      waitForHeldRead(held, "the repair's request was not set up")
    }
    _ = try send("Not held by the set-up", to: "b.example")
    XCTAssertEqual(push(), "Not held by the set-up")
    center.listAnswer = .atOnce
    XCTAssertEqual(relays.requests(.timeRange, at: "b.example"), rangeRequests)
    XCTAssertEqual(center.generics, behindItsOwnRequest)
    XCTAssertEqual(center.addAttempts, total + 14)
    // The read is let go. The request is sent and answered, to a pass that has
    // ended. It changes nothing in Notification Center, and the answer is saved.
    keyReadHold.release()
    repairAnswerArrives()
    XCTAssertEqual(relays.requests(.timeRange, at: "b.example"), rangeRequests + 1)
    XCTAssertEqual(center.generics, behindItsOwnRequest, "a pass that has ended repairs nothing")
    XCTAssertEqual(saved(), ["b.example"])
    // The next pass repairs from it and sends B no second request.
    _ = try send("After the set-up", to: "b.example")
    XCTAssertEqual(push(), "After the set-up")
    XCTAssertEqual(relays.requests(.timeRange, at: "b.example"), rangeRequests + 1)
    XCTAssertEqual(
      center.replacements.last?.replacement.resolution.body, "Behind a request of its own")
    XCTAssertEqual(center.generics, [])
    XCTAssertEqual(center.addAttempts, total + 15)
    // Another generic notification waits on B, for the step that holds the check.
    relays.setUnreachable(["b.example"])
    _ = try send("Behind a held check", to: "b.example")
    XCTAssertNil(push())
    let behindAHeldCheck = center.generics
    XCTAssertEqual(behindAHeldCheck.count, 1)
    relays.setUnreachable([])
    // Checking the answer starts with another read of B's key, before the events
    // are decoded and their signatures checked. Here B's answer to the repair's
    // request arrives first and that read is held, and with it the queue the answer
    // is checked on. The push's own answer arrives after it and is not held: the
    // push's message is shown and the pass ends, with the check still held.
    rangeRequests = relays.requests(.timeRange, at: "b.example")
    newestRequests = relays.requests(.newest, at: "b.example")
    whileThePassRuns = {
      waitUntil("both of the pass's requests reach the relay") {
        relays.requests(.timeRange, at: "b.example") == rangeRequests + 1
          && relays.requests(.newest, at: "b.example") == newestRequests + 1
      }
      let held = keyReadHold.holdNextRead("the repair's answer is being checked")
      relays.release(.timeRange)
      waitForHeldRead(held, "the repair's answer was not checked")
    }
    _ = try send("Not held by the check", to: "b.example")
    XCTAssertEqual(push(), "Not held by the check")
    XCTAssertEqual(center.generics, behindAHeldCheck)
    XCTAssertEqual(center.addAttempts, total + 15)
    XCTAssertEqual(saved(), [], "an answer is saved once it has been checked, not before")
    // The read is let go, and the answer is checked for a pass that has ended, and
    // saved.
    keyReadHold.release()
    repairAnswerArrives()
    XCTAssertEqual(center.generics, behindAHeldCheck, "a pass that has ended repairs nothing")
    XCTAssertEqual(center.addAttempts, total + 15)
    XCTAssertEqual(saved(), ["b.example"])
    // With nothing held, the next pass replaces the notification, from what was
    // saved.
    _ = try send("Nothing held", to: "b.example")
    XCTAssertEqual(push(), "Nothing held")
    XCTAssertEqual(relays.requests(.timeRange, at: "b.example"), rangeRequests + 1)
    XCTAssertEqual(center.replacements.last?.replacement.resolution.body, "Behind a held check")
    XCTAssertEqual(center.generics, [])
    XCTAssertEqual(center.addAttempts, total + 16)

    // No generic notification is left, and nothing is left saved.
    XCTAssertEqual(saved(), [])
    XCTAssertFalse(FileManager.default.fileExists(atPath: savedAnswers.path))

    XCTAssertEqual(
      relays.requestsForBothAtOnce, 0, "the push's own query never asks for a range of time")
    // Every one of the repair's requests was sent at low priority, and nothing else
    // the extension sent was.
    let priorities = Dictionary(
      grouping: zip(Relays.requests, Relays.priorities),
      by: { sent in
        ((try? JSONSerialization.jsonObject(with: Fixtures.body(of: sent.0))) as? [[String: Any]]
          ?? []).contains { $0["until"] != nil }
      }
    ).mapValues { Set($0.map(\.1)) }
    XCTAssertEqual(priorities[true], [URLSessionTask.lowPriority])
    XCTAssertEqual(priorities[false], [URLSessionTask.defaultPriority])
    XCTAssertEqual(Set(center.messages).count, center.messages.count, "no message shows twice")
  }

  func testAGenericNotificationIsKeptUntilEverythingItWaitsOnHasAnswered() {
    typealias Reason = BuzzGenericNotificationMarker.Reason
    enum Fate: Equatable {
      case replaced, alreadyReplaced, settled, kept
      /// An earlier pass paired it with a message in a community, sent so many
      /// seconds after the notification arrived, that is not on offer now.
      case pairedEarlier(in: String, sent: Int)
    }
    // `unaskable` are communities in the snapshot with no account, stored key or
    // policy; the rest that did not answer still may. `claim` is what the cache says
    // when it is asked about the notification, and `openInApp` when the app was last
    // open and connected to a community, in seconds after the notification arrived.
    let rows:
      [(
        name: String, reason: Reason, waitingOn: [String], configured: Set<String>,
        answered: Set<String>, unaskable: Set<String>, openInApp: [String: Int], claim: Fate,
        expected: Fate
      )] = [
        ("its relay answered with nothing", .relayFailed, ["a"], ["a", "b"], ["a", "b"], [], [:], .settled, .settled),
        ("its relay failed again", .relayFailed, ["a"], ["a", "b"], ["b"], [], [:], .settled, .kept),
        ("its community was removed", .relayFailed, ["a"], ["b"], ["b"], [], [:], .settled, .settled),
        ("its community has lost its key or policies since", .relayFailed, ["a"], ["a", "b"], ["b"], ["a"], [:], .settled, .settled),
        ("no relay was reached", .relayFailed, ["a"], ["b"], [], [], [:], .settled, .kept),
        ("its outcome was never known and one relay failed", .expired, [], ["a", "b"], ["a"], [], [:], .settled, .kept),
        ("its outcome was never known and all answered", .expired, [], ["a", "b"], ["a", "b"], [], [:], .settled, .settled),
        ("its outcome was never known, and the community left has no key or policy", .expired, [], ["a", "b"], ["a"], ["b"], [:], .settled, .settled),
        ("its outcome was never known; one community has no key or policy and another's relay failed", .expired, [], ["a", "b", "c"], ["a"], ["b"], [:], .settled, .kept),
        ("nothing was queried, and one community's key still can't be read", .notQueried, [], ["a", "b"], ["a"], [], [:], .settled, .kept),
        ("nothing was queried, and the community left has no key or policy", .notQueried, [], ["a", "b"], ["a"], ["b"], [:], .settled, .settled),
        ("a community has no key or policy, but no relay was reached", .notQueried, [], ["a", "b"], [], ["b"], [:], .settled, .kept),
        ("every relay had answered, and nothing has turned up", .nothingNew, [], ["a"], ["a"], [], [:], .settled, .settled),
        ("every relay had answered; nothing has turned up and another relay is down", .nothingNew, [], ["a", "b"], ["a"], [], [:], .settled, .settled),
        ("every relay had answered, and no relay was reached", .nothingNew, [], ["a"], [], [], [:], .settled, .kept),
        ("every relay had answered, and a message has turned up since", .nothingNew, [], ["a"], ["a"], [], [:], .replaced, .replaced),
        ("every relay had answered, and a message has turned up while another relay is down", .nothingNew, [], ["a", "b"], ["a"], [], [:], .replaced, .replaced),
        ("every relay had answered, and the cache could not decide", .nothingNew, [], ["a"], ["a"], [], [:], .kept, .kept),
        ("every relay had answered; a message has turned up, but the app has been open since", .nothingNew, [], ["a"], ["a"], [], ["a": 5], .replaced, .settled),
        ("every relay had answered; it was paired with a message whose relay is now down", .nothingNew, [], ["a", "b"], ["a"], [], [:], .pairedEarlier(in: "b", sent: -5), .kept),
        ("every relay had answered; it was paired with a message that is gone", .nothingNew, [], ["a", "b"], ["a", "b"], [], [:], .pairedEarlier(in: "b", sent: -5), .settled),
        ("every relay had answered; it was paired with a message whose community has lost its key or policies", .nothingNew, [], ["a", "b"], ["a"], ["b"], [:], .pairedEarlier(in: "b", sent: -5), .settled),
        ("every relay had answered; its message's relay is down, but the app was open there after the message", .nothingNew, [], ["a", "b"], ["a"], [], ["b": -5], .pairedEarlier(in: "b", sent: -5), .settled),
        ("every relay had answered; its message's relay is down, and the app was last open there before the message", .nothingNew, [], ["a", "b"], ["a"], [], ["b": -6], .pairedEarlier(in: "b", sent: -5), .kept),
        ("one relay answered and the app has been open in the other, but before the message it is paired with there", .relayFailed, ["a", "b"], ["a", "b"], ["a"], [], ["b": 2], .pairedEarlier(in: "b", sent: 5), .kept),
        ("the cache could not decide", .relayFailed, ["a"], ["a"], ["a"], [], [:], .kept, .kept),
        ("it has a message", .relayFailed, ["a"], ["a"], ["a"], [], [:], .replaced, .replaced),
        ("its message is already showing", .relayFailed, ["a"], ["a"], ["a"], [], [:], .alreadyReplaced, .alreadyReplaced),
        ("its relay failed again, but the app has been open there since", .relayFailed, ["a"], ["a", "b"], ["b"], [], ["a": 0], .settled, .settled),
        ("its relay failed again, and the app was last open there before", .relayFailed, ["a"], ["a", "b"], ["b"], [], ["a": -1], .settled, .kept),
        ("the app has been open there since, but no relay was reached", .relayFailed, ["a"], ["a"], [], [], ["a": 5], .settled, .kept),
        ("its outcome was never known; one relay answered and the app was open in the other", .expired, [], ["a", "b"], ["a"], [], ["b": 5], .settled, .settled),
        ("a message is on offer, but the app has been open there since", .relayFailed, ["a"], ["a"], ["a"], [], ["a": 5], .replaced, .settled),
        ("a message is on offer, and the app was last open there before", .relayFailed, ["a"], ["a"], ["a"], [], ["a": -1], .replaced, .replaced),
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
      var unoffered: [BuzzNotificationUnofferedRepair] = []
      if asked, case .pairedEarlier(let community, let sent) = row.claim {
        unoffered = [
          BuzzNotificationUnofferedRepair(
            placeholderIdentifier: "p", communityID: community, createdAt: arrived + sent)
        ]
      }
      let plan = BuzzGenericRepairPlan(
        placeholders: [placeholder],
        claim: BuzzNotificationRepairClaim(
          pairings: paired
            ? [BuzzNotificationRepairPairing(placeholderIdentifier: "p", candidate: 0)] : [],
          undecided: asked && row.claim == .kept ? ["p"] : [], unoffered: unoffered),
        candidateEventIDs: ["event"],
        delivered: row.claim == .alreadyReplaced ? ["p", "buzz.message.event"] : ["p"],
        answered: row.answered,
        unanswered: row.configured.subtracting(row.answered).subtracting(row.unaskable),
        seen: seen)
      let fate: Fate =
        plan.settled == ["p"]
        ? .settled
        : plan.replacements.first.map { $0.isDelivered ? .alreadyReplaced : .replaced } ?? .kept
      XCTAssertEqual(fate, row.expected, row.name)
    }
  }

  func testAKeyTheKeychainCantReadYetIsNotTakenForAMissingOne() {
    let stored = Data(Fixtures.privateKey.utf8)
    let rows: [(name: String, status: OSStatus, data: Data?, expected: BuzzSigningKeyRead)] = [
      ("the key is stored", errSecSuccess, stored, .key(Fixtures.privateKey)),
      ("no key is stored", errSecItemNotFound, nil, .missing),
      ("what is stored is not text", errSecSuccess, Data([0xFF]), .missing),
      ("the keychain is locked after a restart", errSecInteractionNotAllowed, nil, .unavailable),
      ("the keychain fails some other way", errSecNotAvailable, nil, .unavailable),
    ]
    for row in rows {
      XCTAssertEqual(
        BuzzSigningKeyRead.keychain(status: row.status, data: row.data), row.expected, row.name)
    }

    // What the cache is told of a community's store for each read. Only a community
    // that is still signed in can have a key that is merely unreadable.
    let community = PushLeaseCommunity(
      id: "community-a", name: "a", relayUrl: "https://a.example", pubkey: Fixtures.ownPubkey,
      policies: [], notificationSessionID: "test-session")
    let scope = BuzzNotificationCacheScope(community: community)!
    let stores:
      [(name: String, signedIn: Bool, key: BuzzSigningKeyRead, expected: BuzzNotificationCacheStanding)] =
        [
          ("signed in, with its key", true, .key(Fixtures.privateKey), .current),
          ("signed in, and the key can't be read for now", true, .unavailable, .keyUnavailable),
          ("signed in, with no key stored", true, .missing, .revoked),
          ("signed in, with another account's key", true, .key(Fixtures.profilePrivateKey), .revoked),
          ("signed out, and the key can't be read for now", false, .unavailable, .revoked),
          ("signed out, with its key still stored", false, .key(Fixtures.privateKey), .revoked),
        ]
    for row in stores {
      XCTAssertEqual(
        BuzzNotificationEnvironment.standing(
          scope, communities: row.signedIn ? [community] : [], key: row.key),
        row.expected, row.name)
    }
  }
}
