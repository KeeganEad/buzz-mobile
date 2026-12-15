import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// Content resolved from unread Buzz events for a mutable push notification.
public struct BuzzPushResolution: Decodable, Equatable, Sendable {
  /// Local sign-in that authorized this result; checked again before delivery.
  public let notificationScope: BuzzNotificationCacheScope?
  public let title: String
  public let body: String
  public let subtitle: String?
  public let threadIdentifier: String?
  public let navigationTarget: BuzzPushNavigationTarget?
  public let senderPubkey: String?
  public let senderAvatarPNG: Data?
  public let conversationIdentifier: String?
  public let conversationDisplayName: String?
  /// Exact verified recipient count for Communication Notifications specialization.
  public let conversationRecipientCount: Int?
  /// Present only when the notification shows a channel or DM message the user can reply to.
  public let replyContext: BuzzNotificationReplyContext?

  public init(
    title: String,
    body: String,
    subtitle: String?,
    threadIdentifier: String?,
    navigationTarget: BuzzPushNavigationTarget? = nil,
    senderPubkey: String? = nil,
    senderAvatarPNG: Data? = nil,
    conversationIdentifier: String? = nil,
    conversationDisplayName: String? = nil,
    conversationRecipientCount: Int? = nil,
    replyContext: BuzzNotificationReplyContext? = nil,
    notificationScope: BuzzNotificationCacheScope? = nil
  ) {
    self.notificationScope = notificationScope
    self.title = title
    self.body = body
    self.subtitle = subtitle
    self.threadIdentifier = threadIdentifier
    self.navigationTarget = navigationTarget
    self.senderPubkey = senderPubkey
    self.senderAvatarPNG = senderAvatarPNG
    self.conversationIdentifier = conversationIdentifier
    self.conversationDisplayName = conversationDisplayName
    self.conversationRecipientCount = conversationRecipientCount
    self.replyContext = replyContext
  }
}

/// What one resolve pass learned: the content for its push, if any, and which communities
/// could not be asked. Without a resolution, this tells "a relay could not be reached"
/// apart from "every relay answered and had nothing new".
public struct BuzzPushResolveOutcome: Equatable, Sendable {
  public let resolution: BuzzPushResolution?
  /// Communities with an account, key and policy, which are the ones this pass queried,
  /// in snapshot order.
  public let eligibleCommunityIDs: [String]
  /// Eligible communities that gave no usable answer: the request failed, the relay
  /// refused it or sent something unreadable, the account changed meanwhile, or the
  /// key could not be read by the time a message it offered came to be claimed. The
  /// rest answered, possibly with no messages.
  public let failedCommunityIDs: [String]
  /// Communities that were not queried only because their signing key could not be
  /// read for now, while at least one other community was queried. They have an
  /// account and a policy, and gave no answer either. Empty when nothing was queried.
  public let deferredCommunityIDs: [String]
  /// Whether a message was claimed for this push. True without a resolution means the
  /// message could not be shown, and no later push will offer it again.
  public let claimedMessage: Bool

  public init(
    resolution: BuzzPushResolution?,
    eligibleCommunityIDs: [String] = [],
    failedCommunityIDs: [String] = [],
    deferredCommunityIDs: [String] = [],
    claimedMessage: Bool = false
  ) {
    self.resolution = resolution
    self.eligibleCommunityIDs = eligibleCommunityIDs
    self.failedCommunityIDs = failedCommunityIDs
    self.deferredCommunityIDs = deferredCommunityIDs
    self.claimedMessage = claimedMessage
  }
}

/// A message a community offered for a notification, with what presenting it needs.
struct BuzzPushCandidate {
  let event: VerifiedNostrEvent
  let community: PushLeaseCommunity
  /// The organization assertion the message was fetched with, if any.
  let assertion: BuzzRelayAssertion?
}

/// The communities one pass may ask, worked out once so that both of its requests go
/// to the same ones.
struct BuzzPushEligibleCommunities {
  /// Communities with an account, a readable key and a policy, in snapshot order.
  let communities: [PushLeaseCommunity]
  /// Every community in the snapshot, eligible or not.
  let configuredCommunityIDs: [String]
  /// Communities that are left out only because their key could not be read for
  /// now. They have an account and a policy, so they are asked once it can be. A
  /// community without an account, a stored key or a policy is in neither list.
  let deferred: [PushLeaseCommunity]

  var deferredCommunityIDs: [String] { deferred.map(\.id) }
}

/// What the communities offered in answer to one request each, before any message is
/// claimed. A pass makes two: the push's own query, for each community's newest
/// messages, and the repair's, for the time generic notifications arrived.
struct BuzzPushCandidates {
  /// The communities that were sent the request, in snapshot order. The push's own
  /// query goes to every eligible community, the repair's only to some.
  let communities: [PushLeaseCommunity]
  /// Every community in the snapshot, queried or not.
  let configuredCommunityIDs: [String]
  /// Communities that were sent the request and gave no usable answer.
  let failedCommunityIDs: [String]
  /// As in ``BuzzPushEligibleCommunities``.
  let deferredCommunityIDs: [String]
  let newestFirst: [BuzzPushCandidate]
  /// The organization assertion each community's request was answered with, for
  /// those that needed one. A message saved from an earlier answer is shown under
  /// the assertion of this pass's own query, so it too stops being shown when the
  /// organization session changes.
  var assertions: [String: BuzzRelayAssertion] = [:]

  var eligibleCommunityIDs: [String] { communities.map(\.id) }
}

/// Resolves the content used to mutate a generic Buzz push notification.
public protocol BuzzPushNotificationResolving {
  func resolve(completion: @escaping (BuzzPushResolution?) -> Void)
  /// Like `resolve`, and also reports which communities were queried, which failed and
  /// which could not be queried because their key could not be read.
  func resolveOutcome(completion: @escaping (BuzzPushResolveOutcome) -> Void)
  /// Cancels any retry in flight and prevents new ones. Call when the notification is delivered.
  func cancel()
  /// Whether the organization session behind the resolved message, if any, still holds.
  func isStillAuthorized() -> Bool
}

/// Reads configured Buzz communities and resolves their newest message not yet shown.
public final class BuzzPushNotificationResolver: BuzzPushNotificationResolving {
  // Each independent refresh has a hard transfer limit, allowing bounded
  // content plus JSON escaping, tags, and envelopes.
  // Each record still passes the cache's separate content and signature checks.
  static let maximumPresentationResponseBytes = 2 * 1_024 * 1_024
  /// The most one community's answer to the repair's request may hold. The relay is
  /// asked for 50 messages per policy, but how much it sends is the relay's choice,
  /// and the answer is held in memory beside the push it arrives with. A larger one
  /// is dropped unread and counts as no answer.
  static let maximumRepairResponseBytes = 1_024 * 1_024
  /// How long the repair's request may go without a byte, as for the push's own query.
  static let repairRequestTimeout: TimeInterval = 8

  private let session: URLSession
  private let makeRetrySession: () -> URLSession
  // Recursive because a retry that fails synchronously completes while the lock is held,
  // and that completion may finish the notification and call cancel().
  private let retryLock = NSRecursiveLock()
  private var isCancelled = false
  private var retrySessions: [URLSession] = []
  private let loadCommunitiesData: () -> Data?
  private let readPrivateKey: (String) -> BuzzSigningKeyRead
  private let assertionLock = NSLock()
  private var resolvedAssertion: BuzzRelayAssertion?
  private let now: () -> Date
  private let notificationCache: BuzzNotificationCache?
  private let avatarLoader: BuzzNotificationAvatarLoader?
  private let assertionIssuer: BuzzRelayAssertionIssuer?

  /// Creates a resolver around the notification extension's App Group and Keychain I/O.
  /// `readPrivateKey` says why a community has no key to use, so a repair can tell a
  /// community that will never answer from one that can't be asked yet.
  public init(
    session: URLSession,
    loadCommunitiesData: @escaping () -> Data?,
    readPrivateKey: @escaping (String) -> BuzzSigningKeyRead,
    notificationCache: BuzzNotificationCache? = nil,
    avatarLoader: BuzzNotificationAvatarLoader? = nil,
    assertionIssuer: BuzzRelayAssertionIssuer? = nil,
    now: @escaping () -> Date = Date.init,
    makeRetrySession: (() -> URLSession)? = nil
  ) {
    self.makeRetrySession = makeRetrySession ?? { URLSession(configuration: session.configuration) }
    self.notificationCache = notificationCache
    self.avatarLoader = avatarLoader
    self.assertionIssuer = assertionIssuer
    self.session = session
    self.loadCommunitiesData = loadCommunitiesData
    self.readPrivateKey = readPrivateKey
    self.now = now
  }

  /// A resolver over a key store that can only say whether a key is there. A key it
  /// does not return is taken to be missing.
  public convenience init(
    session: URLSession,
    loadCommunitiesData: @escaping () -> Data?,
    loadPrivateKey: @escaping (String) -> String?,
    notificationCache: BuzzNotificationCache? = nil,
    avatarLoader: BuzzNotificationAvatarLoader? = nil,
    assertionIssuer: BuzzRelayAssertionIssuer? = nil,
    now: @escaping () -> Date = Date.init,
    makeRetrySession: (() -> URLSession)? = nil
  ) {
    self.init(
      session: session, loadCommunitiesData: loadCommunitiesData,
      readPrivateKey: { loadPrivateKey($0).map(BuzzSigningKeyRead.key) ?? .missing },
      notificationCache: notificationCache, avatarLoader: avatarLoader,
      assertionIssuer: assertionIssuer, now: now, makeRetrySession: makeRetrySession)
  }

  public func resolve(completion: @escaping (BuzzPushResolution?) -> Void) {
    resolveOutcome { completion($0.resolution) }
  }

  public func resolveOutcome(completion: @escaping (BuzzPushResolveOutcome) -> Void) {
    fetchCandidates(from: eligibleCommunities()) {
      self.claimNewest(from: $0) { outcome, _ in completion(outcome) }
    }
  }

  /// How many of its newest messages each policy is asked for, for the push itself.
  static let newestQueryLimit = 10
  /// How many each policy is asked for from the time generic notifications arrived.
  /// A message is pushed as it is created, so the newest in that range are the
  /// likeliest to be the ones the notifications stand for.
  static let repairQueryLimit = 50

  /// The communities with an account, key and policy, which are the ones a pass may
  /// ask. The snapshot and each key are read once here, so a community is never both
  /// asked and deferred, and both of a pass's requests go to the same communities.
  func eligibleCommunities() -> BuzzPushEligibleCommunities {
    let configured = loadCommunities()
    var communities: [PushLeaseCommunity] = []
    var deferred: [PushLeaseCommunity] = []
    for community in configured
    where community.pubkey?.isEmpty == false && !community.policies.isEmpty {
      guard let scope = BuzzNotificationCacheScope(community: community) else { continue }
      switch readPrivateKey(community.id) {
      case .key(let key):
        if scope.matchesAccountKey(key) { communities.append(community) }
      case .unavailable: deferred.append(community)
      case .missing: break
      }
    }
    return BuzzPushEligibleCommunities(
      communities: communities, configuredCommunityIDs: configured.map(\.id), deferred: deferred)
  }

  /// The push's own query: asks every eligible community for its newest messages,
  /// without claiming any. It asks for nothing a repair needs, so a push is resolved
  /// from the same request whether or not a generic notification is showing.
  func fetchCandidates(
    from eligible: BuzzPushEligibleCommunities,
    completion: @escaping (BuzzPushCandidates) -> Void
  ) {
    fetch(from: eligible.communities, of: eligible, by: .pushOwn, completion: completion) {
      community in
      community.policies.map { $0.filter.queryFilter(since: nil, limit: Self.newestQueryLimit) }
    }
  }

  /// The repair's request: asks each eligible community that one of `placeholders`
  /// may stand for a message in for the messages created around the time those
  /// notifications arrived, which its newest few may no longer include. A community
  /// none of them may stand for is sent nothing, and neither is one of `saved`,
  /// the communities whose saved answer already covers those notifications. With no
  /// community left to ask this completes at once. What comes back is for a repair
  /// only, never for a push.
  ///
  /// It shares nothing with the push's own query. Each community's request is a
  /// transfer of its own, at low priority and limited to
  /// ``maximumRepairResponseBytes``, and its answer is decoded and checked where that
  /// transfer completes, not on the resolver's session. Each key is read and each
  /// request signed on the caller's thread, so a caller that must not wait for that
  /// calls this from a queue it can spare. A transfer that fails is not tried again,
  /// and ``cancel()`` does not stop one.
  func fetchRepairCandidates(
    covering placeholders: [BuzzNotificationRepairPlaceholder],
    from eligible: BuzzPushEligibleCommunities,
    except saved: Set<String> = [],
    completion: @escaping (BuzzPushCandidates) -> Void
  ) {
    var windows: [String: ClosedRange<Int>] = [:]
    for community in eligible.communities where !saved.contains(community.id) {
      windows[community.id] = Self.repairQueryWindow(for: community.id, placeholders: placeholders)
    }
    fetch(
      from: eligible.communities.filter { windows[$0.id] != nil }, of: eligible, by: .repair,
      completion: completion
    ) { community in
      guard let window = windows[community.id] else { return [] }
      return community.policies.map {
        $0.filter.queryFilter(
          since: window.lowerBound, until: window.upperBound, limit: Self.repairQueryLimit)
      }
    }
  }

  /// Sends each of `communities` one `/query` with the filters `filters` gives for it.
  private func fetch(
    from communities: [PushLeaseCommunity], of eligible: BuzzPushEligibleCommunities,
    by transfer: QueryTransfer,
    completion: @escaping (BuzzPushCandidates) -> Void,
    filters: (PushLeaseCommunity) -> [[String: Any]]
  ) {
    guard !communities.isEmpty else {
      completion(
        BuzzPushCandidates(
          communities: [], configuredCommunityIDs: eligible.configuredCommunityIDs,
          failedCommunityIDs: [], deferredCommunityIDs: eligible.deferredCommunityIDs,
          newestFirst: []))
      return
    }
    let group = DispatchGroup()
    let lock = NSLock()
    var candidates: [BuzzPushCandidate] = []
    var failedIDs: Set<String> = []
    var assertions: [String: BuzzRelayAssertion] = [:]
    for community in communities {
      group.enter()
      query(community, filters: filters(community), by: transfer) { answer, assertion in
        lock.lock()
        switch answer {
        case .answered(let messages):
          candidates += messages.map {
            BuzzPushCandidate(event: $0, community: community, assertion: assertion)
          }
          assertions[community.id] = assertion
        case .failed:
          failedIDs.insert(community.id)
        }
        lock.unlock()
        group.leave()
      }
    }
    group.notify(queue: .global(qos: .userInitiated)) {
      completion(
        BuzzPushCandidates(
          communities: communities, configuredCommunityIDs: eligible.configuredCommunityIDs,
          failedCommunityIDs: communities.map(\.id).filter(failedIDs.contains),
          deferredCommunityIDs: eligible.deferredCommunityIDs,
          newestFirst: candidates.sorted {
            $0.event.createdAt == $1.event.createdAt
              ? $0.event.id < $1.event.id : $0.event.createdAt > $1.event.createdAt
          }, assertions: assertions))
    }
  }

  /// The messages of a saved answer that `community` would still be offered, newest
  /// first: those that match one of its policies as they stand now. Their ids and
  /// signatures were checked before they were saved and are not checked again.
  static func savedMessages(
    _ events: [VerifiedNostrEvent], in community: PushLeaseCommunity
  ) -> [VerifiedNostrEvent] {
    messages(
      events: events.filter { event in
        community.policies.contains { PushLeaseMatcher.matches(event: event, policy: $0) }
      }, community: community)
  }

  /// The `created_at` range that covers every one of `placeholders` that may stand
  /// for a message in `communityID`, or nil when none may.
  static func repairQueryWindow(
    for communityID: String, placeholders: [BuzzNotificationRepairPlaceholder]
  ) -> ClosedRange<Int>? {
    let windows = placeholders.filter { $0.marker.mayStandFor(messageIn: communityID) }
      .compactMap { BuzzNotificationCache.repairWindow(receivedAt: $0.marker.receivedAt) }
    guard let lower = windows.map(\.lowerBound).min(), let upper = windows.map(\.upperBound).max()
    else { return nil }
    return max(lower, 0)...max(upper, 0)
  }

  /// Claims the newest of `fetched` not yet shown, for a push, and resolves how to
  /// present it. `fetched` is what the push's own query returned: a message only the
  /// repair's request returned is never a push's own.
  ///
  /// `completion` also gets the message that was claimed, if one was, whether or not
  /// it could be presented. The cache may not have recorded the claim, since storage
  /// that can't be written must not hide a message, so a repair in the same pass
  /// can't rely on the record to keep that message from a generic notification.
  func claimNewest(
    from fetched: BuzzPushCandidates,
    completion: @escaping (BuzzPushResolveOutcome, BuzzPushCandidate?) -> Void
  ) {
    guard !fetched.communities.isEmpty else {
      // Nothing was queried, so the outcome names no community: the notification
      // stands for all of them, and a repair works out which may still answer.
      completion(BuzzPushResolveOutcome(resolution: nil), nil)
      return
    }
    let eligible = fetched.eligibleCommunityIDs
    let deferred = fetched.deferredCommunityIDs
    let claim = firstUnpresented(fetched.newestFirst, communities: fetched.communities)
    // A community whose key stopped being readable after it answered offered
    // messages that could not be claimed. Its answer was of no use, like a failed
    // relay's, and the message may still be there.
    let failed = eligible.filter {
      fetched.failedCommunityIDs.contains($0) || claim.keyUnavailable.contains($0)
    }
    guard let newest = claim.claimed else {
      completion(
        BuzzPushResolveOutcome(
          resolution: nil, eligibleCommunityIDs: eligible, failedCommunityIDs: failed,
          deferredCommunityIDs: deferred), nil)
      return
    }
    assertionLock.lock()
    resolvedAssertion = newest.assertion
    assertionLock.unlock()
    present(newest) { resolution in
      completion(
        BuzzPushResolveOutcome(
          resolution: resolution, eligibleCommunityIDs: eligible, failedCommunityIDs: failed,
          deferredCommunityIDs: deferred, claimedMessage: true), newest)
    }
  }

  /// Whether `candidate` may still be shown: its community is signed in to the account
  /// it was fetched for, and the organization session behind it, if any, still holds.
  func isStillAuthorized(_ candidate: BuzzPushCandidate) -> Bool {
    matchingPrivateKey(for: candidate.community) != nil && isCurrent(candidate.assertion)
  }

  /// The push doesn't say which event it is for, so take the newest message not yet
  /// shown, in any community. Without extension storage, fall back to the newest message.
  /// The claim is made before presentation: if presenting then fails or expires, that
  /// push shows the generic text and the message isn't offered again, which is better
  /// than repeating a message in later notifications.
  ///
  /// `keyUnavailable` names the communities whose messages were passed over because
  /// their key could not be read when the cache came to them.
  private func firstUnpresented(
    _ newestFirst: [BuzzPushCandidate], communities: [PushLeaseCommunity]
  ) -> (claimed: BuzzPushCandidate?, keyUnavailable: Set<String>) {
    guard let notificationCache else { return (newestFirst.first, []) }
    let candidates = newestFirst.compactMap { candidate in
      BuzzNotificationCacheScope(community: candidate.community).map {
        (candidate: candidate, scope: $0)
      }
    }
    var keyUnavailable: Set<String> = []
    do {
      // Every community's history bounds the others, even one whose query failed, so a
      // community with nothing shown yet can't surface its old messages.
      let index = try notificationCache.claimFirstUnpresented(
        candidates.map { (event: $0.candidate.event, scope: $0.scope) },
        scopes: communities.compactMap(BuzzNotificationCacheScope.init(community:)),
        keyUnavailable: { keyUnavailable.insert($0.communityID) })
      return (index.map { candidates[$0].candidate }, keyUnavailable)
    } catch {
      // Unusable storage must not hide new messages; it can only fail to dedupe them.
      NSLog("Notification dedupe unavailable: %@", String(describing: error))
      return (candidates.first?.candidate, [])
    }
  }

  private func matchingPrivateKey(for community: PushLeaseCommunity) -> String? {
    guard let scope = BuzzNotificationCacheScope(community: community),
      loadCommunities().contains(where: { BuzzNotificationCacheScope(community: $0) == scope })
    else { return nil }
    return accountPrivateKey(for: community)
  }

  // Initial requests share the snapshot loaded by resolve. Asynchronous results
  // use matchingPrivateKey to check that the account and session are still current.
  private func accountPrivateKey(for community: PushLeaseCommunity) -> String? {
    guard let scope = BuzzNotificationCacheScope(community: community),
      let key = readPrivateKey(community.id).key, scope.matchesAccountKey(key)
    else { return nil }
    return key
  }

  /// A community's reply to its message query. `answered` may carry no messages; `failed`
  /// means nothing was learned about what the community holds.
  private enum QueryAnswer {
    case answered([VerifiedNostrEvent])
    case failed
  }

  /// How a `/query` for messages is carried.
  private enum QueryTransfer {
    /// The push's own query: the resolver's session, with one retry of a timeout or
    /// lost connection, and the whole answer buffered.
    case pushOwn
    /// The repair's request: a ``BuzzNotificationDownload`` of its own, limited in
    /// size, low in priority and not retried.
    case repair
  }

  private func query(
    _ community: PushLeaseCommunity,
    filters: [[String: Any]],
    by transfer: QueryTransfer,
    completion: @escaping (QueryAnswer, BuzzRelayAssertion?) -> Void
  ) {
    guard let privateKey = accountPrivateKey(for: community), community.pubkey?.isEmpty == false else {
      completion(.failed, nil)
      return
    }
    guard
      !community.policies.isEmpty, !filters.isEmpty,
      let relayURL = community.relayURL,
      let url = URL(string: "/query", relativeTo: relayURL),
      let body = try? JSONSerialization.data(withJSONObject: filters)
    else {
      completion(.failed, nil)
      return
    }
    switch transfer {
    case .pushOwn:
      withFederatedIdentity(relayURL: relayURL, privateKey: privateKey) {
        (assertion, finish: @escaping ((Data?, URLResponse?), Bool) -> Void) in
        self.send(
          url: url, body: body, privateKey: privateKey, federatedIdentity: assertion?.header,
          session: self.session,
          canRetry: {
            self.matchingPrivateKey(for: community) == privateKey && self.isCurrent(assertion)
          }
        ) { data, response in
          finish((data, response), BuzzRelayAssertionIssuer.isChallenge(response))
        }
      } completion: { result, assertion in
        let (data, response) = result
        let succeeded =
          (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
        completion(
          self.answer(succeeded ? data : nil, from: community, assertion: assertion), assertion)
      }
    case .repair:
      withFederatedIdentity(relayURL: relayURL, privateKey: privateKey) {
        (assertion, finish: @escaping (Data?, Bool) -> Void) in
        guard
          var request = Self.signedQuery(
            url: url, body: body, privateKey: privateKey, federatedIdentity: assertion?.header)
        else {
          finish(nil, false)
          return
        }
        request.timeoutInterval = Self.repairRequestTimeout
        BuzzNotificationDownload.start(
          request: request, configuration: self.session.configuration,
          maximumBytes: Self.maximumRepairResponseBytes, priority: URLSessionTask.lowPriority
        ) { result in
          switch result {
          case .success(let data): finish(data, false)
          case .failure(BuzzNotificationDownload.Failure.challenged): finish(nil, true)
          case .failure(BuzzNotificationDownload.Failure.tooLarge):
            NSLog(
              "Notification repair answer over %d bytes dropped", Self.maximumRepairResponseBytes)
            finish(nil, false)
          case .failure: finish(nil, false)
          }
        }
      } completion: { data, assertion in
        // This runs where the transfer completed, on a queue that is that transfer's
        // alone, so the push's own answer does not wait for these checks.
        completion(self.answer(data, from: community, assertion: assertion), assertion)
      }
    }
  }

  /// Reads a community's reply to a message query from the body of a successful
  /// response: the events that verify and match one of its policies. `data` is nil
  /// when the transfer failed. The reply counts only while the account, and the
  /// organization session behind `assertion`, are still the ones it was fetched for.
  private func answer(
    _ data: Data?, from community: PushLeaseCommunity, assertion: BuzzRelayAssertion?
  ) -> QueryAnswer {
    guard matchingPrivateKey(for: community) != nil, isCurrent(assertion),
      let data, let events = try? JSONDecoder().decode([VerifiedNostrEvent].self, from: data)
    else { return .failed }
    return .answered(
      Self.messages(
        events: events.filter { event in
          event.hasValidIDAndSignature()
            && community.policies.contains { policy in
              PushLeaseMatcher.matches(event: event, policy: policy)
            }
        },
        community: community
      ))
  }

  /// A signed `POST` of `body` to a relay's `/query`, or nil when it can't be signed.
  private static func signedQuery(
    url: URL, body: Data, privateKey: String, federatedIdentity: String?
  ) -> URLRequest? {
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.httpBody = body
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    guard
      let auth = try? NostrHTTPAuth.authorizationHeader(
        url: url, method: "POST", body: body, privateKeyHex: privateKey)
    else { return nil }
    request.setValue(auth, forHTTPHeaderField: "Authorization")
    if let federatedIdentity {
      request.setValue(federatedIdentity, forHTTPHeaderField: "Nostr-Federated-Identity")
    }
    return request
  }

  /// Runs `attempt` with the relay's NIP-FI assertion, if any. A hosted relay is tried without
  /// one first; only if it challenges does the extension ask Builderlab, then retry once.
  private func withFederatedIdentity<Output>(
    relayURL: URL, privateKey: String,
    attempt: @escaping (BuzzRelayAssertion?, @escaping (Output, Bool) -> Void) -> Void,
    completion: @escaping (Output, BuzzRelayAssertion?) -> Void
  ) {
    federatedIdentity(relayURL: relayURL, privateKey: privateKey) { assertion in
      attempt(assertion) { output, challenged in
        guard challenged, assertion == nil, let assertionIssuer = self.assertionIssuer else {
          completion(output, assertion)
          return
        }
        assertionIssuer.header(relayURL: relayURL, privateKeyHex: privateKey, challenged: true) {
          answer in
          guard let answer else {
            completion(output, nil)
            return
          }
          attempt(answer) { output, _ in completion(output, answer) }
        }
      }
    }
  }

  /// The NIP-FI assertion an organization relay requires, or nil for any other relay.
  private func federatedIdentity(
    relayURL: URL, privateKey: String, completion: @escaping (BuzzRelayAssertion?) -> Void
  ) {
    guard let assertionIssuer else {
      completion(nil)
      return
    }
    assertionIssuer.header(relayURL: relayURL, privateKeyHex: privateKey, completion: completion)
  }

  /// Whether the organization session behind the resolved message, if any, is still the shared
  /// one. The extension checks this again before delivering, as it does the account scope.
  public func isStillAuthorized() -> Bool {
    assertionLock.lock()
    let assertion = resolvedAssertion
    assertionLock.unlock()
    return isCurrent(assertion)
  }

  /// Responses fetched with an assertion are accepted only while its organization session lasts.
  private func isCurrent(_ assertion: BuzzRelayAssertion?) -> Bool {
    guard let assertion else { return true }
    return assertionIssuer?.isCurrent(assertion) ?? false
  }

  /// Sends one signed `/query`. A timeout or dropped connection is retried once on a new
  /// session, because the failed attempt may have used a pooled connection that went stale
  /// when the network path changed. Each attempt is signed afresh so the relay's NIP-98
  /// replay guard accepts it. `canRetry` rechecks the account first; nil means no retry.
  public func cancel() {
    retryLock.lock()
    isCancelled = true
    let sessions = retrySessions
    retrySessions = []
    retryLock.unlock()
    sessions.forEach { $0.invalidateAndCancel() }
  }

  private func send(
    url: URL, body: Data, privateKey: String, federatedIdentity: String?, session: URLSession,
    canRetry: (() -> Bool)?,
    completion: @escaping (Data?, URLResponse?) -> Void
  ) {
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.httpBody = body
    request.timeoutInterval = 8
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    guard
      let auth = try? NostrHTTPAuth.authorizationHeader(
        url: url, method: "POST", body: body, privateKeyHex: privateKey
      )
    else {
      completion(nil, nil)
      return
    }
    request.setValue(auth, forHTTPHeaderField: "Authorization")
    if let federatedIdentity {
      request.setValue(federatedIdentity, forHTTPHeaderField: "Nostr-Federated-Identity")
    }
    let task = session.dataTask(with: request) { data, response, error in
      guard let error = error as? URLError,
        [.timedOut, .networkConnectionLost].contains(error.code), canRetry?() == true
      else {
        completion(data, response)
        return
      }
      // Creating the retry under the lock means cancel() either stops it or sees its session.
      self.retryLock.lock()
      guard !self.isCancelled else {
        self.retryLock.unlock()
        completion(data, response)
        return
      }
      defer { self.retryLock.unlock() }
      let retrySession = self.makeRetrySession()
      self.retrySessions.append(retrySession)
      self.send(
        url: url, body: body, privateKey: privateKey, federatedIdentity: federatedIdentity,
        session: retrySession, canRetry: nil
      ) { data, response in
        retrySession.finishTasksAndInvalidate()
        completion(data, response)
      }
    }
    // A redirect would forward the federated identity header to its target, so it is refused.
    task.delegate = BuzzRedirectRefusal.shared
    task.resume()
  }

  /// Resolves how to show `candidate`: its text with the sender and conversation from
  /// the cache, refreshed within a short deadline. Nil when the message has nothing
  /// to show or its account or organization session changed meanwhile.
  func present(
    _ candidate: BuzzPushCandidate, completion: @escaping (BuzzPushResolution?) -> Void
  ) {
    let event = candidate.event
    let community = candidate.community
    guard matchingPrivateKey(for: community) != nil else {
      completion(nil)
      return
    }
    if let notificationCache {
      guard let scope = BuzzNotificationCacheScope(community: community) else {
        completion(nil)
        return
      }
      let operation = BuzzNotificationEnrichmentOperation(
        event: event, community: community, scope: scope, cache: notificationCache,
        avatarLoader: avatarLoader, now: now,
        isCurrent: { [self] in isStillAuthorized(candidate) },
        refresh: { [self] profile, channel, done in
          refreshPresentation(event: event, community: community,
            refreshProfile: profile, refreshChannel: channel, completion: done)
        }, completion: completion)
      operation.start()
      return
    }
    // Without extension storage, keep the verified message but omit enrichment.
    completion(Self.makeResolution(event: event, community: community, profile: nil, channel: nil))
  }

  /// Resolves how to show `candidate` from the extension's cache alone, for a repair,
  /// which its push is held for: no relay is asked and no avatar is downloaded. A
  /// cached sender or conversation is used whatever its age. One that was never
  /// cached is left out, so the message shows without that name. Nil when the
  /// message has nothing to show.
  ///
  /// Whether the message may still be shown is not checked here: a repair checks
  /// ``isStillAuthorized(_:)`` before each add. Waits for the cache's lock.
  func presentFromCache(_ candidate: BuzzPushCandidate) -> BuzzPushResolution? {
    let event = candidate.event
    let community = candidate.community
    guard let notificationCache, let scope = BuzzNotificationCacheScope(community: community)
    else {
      return Self.makeResolution(event: event, community: community, profile: nil, channel: nil)
    }
    return BuzzNotificationEnrichmentOperation.resolution(
      event: event, community: community, scope: scope,
      cached: BuzzNotificationEnrichmentOperation.cached(
        for: event, community: community, scope: scope, in: notificationCache),
      now: now())
  }

  private func refreshPresentation(
    event: VerifiedNostrEvent, community: PushLeaseCommunity,
    refreshProfile: Bool, refreshChannel: Bool,
    completion: @escaping (BuzzNotificationEnrichmentOperation.RefreshResult) -> Void
  ) {
    // A full channel roster can be much larger than a profile. Keep these
    // transfers independent so its size or latency cannot hide the sender.
    if refreshProfile {
      queryPresentation(
        filters: [["kinds": [0], "authors": [event.pubkey.lowercased()], "limit": 1]],
        community: community
      ) { events in
        completion(.profile(Self.newest(events.filter {
          $0.kind == 0 && $0.pubkey.lowercased() == event.pubkey.lowercased()
        })))
      }
    }
    if refreshChannel {
      guard let channelID = Self.tagValue("h", in: event),
        let authority = community.relayMetadataPubkey?.lowercased()
      else {
        completion(.channel(nil, nil))
        return
      }
      let group = DispatchGroup()
      let lock = NSLock()
      var records: [Int: VerifiedNostrEvent] = [:]
      for kind in [39000, 39002] {
        group.enter()
        queryPresentation(filters: [[
          "kinds": [kind], "authors": [authority], "#d": [channelID], "limit": 1,
        ]], community: community) { events in
          let record = Self.newest(events.filter {
            $0.kind == kind && $0.pubkey.lowercased() == authority
              && Self.tagValue("d", in: $0) == channelID
          })
          lock.lock()
          records[kind] = record
          lock.unlock()
          group.leave()
        }
      }
      group.notify(queue: .global(qos: .utility)) {
        completion(.channel(records[39000], records[39002]))
      }
    }
  }

  private func queryPresentation(
    filters: [[String: Any]], community: PushLeaseCommunity,
    completion: @escaping ([VerifiedNostrEvent]) -> Void
  ) {
    guard let privateKey = matchingPrivateKey(for: community),
      let relayURL = community.relayURL,
      let url = URL(string: "/query", relativeTo: relayURL),
      let body = try? JSONSerialization.data(withJSONObject: filters)
    else {
      completion([])
      return
    }
    withFederatedIdentity(relayURL: relayURL, privateKey: privateKey) {
      (assertion, finish: @escaping (Result<Data, Error>?, Bool) -> Void) in
      guard
        let request = Self.signedQuery(
          url: url, body: body, privateKey: privateKey, federatedIdentity: assertion?.header)
      else {
        finish(nil, false)
        return
      }
      BuzzNotificationDownload.start(
        request: request, configuration: self.session.configuration,
        maximumBytes: Self.maximumPresentationResponseBytes
      ) { result in
        guard case .failure(BuzzNotificationDownload.Failure.challenged) = result else {
          finish(result, false)
          return
        }
        finish(result, true)
      }
    } completion: { result, assertion in
      guard self.matchingPrivateKey(for: community) != nil, self.isCurrent(assertion),
        case .success(let data)? = result,
        let events = try? JSONDecoder().decode([VerifiedNostrEvent].self, from: data)
      else {
        completion([])
        return
      }
      completion(events.filter { $0.hasValidIDAndSignature() })
    }
  }

  static func decodeResolution(
    events: [VerifiedNostrEvent], community: PushLeaseCommunity
  ) -> (BuzzPushResolution, VerifiedNostrEvent)? {
    let event = newestMessage(events: events, community: community)
    guard let event else { return nil }
    guard
      let resolution = makeResolution(
        event: event,
        community: community,
        profile: nil,
        channel: nil
      )
    else { return nil }
    return (resolution, event)
  }

  private static func newestMessage(
    events: [VerifiedNostrEvent],
    community: PushLeaseCommunity
  ) -> VerifiedNostrEvent? {
    messages(events: events, community: community).first
  }

  /// Messages from others that a notification can show, newest first.
  private static func messages(
    events: [VerifiedNostrEvent],
    community: PushLeaseCommunity
  ) -> [VerifiedNostrEvent] {
    guard let mine = community.pubkey?.lowercased() else { return [] }
    // A message that matches two of a query's filters may be returned twice.
    var seen: Set<String> = []
    return events.filter {
      $0.pubkey.lowercased() != mine && [9, 40002, 45001, 45003].contains($0.kind)
        && seen.insert($0.id).inserted
    }.sorted {
      $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt > $1.createdAt
    }
  }

  static func makeResolution(
    event: VerifiedNostrEvent,
    community: PushLeaseCommunity,
    profile: BuzzPushCachedProfile?,
    channel: BuzzPushCachedChannel?
  ) -> BuzzPushResolution? {
    let body = previewBody(event.content)
    guard !body.isEmpty else { return nil }
    let channelID = tagValue("h", in: event)
    let conversationIdentifier = channelID.map {
      BuzzPushPresentationIdentity.conversation(communityID: community.id, channelID: $0)
    }
    let conversation = channel.flatMap {
      communicationConversation(event: event, community: community, channel: $0)
    }
    return BuzzPushResolution(
      title: profile?.displayName ?? "",
      body: body,
      subtitle: channel.flatMap {
        channelDisplayName(channel: $0, currentUser: community.pubkey?.lowercased())
      },
      threadIdentifier: channelID.map {
        BuzzPushPresentationIdentity.notificationThread(communityID: community.id, channelID: $0)
      } ?? community.id,
      navigationTarget: channelID.map {
        BuzzPushNavigationTarget(
          eventID: event.id,
          communityID: community.id,
          channelID: $0,
          threadRootID: BuzzPushNavigationTarget.threadRootID(in: event.tags)
        )
      },
      senderPubkey: event.pubkey.lowercased(),
      senderAvatarPNG: profile?.avatarPNG,
      conversationIdentifier: conversationIdentifier,
      conversationDisplayName: conversation?.displayName,
      conversationRecipientCount: conversation?.recipientCount,
      replyContext: channelID == nil
        ? nil
        : community.pubkey.flatMap {
          BuzzNotificationReplyContext.make(
            for: event, recipientPubkey: $0, inSolo: channel?.isSolo)
        },
      notificationScope: BuzzNotificationCacheScope(community: community)
    )
  }

  static func ephemeralChannel(
    metadataEvent: VerifiedNostrEvent?,
    membershipEvent: VerifiedNostrEvent?,
    cached: BuzzPushCachedChannel?,
    communityID: String,
    relayOrigin: String,
    relayMetadataPubkey: String,
    cachedAt: Int
  ) -> BuzzPushCachedChannel? {
    guard metadataEvent != nil || cached != nil else { return nil }
    let channelID = metadataEvent.flatMap { tagValue("d", in: $0) } ?? cached?.channelID
    guard let channelID, !channelID.isEmpty,
      let eventID = metadataEvent?.id ?? cached?.eventID,
      let eventCreatedAt = metadataEvent?.createdAt ?? cached?.eventCreatedAt,
      let metadataCachedAt = metadataEvent == nil ? cached?.cachedAt : cachedAt
    else { return nil }
    let membership = membershipEvent.flatMap {
      BuzzPushPresentationCacheStore.normalizedChannelMembership(
        $0,
        communityID: communityID,
        channelID: channelID
      )
    }
    let acceptedMembershipEvent = membership == nil ? nil : membershipEvent
    return BuzzPushCachedChannel(
      communityID: communityID,
      relayOrigin: relayOrigin,
      channelID: channelID,
      relayMetadataPubkey: relayMetadataPubkey,
      displayName: metadataEvent.map {
        BuzzPushPresentationCacheStore.normalizedDisplayName(tagValue("name", in: $0))
      } ?? cached?.displayName,
      channelType: metadataEvent.map {
        BuzzPushPresentationCacheStore.normalizedChannelType(tagValue("t", in: $0))
      } ?? cached?.channelType,
      isSolo: metadataEvent.map {
        BuzzPushPresentationCacheStore.isSoloChannel($0)
      } ?? cached?.isSolo,
      creatorPubkey: metadataEvent.map {
        BuzzPushPresentationCacheStore.normalizedCreator($0)
      } ?? cached?.creatorPubkey,
      memberCount: membership?.count ?? cached?.memberCount,
      memberDigests: membership?.digests ?? cached?.memberDigests,
      membershipEventID: acceptedMembershipEvent?.id ?? cached?.membershipEventID,
      membershipEventCreatedAt: acceptedMembershipEvent?.createdAt
        ?? cached?.membershipEventCreatedAt,
      membershipCachedAt: acceptedMembershipEvent == nil
        ? cached?.membershipCachedAt : cachedAt,
      eventID: eventID,
      eventCreatedAt: eventCreatedAt,
      cachedAt: metadataCachedAt
    )
  }

  private static func communicationConversation(
    event: VerifiedNostrEvent,
    community: PushLeaseCommunity,
    channel: BuzzPushCachedChannel
  ) -> (displayName: String?, recipientCount: Int)? {
    guard let currentUser = community.pubkey?.lowercased(),
      let memberCount = channel.memberCount,
      let memberDigests = channel.memberDigests,
      memberDigests.count == memberCount
    else { return nil }
    let currentUserDigest = BuzzPushPresentationIdentity.channelMember(
      communityID: community.id,
      channelID: channel.channelID,
      pubkey: currentUser
    )
    guard memberDigests.contains(currentUserDigest) else { return nil }
    let senderDigest = BuzzPushPresentationIdentity.channelMember(
      communityID: community.id,
      channelID: channel.channelID,
      pubkey: event.pubkey
    )
    let senderIsMember = memberDigests.contains(senderDigest)
    let recipientCount = memberCount - (senderIsMember ? 1 : 0)
    guard recipientCount > 0 else { return nil }

    if channel.channelType == "dm" {
      guard memberCount == 2, senderIsMember else { return nil }
      return (nil, recipientCount)
    }
    guard let displayName = channelDisplayName(channel: channel, currentUser: currentUser)
    else { return nil }
    return (displayName, recipientCount)
  }

  /// The conversation name shown with a channel message: `#name` for team
  /// channels and forums, the bare name for your own Solo chats, and `nil`
  /// for DMs and unrecognized channel types.
  private static func channelDisplayName(
    channel: BuzzPushCachedChannel,
    currentUser: String?
  ) -> String? {
    guard let channelType = channel.channelType,
      ["stream", "forum"].contains(channelType),
      let displayName = channel.displayName
    else { return nil }
    // Your own Solo chats are personal conversations, not channels, so they
    // get no `#`. Like the app (`Channel.isPersonalChat`), someone else's
    // Solo chat you belong to stays an ordinary channel.
    if channel.isSolo == true, channel.creatorPubkey == currentUser {
      return displayName
    }
    return displayName.hasPrefix("#") ? displayName : "#\(displayName)"
  }

  private static func newest(_ events: [VerifiedNostrEvent]) -> VerifiedNostrEvent? {
    events.sorted {
      $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt > $1.createdAt
    }.first
  }

  static func tagValue(_ name: String, in event: VerifiedNostrEvent) -> String? {
    event.tags.first { $0.count >= 2 && $0[0] == name }?[1]
  }

  /// Longest body iOS shows, in UTF-16 code units, even when a notification
  /// is expanded. It cuts longer bodies without an ellipsis, so we stop one
  /// unit short and add our own. See docs/adr/0002-notification-message-text.md.
  static let previewBodyLimit = 256

  /// Most of a message's content, in UTF-16 code units, that the body is
  /// built from. The regexes below can take quadratic time on unclosed
  /// markup, and content can be up to 256 KB, so a long message is cut
  /// first. This only changes the result when stripped markup and
  /// whitespace in the prefix exceed about 3.8K units.
  static let previewInputLimit = 4096

  /// A fenced span on one line, a fenced code block, or an inline code span.
  /// A block's opening line (a fence of three or more backticks, then an
  /// optional language) is dropped, and the block closes only at a fence at
  /// least as long that ends its line, so backticks inside the code (a "```"
  /// string literal) don't end it. A fence with no closing fence runs to the
  /// end of the text, as in CommonMark, which also covers a block cut by
  /// `previewInputLimit`. Group 2 is the block's fence; the others hold code.
  private static let previewCode = try! NSRegularExpression(
    pattern: #"```([^\n]*?)(?:```|\z)|(`{3,})[^\n]*\n([\s\S]*?)(?:\n?\2`*[ \t]*(?=\n|\z)|\z)|`([^`\n]*)`"#)

  /// Stands in for a code span while the prose rules run over the whole
  /// text, so a link label or a bold run can contain code. Private-use
  /// characters, removed from the content first, so they can't collide.
  private static let previewCodeOpen = "\u{E000}"
  private static let previewCodeClose = "\u{E001}"
  private static let previewCodePlaceholder = try! NSRegularExpression(
    pattern: "\u{E000}([0-9]+)\u{E001}")

  /// Plain-text notification body for a Markdown message. Code and URLs
  /// stay as written, line breaks are kept, and the Markdown syntax for code,
  /// links, images, bold and strikethrough is removed and runs of spaces are
  /// collapsed outside code.
  static func previewBody(_ content: String) -> String {
    var input = content
    let cut = input.utf16.count > previewInputLimit
    if cut {
      var units = 0
      input = String(input.prefix { character in
        units += character.utf16.count
        return units <= previewInputLimit
      })
    }
    input = input
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: previewCodeOpen, with: "")
      .replacingOccurrences(of: previewCodeClose, with: "")
    // Work in UTF-16 ranges: a match may start or end inside a grapheme
    // cluster (a combining mark after a backtick), where String indices
    // don't exist.
    let text = input as NSString
    var codes: [String] = []
    var prose = ""
    var position = 0
    for match in previewCode.matches(in: input, range: NSRange(location: 0, length: text.length)) {
      prose += text.substring(with: NSRange(location: position, length: match.range.location - position))
      let body = [1, 3, 4].map(match.range(at:)).first { $0.location != NSNotFound }!
      prose += previewCodeOpen + String(codes.count) + previewCodeClose
      codes.append(text.substring(with: body))
      position = NSMaxRange(match.range)
    }
    prose += text.substring(from: position)
    let stripped = previewProse(prose) as NSString
    var result = ""
    position = 0
    for match in previewCodePlaceholder.matches(
      in: stripped as String, range: NSRange(location: 0, length: stripped.length))
    {
      result += stripped.substring(with: NSRange(location: position, length: match.range.location - position))
      result += codes[Int(stripped.substring(with: match.range(at: 1)))!]
      position = NSMaxRange(match.range)
    }
    result += stripped.substring(from: position)
    result = result.replacingOccurrences(
      of: #"[ \t]+\n"#, with: "\n", options: .regularExpression)
    result = result.replacingOccurrences(
      of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard cut || result.utf16.count > previewBodyLimit else { return result }
    var kept = ""
    var units = 0
    for character in result {
      units += character.utf16.count
      guard units < previewBodyLimit else { break }
      kept.append(character)
    }
    return kept.trimmingCharacters(in: .whitespacesAndNewlines) + "…"
  }

  private static func previewProse(_ prose: String) -> String {
    prose
      .replacingOccurrences(
        of: #"!?\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
      .replacingOccurrences(
        of: #"(\*\*|~~)(\S(?:.*?\S)??)\1"#, with: "$2", options: .regularExpression)
      .replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
  }

  /// Compact sender label for unnamed senders: the first 8 and last 4
  /// characters of the sender's full npub, matching the compact npub shape
  /// used across Buzz. A key that cannot be encoded as an npub falls back to
  /// the neutral "Someone" identity so malformed payloads leak no key
  /// material while the notification keeps a useful title.
  static func shortPubkey(_ pubkey: String) -> String {
    guard let npub = Bech32.canonicalNpub(from: pubkey) else { return "Someone" }
    return npub.count > 12
      ? String(npub.prefix(8)) + "…" + String(npub.suffix(4)) : npub
  }

  private func loadCommunities() -> [PushLeaseCommunity] {
    guard let data = loadCommunitiesData(),
      let decoded = try? JSONDecoder().decode(PushLeaseSnapshot.self, from: data)
    else { return [] }
    return decoded.communities
  }
}

extension PushLeaseCommunity {
  var relayURL: URL? {
    guard var components = URLComponents(string: relayUrl),
      components.host?.isEmpty == false,
      components.user == nil,
      components.password == nil,
      components.query == nil,
      components.fragment == nil,
      components.path.isEmpty || components.path == "/"
    else { return nil }
    components.scheme =
      switch components.scheme?.lowercased() {
      case "wss": "https"
      case "ws": "http"
      case "https": "https"
      case "http": "http"
      default: nil
      }
    components.path = ""
    return components.url
  }
}

/// Refuses every redirect, so a signed relay request never forwards its proof or assertion.
final class BuzzRedirectRefusal: NSObject, URLSessionTaskDelegate, Sendable {
  static let shared = BuzzRedirectRefusal()

  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}
