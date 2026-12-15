import Foundation

/// A notification in Notification Center, as much of it as a repair reads.
public struct BuzzDeliveredNotification {
  public let identifier: String
  public let userInfo: [AnyHashable: Any]

  public init(identifier: String, userInfo: [AnyHashable: Any]) {
    self.identifier = identifier
    self.userInfo = userInfo
  }
}

/// A message to post in place of a generic notification.
public struct BuzzGenericRepairReplacement: Equatable {
  /// Derived from the message, so posting it twice shows it once.
  public let identifier: String
  public let resolution: BuzzPushResolution
}

/// The Notification Center calls a repair makes. The service extension and the app
/// both reach the same notifications through `UNUserNotificationCenter`.
public protocol BuzzGenericRepairCenter: AnyObject {
  func deliveredNotifications(completion: @escaping ([BuzzDeliveredNotification]) -> Void)
  /// Adds `replacement` without a sound and without lighting the screen, and
  /// completes with nil once it is in Notification Center. `communicationStyle` asks
  /// for the sender's name and avatar, as a message's first notification has.
  func post(
    _ replacement: BuzzGenericRepairReplacement, communicationStyle: Bool,
    completion: @escaping (Error?) -> Void)
  /// Asks for the notifications to be removed. Returns before they are.
  func removeDelivered(identifiers: [String])
}

/// iOS behaviour the repair depends on that has not been checked on a device. Each
/// item is decided here and read in one place, so a device test changes one line.
public enum BuzzGenericRepairPlatform {
  /// Assumed: a notification service extension may list the app's delivered
  /// notifications and add local ones. Apple's documentation doesn't say. Set to
  /// false and the extension resolves each push as it did before repairs existed.
  public static let serviceExtensionRepairs = true

  /// Not assumed: that replacing a delivered remote notification works by adding one
  /// under its identifier. A replacement is a new notification named after its
  /// message, and the generic one is removed afterwards. Assumed: adding under an
  /// identifier a local notification already has replaces it, as the app's own
  /// notifications rely on, so two runs that post one message show it once.
  public static func replacementIdentifier(eventID: String) -> String {
    "buzz.message.\(eventID)"
  }

  /// Not assumed: that a removal requested just before the extension hands its
  /// content back still happens. A pass reads the delivered list again until the
  /// notifications are gone, up to `maximumRemovalChecks` times. Set
  /// `confirmsRemovals` to false if a device shows the wait is unnecessary.
  static let confirmsRemovals = true
  static let removalCheckInterval: TimeInterval = 0.1
  static let maximumRemovalChecks = 10

  /// Not assumed: that a local notification added by the extension, which has no
  /// communication entitlement of its own, can carry communication styling. When
  /// such an add fails it is tried once more with ordinary styling.
  static let retriesWithOrdinaryStyle = true

  /// Assumed: a notification shows the time it was added and nothing can change
  /// that. With this true, replacements are added one at a time, oldest first, and
  /// all before the push that triggered the repair is handed back, so they keep
  /// their order below it. If a device shows the order doesn't follow the adds, set
  /// it to false and they are added newest first instead.
  static let addsOldestFirst = true
}

/// What one repair pass does to the delivered generic notifications.
struct BuzzGenericRepairPlan: Equatable {
  struct Replacement: Equatable {
    let placeholderIdentifier: String
    /// Index of the message in the candidates the pairing was claimed from.
    let candidate: Int
    let identifier: String
    /// An earlier run added the replacement but its generic notification is still
    /// there, so only the removal is left to do.
    let isDelivered: Bool
  }

  /// Generic notifications that have a message, oldest first.
  var replacements: [Replacement] = []
  /// Generic notifications with nothing left to wait for. They are removed without a
  /// replacement: every message they could stand for has been shown or is gone.
  var settled: [String] = []

  /// The marked generic notifications among `delivered`, oldest first.
  static func placeholders(
    in delivered: [BuzzDeliveredNotification]
  ) -> [BuzzNotificationRepairPlaceholder] {
    delivered.compactMap { notification in
      BuzzGenericNotificationMarker.decodeIfPresent(from: notification.userInfo).map {
        BuzzNotificationRepairPlaceholder(identifier: notification.identifier, marker: $0)
      }
    }.sorted {
      $0.marker.receivedAt == $1.marker.receivedAt
        ? $0.identifier < $1.identifier : $0.marker.receivedAt < $1.marker.receivedAt
    }
  }

  /// The placeholders a pass may find a message for: those that may stand for a
  /// message in a community that answered this time, unless the app has taken over
  /// from them since. `configured` are the communities in the account snapshot.
  static func claimable(
    _ placeholders: [BuzzNotificationRepairPlaceholder], answered: Set<String>,
    configured: Set<String>, seen: BuzzForegroundSeen
  ) -> [BuzzNotificationRepairPlaceholder] {
    placeholders.filter { placeholder in
      answered.contains(where: placeholder.marker.mayStandFor(messageIn:))
        && !seen.covers(placeholder.marker, configured: configured)
    }
  }

  /// The communities that were asked and gave a pass no answer. `own` is what the
  /// push's own query returned and `ranged` what the repair's request did.
  ///
  /// A community that was sent the repair's request has answered when that request
  /// did: only it says what the community holds from the time a generic notification
  /// arrived. A community that was sent none has answered when the push's own query
  /// did. No generic notification may be replaced from it, but one may be waiting
  /// for a pass to reach any relay at all.
  static func failed(own: BuzzPushCandidates, ranged: BuzzPushCandidates) -> Set<String> {
    let sentBoth = Set(ranged.eligibleCommunityIDs)
    return Set(ranged.failedCommunityIDs).union(
      own.failedCommunityIDs.filter { !sentBoth.contains($0) })
  }

  /// Decides each of `placeholders` from what the pass learned.
  ///
  /// - `claim` is the cache's answer for the claimable ones.
  /// - `answered` are the communities whose relay replied to this pass, as
  ///   ``failed(own:ranged:)`` counts it.
  /// - `unanswered` are those that did not and still may: a relay that failed, and a
  ///   community whose key could not be read for now.
  /// - `seen` says when the app was last open and connected to each community.
  ///
  /// A placeholder is settled once no unanswered community it waits on is left,
  /// other than those open in the app since the placeholder arrived, and none
  /// offered it a message. A community in neither set is not waited on: it has been
  /// removed, or has no account, stored key or policy, so no pass can ask it until
  /// the app sets it up again.
  ///
  /// A placeholder an earlier pass paired with a message also waits on that
  /// message's community, whatever its marker waits on, until the community answers
  /// or the app has been open there since the message was sent: the pairing is why no
  /// push will show the message, so removing the placeholder first would lose it.
  ///
  /// A pass that reached no relay learned nothing and changes nothing.
  init(
    placeholders: [BuzzNotificationRepairPlaceholder],
    claim: BuzzNotificationRepairClaim,
    candidateEventIDs: [String],
    delivered: Set<String>,
    answered: Set<String>,
    unanswered: Set<String>,
    seen: BuzzForegroundSeen
  ) {
    guard !answered.isEmpty else { return }
    let paired = Dictionary(
      claim.pairings.map { ($0.placeholderIdentifier, $0.candidate) },
      uniquingKeysWith: { first, _ in first })
    let awaitingItsMessage = Set(
      claim.unoffered.filter {
        unanswered.contains($0.communityID)
          && !seen.hasSeen(messageCreatedAt: $0.createdAt, in: $0.communityID)
      }.map(\.placeholderIdentifier))
    for placeholder in placeholders {
      if let candidate = paired[placeholder.identifier] {
        let identifier = BuzzGenericRepairPlatform.replacementIdentifier(
          eventID: candidateEventIDs[candidate])
        replacements.append(
          Replacement(
            placeholderIdentifier: placeholder.identifier, candidate: candidate,
            identifier: identifier, isDelivered: delivered.contains(identifier)))
      } else if !claim.undecided.contains(placeholder.identifier),
        !awaitingItsMessage.contains(placeholder.identifier),
        unanswered.filter(placeholder.marker.isWaiting(on:)).allSatisfy({
          seen.hasSeen($0, since: placeholder.marker.receivedAt)
        })
      {
        settled.append(placeholder.identifier)
      }
    }
  }
}

/// One pass over the generic "You have a new message." notifications still in
/// Notification Center: it lists them, asks the relays they wait on for the messages
/// they may stand for, pairs each with one, adds that message as a silent
/// notification and then removes the generic one.
///
/// The service extension runs a pass with every push, which also resolves the push's
/// own message. A caller with no push of its own runs the same pass without one.
///
/// A pass reads each relay twice, in two requests. The push's own query asks for the
/// newest messages and nothing else, and the push's message is claimed from its
/// answer alone. The repair's request asks for the time generic notifications
/// arrived, goes only to the communities one may stand for a message in, and its
/// answer is used only to replace them.
///
/// The push's own query is sent as the pass begins, beside the request for the
/// delivered notifications, and waits for nothing. The repair's request is sent once
/// that list is known. It is not assumed that the list always comes back to an
/// extension, or quickly: a pass whose list has not arrived when its push's own
/// content is ready hands that content back and repairs nothing.
///
/// Neither is the push held for the repair's request. A pass repairs only when that
/// request has been answered by the time the push's own content is ready, and from
/// then on it asks no relay for anything: the pairing, the sender and conversation of
/// each replacement, the adds and the removals are all work on this device.
///
/// The repair's request shares nothing with the push's own query but the network.
/// It is set up on a queue of its own, and each community's request is a transfer of
/// its own, at low priority and limited in size, whose answer is checked where that
/// transfer completes. It is still sent while the push's own query is out, not
/// after its answer: sent later, its answer would nearly always come after the
/// push's own content is ready, and the pass would repair nothing.
///
/// A community is sent the repair's request once for each generic notification, not
/// once for each push. Its answer is saved when it arrives, whether or not the pass
/// is still running, and names the generic notifications the request covered. A
/// later pass sends the community nothing while that answer names every delivered
/// generic notification that may be replaced from it, and repairs from what was
/// saved, once the community has answered the pass's own query. The saved answer
/// goes when no delivered generic notification may be replaced from its community.
public final class BuzzGenericNotificationRepair: @unchecked Sendable {
  /// What a pass changed in Notification Center.
  public struct Report: Equatable, Sendable {
    /// Identifiers of the replacements it added.
    public var posted: [String] = []
    /// Identifiers of the generic notifications it asked to have removed.
    public var removed: [String] = []
  }

  /// Runs an action after a delay. Injected so tests don't wait on a clock.
  public typealias Schedule = (TimeInterval, @escaping () -> Void) -> Void

  /// The most replacements one pass adds. Later passes add the rest.
  public static let maximumReplacements = 5
  /// How long a pass may spend repairing once its push's own content is ready. The
  /// repair is work on this device, so this is a limit for storage or Notification
  /// Center stalling, not time a pass is expected to use.
  public static let defaultBudget: TimeInterval = 2
  /// Runs delayed actions by the clock.
  public static let wallClock: Schedule = { delay, action in
    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay, execute: action)
  }

  private let resolver: BuzzPushNotificationResolver
  private let cache: BuzzNotificationCache?
  private let center: BuzzGenericRepairCenter?
  private let deliverIfAllowed: (() -> Void) -> Bool
  private let foregroundSeen: () -> BuzzForegroundSeen
  private let budget: TimeInterval
  private let schedule: Schedule
  /// Everything the pass does runs here, one step at a time, except the cache's
  /// claim and the set-up of the repair's request. Not private, so a test can wait
  /// for what was still queued when the pass ended.
  let queue = DispatchQueue(label: "buzz.notification.repair")
  /// Where the pass waits for the cache's lock and records its pairings. Another run
  /// of the extension can hold that lock, and a wait for it on `queue` would keep
  /// the budget from ending the pass. Not private, for the same reason as `queue`.
  let claimQueue = DispatchQueue(label: "buzz.notification.repair.claim")
  /// Where the repair's request is set up: a key read and a signature for each
  /// community it goes to. That is work for the generic notifications, not for the
  /// push, so it is kept off `queue` and given a lower priority. Not private, for
  /// the same reason as `queue`.
  let repairQueue = DispatchQueue(label: "buzz.notification.repair.request", qos: .utility)
  private let stopLock = NSLock()
  private var stopped = false
  // Read and written on `queue` only.
  private var completion: ((Report) -> Void)?
  private var report = Report()
  /// What a pass repairs from.
  struct RepairAnswer {
    /// What the repair's request returned, from the communities that were sent it.
    let fetched: BuzzPushCandidates
    /// What earlier passes saved for the communities that were not, by community,
    /// newest first: the messages each would still be offered.
    let saved: [String: [VerifiedNostrEvent]]
  }

  /// What the repair's request returned and what was saved, once both are known.
  /// The pass repairs from it only if it is here when the push's own content is
  /// ready. Read and written on `queue` only. Not private, so a test can tell which
  /// of the pass's two answers came first.
  private(set) var repairAnswer: RepairAnswer?
  /// The communities a delivered generic notification may be replaced from, each
  /// with those notifications, as the pass found them: the ones it may ask, and
  /// the ones whose key can't be read for now. Nil until the delivered list has
  /// arrived. Read and written on `repairQueue` only.
  private var needs: [Need]?

  private typealias Need = (
    community: PushLeaseCommunity, scope: BuzzNotificationCacheScope,
    placeholders: [BuzzNotificationRepairPlaceholder]
  )

  /// - Parameters:
  ///   - cache: Records the pairings. Without one nothing is repaired.
  ///   - center: Where replacements go. Without one nothing is repaired.
  ///   - deliverIfAllowed: The age-restriction gate every add passes through. It
  ///     runs its closure synchronously and returns true, or returns false.
  ///   - foregroundSeen: When the app was last open and connected to each
  ///     community. A message that was there to read then is not added, and a
  ///     generic notification the app has taken over from is removed.
  ///   - budget: How long repairing may take once the push's own content is ready.
  public init(
    resolver: BuzzPushNotificationResolver,
    cache: BuzzNotificationCache?,
    center: BuzzGenericRepairCenter?,
    deliverIfAllowed: @escaping (() -> Void) -> Bool,
    foregroundSeen: @escaping () -> BuzzForegroundSeen = { .never },
    budget: TimeInterval = BuzzGenericNotificationRepair.defaultBudget,
    schedule: @escaping Schedule = BuzzGenericNotificationRepair.wallClock
  ) {
    self.resolver = resolver
    self.cache = cache
    self.center = center
    self.deliverIfAllowed = deliverIfAllowed
    self.foregroundSeen = foregroundSeen
    self.budget = budget
    self.schedule = schedule
  }

  /// Runs the pass. With `ownPush`, the newest message not yet shown is claimed for
  /// the caller's push first and reported through it as soon as it is ready, before
  /// any repair and whether or not the delivered list or the repair's request has
  /// been answered; pass nil when there is no push to resolve. The newest messages
  /// are asked for at once either way, since their answer also says which relays a
  /// repair reached.
  ///
  /// `completion` runs once: when the repair is done and its removals have taken
  /// effect, when the delivered list or the repair's request has not been answered
  /// by the time the push's own content is ready, or when the budget runs out. Both
  /// closures run on a private queue.
  public func run(
    ownPush: ((BuzzPushResolveOutcome) -> Void)?,
    completion: @escaping (Report) -> Void
  ) {
    queue.async { [self] in
      self.completion = completion
      let eligible = resolver.eligibleCommunities()
      // Set on `queue`, as `repairAnswer` is, which is set after it.
      var listed:
        (delivered: [BuzzDeliveredNotification], placeholders: [BuzzNotificationRepairPlaceholder])?
      // The list is only asked for here. The push's own query, below, is sent
      // without its answer, and only the repair's request waits for it.
      listDelivered { [self] delivered in
        // A list that arrives after the pass ended is too late to repair from.
        guard isActive else { return }
        let placeholders = BuzzGenericRepairPlan.placeholders(in: delivered)
        guard ownPush != nil || !placeholders.isEmpty else {
          finish()
          return
        }
        listed = (delivered, placeholders)
        // Set up away from `queue`: each file read, key read and signature made here
        // would come before the push's own content, which is handed back on `queue`.
        repairQueue.async { [self] in
          let saved = savedAnswers(for: placeholders, from: eligible)
          resolver.fetchRepairCandidates(
            covering: placeholders, from: eligible, except: Set(saved.keys)
          ) { [self] fetched in
            // Saved whether or not the pass is still running, so that an answer too
            // late for this pass is there for the next and is not asked for again.
            // Queued before the pass is given the answer, and so before the pass can
            // end with it and look at what it left saved.
            repairQueue.async { [self] in save(fetched) }
            // Kept for the moment the push's own content is ready. An answer that
            // arrives after that is not used by this pass.
            queue.async { [self] in repairAnswer = RepairAnswer(fetched: fetched, saved: saved) }
          }
        }
      }
      // Without a center the list is known at once, and with no push and nothing to
      // repair the pass has ended already.
      guard self.completion != nil else { return }
      resolver.fetchCandidates(from: eligible) { [self] own in
        let ownContentReady: (BuzzPushResolveOutcome?, BuzzPushCandidate?) -> Void = {
          [self] outcome, claimed in
          queue.async { [self] in
            if let outcome { ownPush?(outcome) }
            // From here the push is held, so the pass goes on only with what it
            // already has. Without the delivered list or the repair's answer there
            // is nothing to repair from: the pass ends, and a later one repairs.
            guard cache != nil, let listed, !listed.placeholders.isEmpty,
              let ranged = repairAnswer, isActive
            else {
              finish()
              return
            }
            // The budget runs from here and ends the pass on `queue`, whatever the
            // pass is still waiting for: the cache's lock, or Notification Center.
            schedule(budget) { [self] in queue.async { [self] in finish() } }
            repair(
              listed.placeholders, delivered: listed.delivered, own: own, ranged: ranged,
              claimed: claimed)
          }
        }
        guard ownPush != nil else {
          ownContentReady(nil, nil)
          return
        }
        resolver.claimNewest(from: own, completion: ownContentReady)
      }
    }
  }

  /// Stops the pass: nothing more is added or removed and `completion` is not
  /// called. A pairing already recorded, or one the cache records after this, is
  /// finished by the next pass its message is offered to.
  public func cancel() {
    stopLock.lock()
    stopped = true
    stopLock.unlock()
  }

  private var isActive: Bool {
    stopLock.lock()
    defer { stopLock.unlock() }
    return !stopped && completion != nil
  }

  private func finish() {
    guard let completion else { return }
    let active = isActive
    self.completion = nil
    let removed = Set(report.removed)
    // What the pass removed may have been the last a saved answer was kept for.
    if !removed.isEmpty { repairQueue.async { [self] in forgetAnswers(after: removed) } }
    if active { completion(report) }
  }

  /// Reads what earlier passes saved, on `repairQueue`, and returns the messages of
  /// each community that need not be asked again: one whose saved answer names every
  /// one of `placeholders` that may stand for a message in it. A saved answer that
  /// misses one is left where it is until the answer to this pass's request
  /// replaces it.
  ///
  /// First it deletes what is no longer needed: the saved answer of every community
  /// that none of `placeholders` may stand for a message in, or that the pass may
  /// not ask, having no account, stored key or policy.
  private func savedAnswers(
    for placeholders: [BuzzNotificationRepairPlaceholder],
    from eligible: BuzzPushEligibleCommunities
  ) -> [String: [VerifiedNostrEvent]] {
    guard let cache else { return [:] }
    let askable = eligible.communities.compactMap { need(of: $0, among: placeholders) }
    // A community whose key can't be read for now keeps what it has saved, and is
    // neither read nor asked until the key can be.
    let needs = askable + eligible.deferred.compactMap { need(of: $0, among: placeholders) }
    self.needs = needs
    cache.removeRepairAnswers(keeping: needs.map(\.scope))
    let answers = cache.repairAnswers(for: askable.map(\.scope))
    var saved: [String: [VerifiedNostrEvent]] = [:]
    for need in askable {
      guard let answer = answers[need.community.id],
        Set(need.placeholders.map(\.savedAnswerKey)).isSubset(of: answer.covers)
      else { continue }
      saved[need.community.id] = BuzzPushNotificationResolver.savedMessages(
        answer.events, in: need.community)
    }
    return saved
  }

  /// `community` with the `placeholders` that may stand for a message in it, or nil
  /// when none may.
  private func need(
    of community: PushLeaseCommunity, among placeholders: [BuzzNotificationRepairPlaceholder]
  ) -> Need? {
    let waiting = placeholders.filter { $0.marker.mayStandFor(messageIn: community.id) }
    guard !waiting.isEmpty, let scope = BuzzNotificationCacheScope(community: community) else {
      return nil
    }
    return (community, scope, waiting)
  }

  /// Saves what each community answered the repair's request with, on `repairQueue`,
  /// under the generic notifications that request covered. A community that gave no
  /// answer has nothing saved, and what it had saved stays.
  private func save(_ fetched: BuzzPushCandidates) {
    guard let cache, let needs else { return }
    let asked = Set(fetched.eligibleCommunityIDs).subtracting(fetched.failedCommunityIDs)
    for need in needs where asked.contains(need.community.id) {
      do {
        try cache.saveRepairAnswer(
          fetched.newestFirst.filter { $0.community.id == need.community.id }.map(\.event),
          covering: Set(need.placeholders.map(\.savedAnswerKey)), scope: need.scope)
      } catch {
        // The community is asked again by the next pass.
        NSLog("Repair answer not saved: %@", String(describing: error))
      }
    }
  }

  /// Deletes, on `repairQueue`, the saved answer of each community whose generic
  /// notifications this pass asked to have removed, every one of them. A removal
  /// that does not take effect costs that community one more request.
  private func forgetAnswers(after removed: Set<String>) {
    guard let cache, let needs else { return }
    cache.removeRepairAnswers(
      keeping: needs.filter { need in
        !need.placeholders.allSatisfy { removed.contains($0.identifier) }
      }.map(\.scope))
  }

  /// Asks for the delivered notifications and answers on `queue`, whenever the list
  /// comes back. Nothing here waits for it: if it never comes back the pass repairs
  /// nothing. Without a center or a cache nothing can be repaired, and the answer is
  /// an empty list at once.
  private func listDelivered(completion: @escaping ([BuzzDeliveredNotification]) -> Void) {
    guard let center, cache != nil else {
      completion([])
      return
    }
    center.deliveredNotifications { [queue] delivered in queue.async { completion(delivered) } }
  }

  /// Asks the cache which message each generic notification gets and how each of
  /// those messages is shown, then hands both to `apply`. `own` is what the push's
  /// own query returned, which says here only which communities answered, and
  /// `ranged` what the repair's request returned and what earlier passes saved,
  /// which is where every replacement comes from. `claimed` is the message the pass
  /// claimed for its own push, if any.
  ///
  /// A community with a saved answer was not sent the repair's request, so it has
  /// answered when the push's own query did, and only then are its saved messages
  /// used: a pass that can't reach a relay shows nothing from it.
  ///
  /// The push's content is ready and is held until the pass ends, so nothing here
  /// asks a relay. The budget is already running and ends the pass on `queue`. The
  /// cache is asked on `claimQueue`, where it waits for the cache's lock, so a lock
  /// held past the budget does not hold the pass, or the push's content, with it.
  private func repair(
    _ placeholders: [BuzzNotificationRepairPlaceholder],
    delivered: [BuzzDeliveredNotification],
    own: BuzzPushCandidates,
    ranged: RepairAnswer,
    claimed: BuzzPushCandidate?
  ) {
    guard let cache, isActive else {
      finish()
      return
    }
    let failed = BuzzGenericRepairPlan.failed(own: own, ranged: ranged.fetched)
    let answered = Set(own.eligibleCommunityIDs).subtracting(failed)
    let configured = Set(own.configuredCommunityIDs)
    // The rest of the snapshot has no account, stored key or policy. No pass can ask
    // those, so nothing waits on them.
    let unanswered = failed.union(own.deferredCommunityIDs)
    let seen = foregroundSeen()
    let claimable = BuzzGenericRepairPlan.claimable(
      placeholders, answered: answered, configured: configured, seen: seen)
    // A message that was there to read when the app was last open and connected is
    // left to the app: it is not what a generic notification still stands for.
    // Neither is the push's own message, which the push is about to show. The cache
    // keeps a claimed message from being paired only when it could record the claim.
    // A saved message is shown under the organization assertion its community
    // answered this pass with, as a fetched one is under its own.
    let saved = own.communities.filter { answered.contains($0.id) }.flatMap { community in
      (ranged.saved[community.id] ?? []).map {
        BuzzPushCandidate(
          event: $0, community: community, assertion: own.assertions[community.id])
      }
    }
    // The cache puts them in order itself.
    let candidates = (ranged.fetched.newestFirst + saved).filter {
      $0.event.id != claimed?.event.id
        && !seen.hasSeen(messageCreatedAt: $0.event.createdAt, in: $0.community.id)
    }.compactMap { candidate in
      BuzzNotificationCacheScope(community: candidate.community).map {
        (candidate: candidate, scope: $0)
      }
    }
    // A message with nothing to show can still be what a generic notification stands
    // for. It is paired like any other, so no second notification takes it, and its
    // generic notification stays as it is. Those pairings add nothing, so they don't
    // count towards the pass's limit.
    let showable = candidates.map {
      !BuzzPushNotificationResolver.previewBody($0.candidate.event.content).isEmpty
    }
    let undecided = BuzzNotificationRepairClaim(
      pairings: [], undecided: Set(claimable.map(\.identifier)))
    let plan: (BuzzNotificationRepairClaim) -> BuzzGenericRepairPlan = { claim in
      BuzzGenericRepairPlan(
        placeholders: placeholders, claim: claim,
        candidateEventIDs: candidates.map(\.candidate.event.id),
        delivered: Set(delivered.map(\.identifier)),
        answered: answered, unanswered: unanswered, seen: seen)
    }
    guard !claimable.isEmpty else {
      // Nothing can be paired, so nothing is added and the cache is not asked.
      apply(plan(undecided), additions: [])
      return
    }
    claimQueue.async { [self] in
      var claim = undecided
      do {
        claim = try cache.claimRepairs(
          for: claimable,
          from: candidates.map { (event: $0.candidate.event, scope: $0.scope) },
          scopes: own.communities.compactMap(BuzzNotificationCacheScope.init(community:)),
          // A community whose key can't be read can't have its store read either,
          // so what it has paired is unknown.
          unavailable: Set(own.deferredCommunityIDs),
          limit: Self.maximumReplacements + showable.filter { !$0 }.count)
      } catch {
        // The generic notifications stay; the next pass tries again.
        NSLog("Notification repair unavailable: %@", String(describing: error))
      }
      let plan = plan(claim)
      // The oldest are repaired first whichever way round they are then added.
      let oldestFirst = plan.replacements.filter { !$0.isDelivered && showable[$0.candidate] }
        .prefix(Self.maximumReplacements)
      // The sender and conversation of each come from the cache too, as it holds
      // them. Looking them up on the relay would hold the push for the network.
      let additions = (BuzzGenericRepairPlatform.addsOldestFirst
        ? Array(oldestFirst) : oldestFirst.reversed()
      ).map { replacement -> Addition in
        let candidate = candidates[replacement.candidate].candidate
        return (replacement, candidate, resolver.presentFromCache(candidate))
      }
      queue.async { [self] in apply(plan, additions: additions) }
    }
  }

  /// Carries `plan` out, on `queue`: removes the generic notifications with nothing
  /// left to wait for and adds `additions`, the messages the others were paired
  /// with. Before the first add the delivered list is read again, and the adds then
  /// go one at a time.
  ///
  /// A plan that arrives after the pass ended or was cancelled changes nothing in
  /// Notification Center. Its pairings are on record, so the next pass the messages
  /// are offered to finishes them.
  private func apply(_ plan: BuzzGenericRepairPlan, additions: [Addition]) {
    guard isActive else { return }
    remove(
      plan.settled + plan.replacements.filter(\.isDelivered).map(\.placeholderIdentifier))
    guard !additions.isEmpty else {
      confirmRemovals()
      return
    }
    postStillDelivered(additions)
  }

  private typealias Addition = (
    replacement: BuzzGenericRepairPlan.Replacement, candidate: BuzzPushCandidate,
    resolution: BuzzPushResolution?
  )

  /// Adds the `additions` whose generic notification is still in Notification Center.
  ///
  /// The pass listed the delivered notifications when it began. Since then the
  /// person may have dismissed a generic notification, or the app may have taken it
  /// over, and a message added for it would bring it back. So the list is read once
  /// more here, just before the first add. It is
  /// one read for the whole pass, not one per add, since each is a round trip the
  /// push is held for. A read that is never answered adds nothing: the budget ends
  /// the pass.
  ///
  /// A message that is not added stays paired with its generic notification, so no
  /// push shows it either.
  private func postStillDelivered(_ additions: [Addition]) {
    guard let center, isActive else { return }
    center.deliveredNotifications { [self] delivered in
      queue.async { [self] in
        let showing = Set(delivered.map(\.identifier))
        post(additions.filter { showing.contains($0.replacement.placeholderIdentifier) })
      }
    }
  }

  /// Adds `additions` from `index` on, in order. Each generic notification is removed
  /// only once its replacement is in Notification Center; if the message can no
  /// longer be shown, or the add fails, it stays.
  private func post(_ additions: [Addition], from index: Int = 0) {
    guard isActive else { return }
    guard index < additions.count else {
      confirmRemovals()
      return
    }
    let addition = additions[index]
    guard let resolution = addition.resolution else {
      post(additions, from: index + 1)
      return
    }
    let replacement = BuzzGenericRepairReplacement(
      identifier: addition.replacement.identifier, resolution: resolution)
    add(replacement, for: addition.candidate, communicationStyle: true) { [self] added in
      guard isActive else { return }
      if added {
        report.posted.append(replacement.identifier)
        remove([addition.replacement.placeholderIdentifier])
      }
      post(additions, from: index + 1)
    }
  }

  /// Completes on `queue` with whether the replacement is in Notification Center.
  ///
  /// Every add is checked here, the retry with ordinary styling included, because
  /// iOS takes time to refuse the first: the pass must not have ended, and the
  /// message's account and organization session must still stand. Those are the
  /// checks the push's own content passes before it is handed back.
  private func add(
    _ replacement: BuzzGenericRepairReplacement, for candidate: BuzzPushCandidate,
    communicationStyle: Bool, completion: @escaping (Bool) -> Void
  ) {
    guard let center, isActive, resolver.isStillAuthorized(candidate) else {
      completion(false)
      return
    }
    let allowed = deliverIfAllowed {
      center.post(replacement, communicationStyle: communicationStyle) { [self] error in
        queue.async { [self] in
          guard let error else {
            completion(true)
            return
          }
          NSLog("Notification repair not posted: %@", String(describing: error))
          guard communicationStyle, BuzzGenericRepairPlatform.retriesWithOrdinaryStyle else {
            completion(false)
            return
          }
          add(replacement, for: candidate, communicationStyle: false, completion: completion)
        }
      }
    }
    if !allowed { completion(false) }
  }

  private func remove(_ identifiers: [String]) {
    guard let center, !identifiers.isEmpty else { return }
    center.removeDelivered(identifiers: identifiers)
    report.removed += identifiers
  }

  /// Finishes once the removals asked for no longer show in the delivered list.
  private func confirmRemovals(check: Int = 0) {
    guard let center, BuzzGenericRepairPlatform.confirmsRemovals, !report.removed.isEmpty,
      check < BuzzGenericRepairPlatform.maximumRemovalChecks, isActive
    else {
      finish()
      return
    }
    center.deliveredNotifications { [self] delivered in
      queue.async { [self] in
        guard !Set(delivered.map(\.identifier)).isDisjoint(with: report.removed) else {
          finish()
          return
        }
        schedule(BuzzGenericRepairPlatform.removalCheckInterval) { [self] in
          queue.async { [self] in confirmRemovals(check: check + 1) }
        }
      }
    }
  }
}

#if os(iOS)
  import UserNotifications

  /// Repairs through the process's own `UNUserNotificationCenter`.
  public final class BuzzUserNotificationRepairCenter: BuzzGenericRepairCenter {
    private let center: UNUserNotificationCenter
    private let presenter: BuzzCommunicationNotificationPresenter
    private let selectedCommunityID: () -> String?

    /// `selectedCommunityID` names the community whose notifications offer Reply.
    public init(
      center: UNUserNotificationCenter = .current(),
      presenter: BuzzCommunicationNotificationPresenter = BuzzCommunicationNotificationPresenter(),
      selectedCommunityID: @escaping () -> String?
    ) {
      self.center = center
      self.presenter = presenter
      self.selectedCommunityID = selectedCommunityID
    }

    public func deliveredNotifications(
      completion: @escaping ([BuzzDeliveredNotification]) -> Void
    ) {
      center.getDeliveredNotifications { delivered in
        completion(
          delivered.map {
            BuzzDeliveredNotification(
              identifier: $0.request.identifier, userInfo: $0.request.content.userInfo)
          })
      }
    }

    public func post(
      _ replacement: BuzzGenericRepairReplacement, communicationStyle: Bool,
      completion: @escaping (Error?) -> Void
    ) {
      let ordinary = UNMutableNotificationContent()
      replacement.resolution.apply(to: ordinary, selectedCommunityID: selectedCommunityID())
      // The generic notification already alerted for this message.
      ordinary.sound = nil
      ordinary.interruptionLevel = .passive
      let content =
        communicationStyle
        ? presenter.present(ordinaryContent: ordinary, resolution: replacement.resolution)
        : ordinary
      center.add(
        UNNotificationRequest(identifier: replacement.identifier, content: content, trigger: nil),
        withCompletionHandler: completion)
    }

    public func removeDelivered(identifiers: [String]) {
      center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }
  }
#endif
