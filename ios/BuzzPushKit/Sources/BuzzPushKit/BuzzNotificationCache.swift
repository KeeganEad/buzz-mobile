import CryptoKit
import Foundation

/// Account and relay identity for one local sign-in's notification cache.
public struct BuzzNotificationCacheScope: Codable, Equatable, Sendable {
  public let communityID: String
  public let relayOrigin: String
  public let account: String
  public let sessionID: String

  public init?(community: PushLeaseCommunity) {
    guard let origin = BuzzPushPresentationCacheStore.canonicalRelayOrigin(community.relayUrl),
      let account = community.pubkey, !account.isEmpty,
      community.notificationSessionID?.isEmpty != true
    else { return nil }
    communityID = community.id
    relayOrigin = origin
    self.account = account.lowercased()
    // Before the first launch after upgrade, the account snapshot has no session
    // field. Its scope is still isolated by account, relay and community. The new
    // app replaces this marker with a UUID on its first sync and every re-add.
    sessionID = community.notificationSessionID ?? "legacy-before-first-sync-v1"
  }

  /// Confirms the loaded credential belongs to this scope's account.
  public func matchesAccountKey(_ privateKey: String?) -> Bool {
    guard let privateKey, let bytes = VerifiedNostrEvent.hexBytes(privateKey), bytes.count == 32,
      let pubkey = try? NostrSchnorr.publicKey(secret: bytes)
    else { return false }
    return VerifiedNostrEvent.hex(pubkey) == account
  }

  /// A filename-safe identity that contains no credentials.
  public var directoryName: String {
    let fields = [communityID, relayOrigin, account, sessionID]
    let bytes = fields.flatMap { Array("\($0.utf8.count):\($0)".utf8) }
    return VerifiedNostrEvent.hex(SHA256.hash(data: bytes))
  }
}

/// Verified metadata plus the time it was last checked with the relay.
public struct BuzzNotificationMetadata: Codable, Equatable, Sendable {
  public let event: VerifiedNostrEvent
  public let checkedAt: Date

  /// One shared freshness threshold for profile and channel presentation metadata.
  public static let freshness: TimeInterval = 60 * 60

  public func isFresh(at date: Date) -> Bool {
    let age = date.timeIntervalSince(checkedAt)
    return age >= 0 && age < Self.freshness
  }
}

/// Last successfully decoded image for a sender, retained during replacement fetches.
public struct BuzzNotificationAvatar: Codable, Equatable, Sendable {
  public let pubkey: String
  public let source: String
  public let data: Data
  public let savedAt: Date
}

/// A delivered generic notification that a repair may replace with a message.
public struct BuzzNotificationRepairPlaceholder: Equatable, Sendable {
  /// The delivered notification's request identifier. It names the placeholder in the
  /// pairing record, so it must be the same on every run that lists the notification.
  public let identifier: String
  public let marker: BuzzGenericNotificationMarker

  public init(identifier: String, marker: BuzzGenericNotificationMarker) {
    self.identifier = identifier
    self.marker = marker
  }

  /// Names this notification in a saved answer to the repair's request: its
  /// identifier and the second it arrived. A notification that is delivered later
  /// under an identifier another one had is not taken for the one the request
  /// covered.
  public var savedAnswerKey: String {
    "\(Int(marker.receivedAt.timeIntervalSince1970)):\(identifier)"
  }
}

/// One community's answer to the repair's request, as the extension saved it.
public struct BuzzNotificationRepairAnswer: Equatable, Sendable {
  /// The generic notifications the request covered, each by its
  /// ``BuzzNotificationRepairPlaceholder/savedAnswerKey``.
  public let covers: Set<String>
  /// The messages the relay returned. They were verified, and matched to one of the
  /// community's policies as they stood then, before they were saved.
  public let events: [VerifiedNostrEvent]
}

/// A placeholder and the message that replaces it.
public struct BuzzNotificationRepairPairing: Equatable, Sendable {
  public let placeholderIdentifier: String
  /// Index of the message in the candidates the claim was made from.
  public let candidate: Int
}

/// A placeholder an earlier claim paired with a message that this claim's candidates
/// did not include.
public struct BuzzNotificationUnofferedRepair: Equatable, Sendable {
  public let placeholderIdentifier: String
  /// The community the message was offered by when it was paired.
  public let communityID: String
  /// The message's `created_at`.
  public let createdAt: Int

  public init(placeholderIdentifier: String, communityID: String, createdAt: Int) {
    self.placeholderIdentifier = placeholderIdentifier
    self.communityID = communityID
    self.createdAt = createdAt
  }
}

/// What one repair claim decided about the placeholders it was given.
public struct BuzzNotificationRepairClaim: Equatable, Sendable {
  /// The placeholders that have a message, oldest placeholder first.
  public let pairings: [BuzzNotificationRepairPairing]
  /// Identifiers of placeholders the claim could not decide: a store one may be
  /// paired in could not be read or written, or the claim's limit was reached first.
  /// Any of them may still have a message, so they must be left showing.
  public let undecided: Set<String>
  /// The placeholders that are paired with a message no candidate matched, oldest
  /// placeholder first. The message is still the only one such a placeholder may be
  /// replaced with, so the placeholder must be left showing unless the message's
  /// community answered, in which case the message is gone. A placeholder in none of
  /// the three lists has no message among the candidates and is paired with none.
  public let unoffered: [BuzzNotificationUnofferedRepair]

  public init(
    pairings: [BuzzNotificationRepairPairing], undecided: Set<String>,
    unoffered: [BuzzNotificationUnofferedRepair] = []
  ) {
    self.pairings = pairings
    self.undecided = undecided
    self.unoffered = unoffered
  }
}

/// Failures callers must report; revoked accounts must never use stale cache results.
public enum BuzzNotificationCacheError: Error {
  case revoked, invalidRecord, oversizedRecord, corruptStore
  /// The community is still signed in, but its key can't be read for now, so its
  /// store can't be used. Unlike `revoked`, what the store holds still counts.
  case keyUnavailable
}

/// Whether a scope's store may be used right now.
public enum BuzzNotificationCacheStanding: Equatable, Sendable {
  case current
  /// The community is signed out, or its stored key is missing or another account's.
  /// Its store has nothing to offer.
  case revoked
  /// The community is still signed in, but its key can't be read for now, as while
  /// the keychain is locked. Its store is kept and can't be read until the key can.
  case keyUnavailable
}

/// Extension-owned metadata storage. Each operation reads current disk state under
/// a process lock and publishes one complete snapshot with an atomic replacement.
/// Image HTTP response storage remains URLCache's responsibility.
public final class BuzzNotificationCache: @unchecked Sendable {
  public static let maximumBytes = 8 * 1024 * 1024
  public static let maximumAvatarBytes = 256 * 1024
  private static let processLock = NSLock()
  private let root: URL
  private let now: () -> Date
  private let standing: (BuzzNotificationCacheScope) -> BuzzNotificationCacheStanding
  private let repairAnswerRoot: () -> URL?
  private let ifAllowed: (() -> Void) -> Bool

  private struct State: Codable {
    var version = 1
    var metadata: [BuzzNotificationMetadata] = []
    var avatars: [BuzzNotificationAvatar] = []
    var avatarRequests: [String: String]?
    /// Messages already shown in a notification, newest first. Optional so stores
    /// written before it existed still decode.
    var presented: [PresentedMessage]?
    /// Generic notifications paired with the message that replaces them, newest
    /// pairing first. Optional for the same reason.
    var repaired: [RepairedMessage]?
    /// The newest `createdAt` that retention has dropped from `presented` or
    /// `repaired`. A message at or before it that is in neither list may still have
    /// been shown, so a repair leaves it alone. Set whenever either list is written.
    /// A store that replaced an unreadable one starts with the time it was replaced,
    /// since everything the old store recorded is lost.
    var forgottenThrough: Int?
  }

  private struct PresentedMessage: Codable {
    let id: String
    /// The event's own `created_at`. Retention follows it, so an entry stays while the
    /// relay still ranks the event among the newest results.
    let createdAt: Int
    /// `createdAt` capped at the time it was shown, so a future-dated event can't hold
    /// back later messages.
    let watermark: Int
  }

  /// One community's answer to the repair's request, as its file holds it.
  private struct SavedRepairAnswer: Codable {
    var version = 1
    /// When the answer was saved, in whole seconds.
    let savedAt: Int
    let placeholders: [String]
    let events: [VerifiedNostrEvent]
  }

  private struct RepairedMessage: Codable {
    /// The request identifier of the generic notification the message replaces.
    let placeholder: String
    let id: String
    let createdAt: Int
  }

  /// What one scope's store says has been shown and repaired.
  private struct Ledger {
    let presented: [PresentedMessage]
    let repaired: [RepairedMessage]
    let forgottenThrough: Int?
  }

  /// How far before the newest shown message a message may be and still be shown.
  /// Pushes can resolve out of order, and the relay accepts a `created_at` up to 15
  /// minutes off (`MAX_TIMESTAMP_DRIFT_SECS` in the relay's ingest handler), so a new
  /// message can carry an earlier time than one already shown. Anything older is
  /// history, not the message a push is for.
  public static let presentationReorderWindow = 15 * 60

  /// The oldest time still within ``presentationReorderWindow`` of `newest`. Saturates,
  /// because a signed event can carry any `created_at` and an overflow would crash the
  /// extension on every push.
  static func presentationCutoff(after newest: Int) -> Int {
    let (cutoff, overflow) = newest.subtractingReportingOverflow(presentationReorderWindow)
    return overflow ? .min : cutoff
  }
  /// Retention keeps up to this many entries by `watermark` and as many by `createdAt`,
  /// so neither future-dated entries nor a burst of recent ones can evict the other.
  static let maximumPresentedMessages = 256

  /// How long before a generic notification arrived its message may have been created:
  /// the hour the relay keeps trying to deliver a push, plus the `created_at` drift it
  /// accepts.
  public static let repairLookBack = 60 * 60 + presentationReorderWindow
  /// How long after a generic notification arrived its message may claim to have been
  /// created, to allow for a sender's clock running ahead of this device's.
  public static let repairLookAhead = 60
  /// Retention keeps the pairings of this many messages, newest `createdAt` first.
  static let maximumRepairedMessages = 256

  /// The `created_at` range a message must fall in to replace a generic notification
  /// that arrived at `receivedAt`. Nil when the time can't be a real one. Saturates
  /// for the same reason as ``presentationCutoff(after:)``.
  public static func repairWindow(receivedAt: Date) -> ClosedRange<Int>? {
    guard let received = Int(exactly: receivedAt.timeIntervalSince1970.rounded(.down)) else {
      return nil
    }
    let (lower, underflow) = received.subtractingReportingOverflow(repairLookBack)
    let (upper, overflow) = received.addingReportingOverflow(repairLookAhead)
    return (underflow ? .min : lower)...(overflow ? .max : upper)
  }

  /// A cache whose scopes are either current or revoked.
  public convenience init(
    directory: URL,
    now: @escaping () -> Date = Date.init,
    isCurrent: @escaping (BuzzNotificationCacheScope) -> Bool
  ) {
    self.init(directory: directory, now: now, standing: { isCurrent($0) ? .current : .revoked })
  }

  /// A cache that can also be told a scope's key can't be read for now. `standing`
  /// is asked before and after each use of a scope's store.
  ///
  /// - Parameters:
  ///   - repairAnswerRoot: Where answers to the repair's request are saved, which
  ///     ``BuzzNotificationStorage/repairAnswerRoot(containerURL:)`` gives. Without
  ///     one nothing is saved, and every pass asks its relays as if nothing were.
  ///   - ifAllowed: The age-restriction gate each saved answer is written and read
  ///     through, as each notification is delivered through it. It runs its closure
  ///     synchronously and returns true, or returns false.
  public init(
    directory: URL,
    now: @escaping () -> Date = Date.init,
    repairAnswerRoot: @escaping () -> URL? = { nil },
    ifAllowed: @escaping (() -> Void) -> Bool = { action in
      action()
      return true
    },
    standing: @escaping (BuzzNotificationCacheScope) -> BuzzNotificationCacheStanding
  ) {
    root = directory
    self.now = now
    self.repairAnswerRoot = repairAnswerRoot
    self.ifAllowed = ifAllowed
    self.standing = standing
  }

  /// Returns a complete cached record, including stale records for presentation fallback.
  public func metadata(
    scope: BuzzNotificationCacheScope, kind: Int, author: String, identifier: String? = nil
  ) throws -> BuzzNotificationMetadata? {
    try access(scope) { state in
      state.metadata.first {
        $0.event.kind == kind && $0.event.pubkey.lowercased() == author.lowercased()
          && Self.identifier($0.event) == identifier
      }
    }
  }

  /// Saves verified replaceable metadata without allowing an older response to win.
  public func save(event: VerifiedNostrEvent, scope: BuzzNotificationCacheScope) throws {
    try save(events: [event], scope: scope)
  }

  /// Commits records returned together in a single atomic snapshot.
  func save(events: [VerifiedNostrEvent], scope: BuzzNotificationCacheScope) throws {
    try save(events: events, scope: scope, channelRefresh: false)
  }

  /// Keeps a partial channel response without combining it with an old counterpart.
  func saveChannel(
    channel: VerifiedNostrEvent?, membership: VerifiedNostrEvent?, scope: BuzzNotificationCacheScope
  ) throws {
    try save(events: [channel, membership].compactMap { $0 }, scope: scope, channelRefresh: true)
  }

  private func save(
    events: [VerifiedNostrEvent], scope: BuzzNotificationCacheScope, channelRefresh: Bool
  ) throws {
    guard !events.isEmpty else { return }
    for event in events {
      guard [0, 39_000, 39_002].contains(event.kind), event.hasValidIDAndSignature(),
        event.content.utf8.count <= 256 * 1024
      else { throw BuzzNotificationCacheError.invalidRecord }
      if event.kind == 0 {
        guard let data = event.content.data(using: .utf8),
          (try? JSONSerialization.jsonObject(with: data)) is [String: Any]
        else { throw BuzzNotificationCacheError.invalidRecord }
      }
    }
    try access(scope, write: true) { state in
      if channelRefresh {
        // Reject the whole refresh if any returned record predates its cached
        // version. Accepting only the other record would mix refreshes again.
        for event in events {
          let existing = state.metadata.first {
            $0.event.kind == event.kind && $0.event.pubkey == event.pubkey
              && Self.identifier($0.event) == Self.identifier(event)
          }?.event
          guard BuzzPushPresentationCacheStore.shouldReplace(
            existingCreatedAt: existing?.createdAt, existingID: existing?.id,
            candidateCreatedAt: event.createdAt, candidateID: event.id
          ) else { return }
        }
      }
      for event in events {
        let index = state.metadata.firstIndex {
          $0.event.kind == event.kind && $0.event.pubkey == event.pubkey
            && Self.identifier($0.event) == Self.identifier(event)
        }
        let existing = index.map { state.metadata[$0].event }
        guard
          BuzzPushPresentationCacheStore.shouldReplace(
            existingCreatedAt: existing?.createdAt, existingID: existing?.id,
            candidateCreatedAt: event.createdAt, candidateID: event.id
          )
        else { continue }
        let record = BuzzNotificationMetadata(event: event, checkedAt: now())
        if let index { state.metadata[index] = record } else { state.metadata.append(record) }
        if channelRefresh, events.count == 1, [39000, 39002].contains(event.kind) {
          let counterpartKind = event.kind == 39000 ? 39002 : 39000
          state.metadata.removeAll {
            $0.event.kind == counterpartKind && $0.event.pubkey == event.pubkey
              && Self.identifier($0.event) == Self.identifier(event)
          }
        }
        if event.kind == 0, Self.removesPicture(event) {
          state.avatars.removeAll { $0.pubkey == event.pubkey }
        }
      }
    }
  }

  struct Presentation {
    var profile: BuzzNotificationMetadata?
    var avatar: BuzzNotificationAvatar?
    var channel: BuzzNotificationMetadata?
    var membership: BuzzNotificationMetadata?
  }

  /// Reads related fields from one snapshot, so a concurrent update cannot mix generations.
  func presentation(
    scope: BuzzNotificationCacheScope, sender: String,
    channelID: String?, authority: String?
  ) throws -> Presentation {
    try access(scope) { state in
      let records = state.metadata
      return Presentation(
        profile: records.first { $0.event.kind == 0 && $0.event.pubkey == sender },
        avatar: state.avatars.first { $0.pubkey == sender },
        channel: records.first {
          channelID != nil && authority != nil && $0.event.kind == 39000
            && $0.event.pubkey == authority && Self.identifier($0.event) == channelID
        },
        membership: records.first {
          channelID != nil && authority != nil && $0.event.kind == 39002
            && $0.event.pubkey == authority && Self.identifier($0.event) == channelID
        })
    }
  }

  /// Returns the previous image even when the current profile references a replacement.
  public func avatar(scope: BuzzNotificationCacheScope, pubkey: String) throws
    -> BuzzNotificationAvatar?
  {
    try access(scope) { state in state.avatars.first { $0.pubkey == pubkey } }
  }

  /// Registers the newest image request under the same lock used by all cache writers.
  public func beginAvatarRequest(
    profileID: String, pubkey: String, scope: BuzzNotificationCacheScope
  ) throws -> String? {
    try access(scope, write: true) { state in
      guard
        state.metadata.contains(where: {
          $0.event.kind == 0 && $0.event.pubkey == pubkey && $0.event.id == profileID
        })
      else { return nil }
      let requestID = UUID().uuidString
      if state.avatarRequests == nil { state.avatarRequests = [:] }
      state.avatarRequests?[pubkey] = requestID
      return requestID
    }
  }

  /// Publishes only the latest request while the current profile still identifies its source.
  public func saveAvatar(
    _ data: Data, source: String, profileID: String, requestID: String, pubkey: String,
    scope: BuzzNotificationCacheScope
  ) throws {
    guard !data.isEmpty, data.count <= Self.maximumAvatarBytes else {
      throw BuzzNotificationCacheError.oversizedRecord
    }
    try access(scope, write: true) { state in
      guard
        let profile = state.metadata.first(where: {
          $0.event.kind == 0 && $0.event.pubkey == pubkey
        }), profile.event.id == profileID, Self.picture(profile.event) == source,
        state.avatarRequests?[pubkey] == requestID
      else { return }
      state.avatars.removeAll { $0.pubkey == pubkey }
      state.avatars.append(
        BuzzNotificationAvatar(
          pubkey: pubkey, source: source, data: data, savedAt: now()))
    }
  }

  /// Claims the first of `candidates`, newest first, that hasn't been shown, hasn't
  /// replaced a generic notification, and isn't older than the newest message shown in
  /// any of `scopes` by more than ``presentationReorderWindow``, and returns its index.
  /// A push carries no event reference, so without this every push whose own event
  /// isn't the newest match would repeat the same message.
  /// One lock covers the whole selection, so concurrent pushes
  /// can't claim against a stale view, and only a claim writes. A revoked scope is
  /// skipped, and so is one whose key can't be read for now: its message can't be
  /// shown without the key, and is left unclaimed for a later push. `keyUnavailable`
  /// is told the scope of each candidate passed over for that reason, so the caller
  /// knows which communities' answers it could not use. Broken storage must not hide
  /// messages, so a candidate whose store can't be read or written is returned all
  /// the same. Its claim is recorded whenever the store can be written, which it can
  /// once an unreadable store has been replaced: a later push or repair must not show
  /// the message again.
  public func claimFirstUnpresented(
    _ candidates: [(event: VerifiedNostrEvent, scope: BuzzNotificationCacheScope)],
    scopes: [BuzzNotificationCacheScope],
    keyUnavailable: (BuzzNotificationCacheScope) -> Void = { _ in }
  ) throws -> Int? {
    try locked {
      let ledgers = unlockedLedgers(scopes + candidates.map(\.scope))
      let readable = ledgers.values.compactMap { try? $0.get() }
      let newestShown = readable.compactMap { $0.presented.map(\.watermark).max() }.max()
      // A repaired message is already in a notification of its own, whichever
      // community's store recorded it.
      let repaired = Set(readable.flatMap { $0.repaired.map(\.id) })
      let now = Int(now().timeIntervalSince1970)
      for (index, candidate) in candidates.enumerated() {
        let watermark = min(candidate.event.createdAt, now)
        guard let ledger = ledgers[candidate.scope.directoryName] else { continue }
        switch ledger {
        case .failure(BuzzNotificationCacheError.revoked):
          continue
        case .failure(BuzzNotificationCacheError.keyUnavailable):
          keyUnavailable(candidate.scope)
          continue
        case .failure(let error):
          // Claimed without a check. The read replaced the store if it was
          // unreadable, so the claim can still be recorded below.
          NSLog("Notification dedupe unavailable: %@", String(describing: error))
        case .success(let ledger):
          guard !ledger.presented.contains(where: { $0.id == candidate.event.id }),
            !repaired.contains(candidate.event.id)
          else { continue }
          if let newestShown, watermark < Self.presentationCutoff(after: newestShown) {
            continue
          }
        }
        do {
          try unlockedAccess(candidate.scope, write: true) { state in
            state.presented =
              [PresentedMessage(
                id: candidate.event.id, createdAt: candidate.event.createdAt,
                watermark: watermark)] + (state.presented ?? [])
          }
        } catch BuzzNotificationCacheError.revoked {
          continue
        } catch BuzzNotificationCacheError.keyUnavailable {
          keyUnavailable(candidate.scope)
          continue
        } catch {
          NSLog("Notification dedupe not recorded: %@", String(describing: error))
        }
        return index
      }
      return nil
    }
  }

  /// Pairs each of `placeholders`, oldest first, with the oldest of `candidates` that
  /// may be the message it stands for, records the pairings and returns them in that
  /// order. A push carries no event reference, so a generic notification can't be
  /// matched to its own message; a message qualifies when it:
  ///
  /// - comes from a community the placeholder may stand for a message in,
  /// - was created within ``repairWindow(receivedAt:)`` of the placeholder,
  /// - has not been shown or paired with another placeholder, and
  /// - is newer than anything retention has dropped, and than the replacement of a
  ///   store that could not be read, so it is known not to have been.
  ///
  /// A placeholder paired by an earlier call keeps its message: the pairing is
  /// returned again while the message is among `candidates`, and the placeholder is
  /// never given a different one. Two runs repairing the same placeholders therefore
  /// agree, and a run that stopped before posting is finished by the next one the
  /// message is offered to. A run it is not offered to reports the pairing as
  /// unoffered, with the message's community, so the caller can tell a relay that
  /// failed from a message that is gone.
  ///
  /// `scopes` are the current communities, so a pairing is found even when its
  /// community offers no candidates this time. `unavailable` are communities whose
  /// stores can't be read for now, as while their key can't be. A store whose key
  /// stops being readable after the caller listed those is unreadable in the same
  /// way: it fails with `keyUnavailable`, not `revoked`. One lock covers the whole
  /// selection.
  ///
  /// Unlike ``claimFirstUnpresented(_:scopes:keyUnavailable:)``, storage that can't
  /// be read or written pairs nothing: the placeholder is still showing, and a message posted
  /// without a record could be posted again for another placeholder. A placeholder
  /// that no readable store has paired is undecided while a store it may be paired in
  /// can't be read, even when another community offers it a message, since it would
  /// otherwise be given a second one. A placeholder whose pairing can't be recorded
  /// is undecided too, as is every placeholder left once `limit` pairings have been
  /// returned.
  public func claimRepairs(
    for placeholders: [BuzzNotificationRepairPlaceholder],
    from candidates: [(event: VerifiedNostrEvent, scope: BuzzNotificationCacheScope)],
    scopes: [BuzzNotificationCacheScope],
    unavailable: Set<String> = [],
    limit: Int = .max
  ) throws -> BuzzNotificationRepairClaim {
    guard !placeholders.isEmpty else {
      return BuzzNotificationRepairClaim(pairings: [], undecided: [])
    }
    return try locked {
      let known = scopes + candidates.map(\.scope)
      let ledgers = unlockedLedgers(known)
      func ledger(_ scope: BuzzNotificationCacheScope) -> Ledger? {
        ledgers[scope.directoryName].flatMap { try? $0.get() }
      }
      // A revoked community has nothing to offer; any other failure, a key that
      // can't be read for now among them, hides what its store says was shown and
      // paired.
      let unreadable = unavailable.union(
        known.filter {
          switch ledgers[$0.directoryName] {
          case .failure(BuzzNotificationCacheError.revoked), .success, nil: return false
          case .failure: return true
          }
        }.map(\.communityID))
      let scopeIn = Dictionary(
        known.map { ($0.directoryName, $0) }, uniquingKeysWith: { first, _ in first })
      var existing: [String: (message: RepairedMessage, scope: BuzzNotificationCacheScope)] = [:]
      var taken: Set<String> = []
      for (directory, result) in ledgers.sorted(by: { $0.key < $1.key }) {
        for entry in (try? result.get().repaired) ?? [] {
          if existing[entry.placeholder] == nil, let scope = scopeIn[directory] {
            existing[entry.placeholder] = (entry, scope)
          }
          taken.insert(entry.id)
        }
      }
      let oldestFirst = candidates.enumerated().sorted {
        $0.element.event.createdAt == $1.element.event.createdAt
          ? $0.element.event.id < $1.element.event.id
          : $0.element.event.createdAt < $1.element.event.createdAt
      }
      var listed: Set<String> = []
      let outstanding = placeholders.filter { listed.insert($0.identifier).inserted }.sorted {
        $0.marker.receivedAt == $1.marker.receivedAt
          ? $0.identifier < $1.identifier : $0.marker.receivedAt < $1.marker.receivedAt
      }
      var pairings: [BuzzNotificationRepairPairing] = []
      var undecided: Set<String> = []
      var unoffered: [BuzzNotificationUnofferedRepair] = []
      var unrecorded: [String: (scope: BuzzNotificationCacheScope, entries: [RepairedMessage])] =
        [:]
      for placeholder in outstanding {
        if let pairing = existing[placeholder.identifier] {
          guard
            let match = oldestFirst.first(where: {
              $0.element.event.id == pairing.message.id
                && $0.element.scope.directoryName == pairing.scope.directoryName
            })
          else {
            unoffered.append(
              BuzzNotificationUnofferedRepair(
                placeholderIdentifier: placeholder.identifier,
                communityID: pairing.scope.communityID, createdAt: pairing.message.createdAt))
            continue
          }
          if pairings.count < limit {
            pairings.append(
              BuzzNotificationRepairPairing(
                placeholderIdentifier: placeholder.identifier, candidate: match.offset))
          } else {
            undecided.insert(placeholder.identifier)
          }
          continue
        }
        // A store that can't be read may hold this placeholder's pairing, and says
        // nothing of what it has shown.
        guard pairings.count < limit,
          !unreadable.contains(where: placeholder.marker.mayStandFor(messageIn:))
        else {
          undecided.insert(placeholder.identifier)
          continue
        }
        guard let window = Self.repairWindow(receivedAt: placeholder.marker.receivedAt),
          let match = oldestFirst.first(where: { candidate in
            let event = candidate.element.event
            guard window.contains(event.createdAt), !taken.contains(event.id),
              placeholder.marker.mayStandFor(messageIn: candidate.element.scope.communityID),
              let ledger = ledger(candidate.element.scope)
            else { return false }
            return event.createdAt > ledger.forgottenThrough ?? .min
              && !ledger.presented.contains { $0.id == event.id }
          })
        else { continue }
        let event = match.element.event
        taken.insert(event.id)
        unrecorded[match.element.scope.directoryName, default: (match.element.scope, [])]
          .entries.append(
            RepairedMessage(
              placeholder: placeholder.identifier, id: event.id, createdAt: event.createdAt))
        pairings.append(
          BuzzNotificationRepairPairing(
            placeholderIdentifier: placeholder.identifier, candidate: match.offset))
      }
      for (scope, entries) in unrecorded.values {
        do {
          try unlockedAccess(scope, write: true) { state in
            state.repaired = entries.reversed() + (state.repaired ?? [])
          }
        } catch {
          NSLog("Notification repair not recorded: %@", String(describing: error))
          undecided.formUnion(entries.map(\.placeholder))
        }
      }
      return BuzzNotificationRepairClaim(
        pairings: pairings.filter { !undecided.contains($0.placeholderIdentifier) },
        undecided: undecided, unoffered: unoffered)
    }
  }

  /// Reads each scope's shown and repaired messages once, for a caller that holds the
  /// lock. Keyed by ``BuzzNotificationCacheScope/directoryName``.
  private func unlockedLedgers(
    _ scopes: [BuzzNotificationCacheScope]
  ) -> [String: Result<Ledger, Error>] {
    var ledgers: [String: Result<Ledger, Error>] = [:]
    for scope in scopes where ledgers[scope.directoryName] == nil {
      ledgers[scope.directoryName] = Result {
        try unlockedAccess(scope) { state in
          Ledger(
            presented: state.presented ?? [], repaired: state.repaired ?? [],
            forgottenThrough: state.forgottenThrough)
        }
      }
    }
    return ledgers
  }

  /// How long a saved answer to the repair's request is used. After that its
  /// community is asked again, so a relay that was behind when it answered, or has
  /// had a message deleted since, is not believed for longer.
  public static let repairAnswerLifetime: TimeInterval = 60 * 60
  /// The most one saved answer's file may hold: what its request may return.
  static let maximumRepairAnswerBytes = BuzzPushNotificationResolver.maximumRepairResponseBytes

  /// Saves `events`, what `scope`'s relay returned to a repair's request that
  /// covered `placeholders`, in place of whatever was saved for `scope`. An answer
  /// with no events is saved too: it says the relay has nothing for them.
  ///
  /// Nothing is saved, and nothing thrown, while an age restriction holds or when
  /// the cache was given nowhere to save. An answer whose file would be larger than
  /// ``maximumRepairAnswerBytes`` is not saved and throws.
  ///
  /// The cache's lock is not taken here or in the two functions below. A saved
  /// answer is one file, replaced whole and never read to be changed, so nothing
  /// needs to be kept from another run between a read and a write, and a push's own
  /// claim never waits on this.
  public func saveRepairAnswer(
    _ events: [VerifiedNostrEvent], covering placeholders: Set<String>,
    scope: BuzzNotificationCacheScope
  ) throws {
    guard let directory = repairAnswerRoot() else { return }
    try requireCurrent(scope)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    let data = try encoder.encode(
      SavedRepairAnswer(
        savedAt: Int(now().timeIntervalSince1970.rounded(.down)),
        placeholders: placeholders.sorted(), events: events))
    guard data.count <= Self.maximumRepairAnswerBytes else {
      throw BuzzNotificationCacheError.oversizedRecord
    }
    let file = directory.appendingPathComponent(
      BuzzNotificationStorage.repairAnswerFileName(scope))
    var failure: Error?
    // The app's age-restriction purge deletes these files once no hand-off is in
    // flight, so a write inside one is either finished before the purge or refused.
    _ = ifAllowed {
      do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // The app group's container is backed up, unlike the Caches directory the
        // cache's stores are in.
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var backedUp = directory
        try? backedUp.setResourceValues(excluded)
        // The protection the cache's stores have, which is the default one, and that
        // the account snapshot in this container is given by name: readable once the
        // device has been unlocked after a restart, since a push arrives while it
        // is locked. Named here so the file never has another, even briefly.
        try data.write(
          to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
      } catch {
        failure = error
      }
    }
    do {
      if let failure { throw failure }
      // The app replaces the snapshot before it removes a signed-out community's
      // answer, so a write that came after that removal is found here.
      try requireCurrent(scope)
    } catch {
      try? FileManager.default.removeItem(at: file)
      throw error
    }
  }

  /// The answers saved for `scopes`, by community, for those that have one a pass
  /// may use. None is returned while an age restriction holds.
  ///
  /// A file that can't be read, is larger than ``maximumRepairAnswerBytes``, was
  /// saved ``repairAnswerLifetime`` ago or longer, or carries a time later than now
  /// is deleted and reads as no answer, and so does the file of a revoked scope. One
  /// whose key can't be read for now is kept and not returned.
  public func repairAnswers(
    for scopes: [BuzzNotificationCacheScope]
  ) -> [String: BuzzNotificationRepairAnswer] {
    guard let directory = repairAnswerRoot() else { return [:] }
    var answers: [String: BuzzNotificationRepairAnswer] = [:]
    let allowed = ifAllowed {
      for scope in scopes {
        let file = directory.appendingPathComponent(
          BuzzNotificationStorage.repairAnswerFileName(scope))
        // Usually nothing is saved, and then no key is read to find that out.
        guard FileManager.default.fileExists(atPath: file.path) else { continue }
        switch standing(scope) {
        case .keyUnavailable: continue
        case .revoked:
          try? FileManager.default.removeItem(at: file)
          continue
        case .current: break
        }
        let latest = Int(now().timeIntervalSince1970.rounded(.down))
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
          size <= Self.maximumRepairAnswerBytes,
          let saved = try? JSONDecoder().decode(
            SavedRepairAnswer.self, from: Data(contentsOf: file)),
          saved.version == 1, saved.savedAt <= latest,
          TimeInterval(latest - saved.savedAt) < Self.repairAnswerLifetime
        else {
          try? FileManager.default.removeItem(at: file)
          continue
        }
        guard standing(scope) == .current else { continue }
        answers[scope.communityID] = BuzzNotificationRepairAnswer(
          covers: Set(saved.placeholders), events: saved.events)
      }
    }
    return allowed ? answers : [:]
  }

  /// Deletes every saved answer but those of `scopes`: the ones no delivered generic
  /// notification may be replaced from any more. While an age restriction holds all
  /// of them are deleted.
  public func removeRepairAnswers(keeping scopes: [BuzzNotificationCacheScope]) {
    guard let directory = repairAnswerRoot() else { return }
    let restricted = !ifAllowed {}
    do {
      try BuzzNotificationStorage.removeRepairAnswers(
        in: directory, keeping: restricted ? [] : scopes)
    } catch {
      NSLog("Saved repair answers not removed: %@", String(describing: error))
    }
  }

  /// Deletes abandoned sign-ins on the extension's next execution, with the answers
  /// saved for them.
  public func removeRevokedScopes(keeping scopes: [BuzzNotificationCacheScope]) throws {
    if let directory = repairAnswerRoot() {
      // Outside the lock, and whether or not the lock can be had.
      do {
        try BuzzNotificationStorage.removeRepairAnswers(in: directory, keeping: scopes)
      } catch {
        NSLog("Saved repair answers not removed: %@", String(describing: error))
      }
    }
    try locked {
      let retained = Set(scopes.map(\.directoryName))
      for url in try FileManager.default.contentsOfDirectory(
        at: root, includingPropertiesForKeys: [.isDirectoryKey]
      ) where url.lastPathComponent != "cache.lock" {
        guard !retained.contains(url.lastPathComponent) else { continue }
        try FileManager.default.removeItem(at: url)
      }
    }
  }

  /// Normalized source from a verified profile. Missing or empty picture means removal.
  static func picture(_ event: VerifiedNostrEvent) -> String? {
    guard let data = event.content.data(using: .utf8),
      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return nil }
    return BuzzNotificationAvatarLoader.normalizedSource(object["picture"] as? String)
  }

  private static func removesPicture(_ event: VerifiedNostrEvent) -> Bool {
    guard let data = event.content.data(using: .utf8),
      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return false }
    guard let value = object["picture"], !(value is NSNull) else { return true }
    guard let value = value as? String else { return false }
    return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private static func identifier(_ event: VerifiedNostrEvent) -> String? {
    event.kind == 0 ? nil : event.tags.first { $0.count > 1 && $0[0] == "d" }?[1]
  }

  private func access<T>(
    _ scope: BuzzNotificationCacheScope, write: Bool = false,
    _ operation: (inout State) throws -> T
  ) throws -> T {
    try locked { try unlockedAccess(scope, write: write, operation) }
  }

  /// ``access(_:write:_:)`` for a caller that already holds the lock.
  private func unlockedAccess<T>(
    _ scope: BuzzNotificationCacheScope, write: Bool = false,
    _ operation: (inout State) throws -> T
  ) throws -> T {
    try requireCurrent(scope)
    let directory = root.appendingPathComponent(scope.directoryName, isDirectory: true)
    let file = directory.appendingPathComponent("metadata.json")
    var state = State()
    if FileManager.default.fileExists(atPath: file.path) {
      let attributes = try file.resourceValues(forKeys: [.fileSizeKey])
      guard let size = attributes.fileSize, size <= Self.maximumBytes else {
        try replaceUnreadableStore(at: file)
        throw BuzzNotificationCacheError.corruptStore
      }
      do {
        state = try JSONDecoder().decode(State.self, from: Data(contentsOf: file))
      } catch {
        try replaceUnreadableStore(at: file)
        throw BuzzNotificationCacheError.corruptStore
      }
      guard state.version == 1 else {
        try replaceUnreadableStore(at: file)
        throw BuzzNotificationCacheError.corruptStore
      }
      // A store written before repairs existed dropped every shown message older
      // than the reorder window and kept no record of doing so.
      if state.forgottenThrough == nil, let newest = state.presented?.map(\.watermark).max() {
        state.forgottenThrough = max(Self.presentationCutoff(after: newest), .min + 1) - 1
      }
    }
    let result = try operation(&state)
    try requireCurrent(scope)
    if write {
      state.metadata = Array(state.metadata.sorted { $0.checkedAt > $1.checkedAt }.prefix(512))
      state.avatars = Array(state.avatars.sorted { $0.savedAt > $1.savedAt }.prefix(128))
      let profileAuthors = Set(
        state.metadata.filter { $0.event.kind == 0 }.map { $0.event.pubkey })
      state.avatarRequests = state.avatarRequests?.filter { profileAuthors.contains($0.key) }
      var dropped: [Int] = []
      if let presented = state.presented {
        // Kept by count, not age. A push never shows a message older than the reorder
        // window, but a repair reaches back further and has to tell a message that was
        // shown from one that never was. A future-dated entry stays while the relay
        // may still rank it first.
        // Entries are newest claim first, so ties keep the most recent claims.
        let current = Array(presented.enumerated())
        func newestIDs(by key: (PresentedMessage) -> Int) -> [String] {
          current.sorted {
            key($0.element) == key($1.element)
              ? $0.offset < $1.offset : key($0.element) > key($1.element)
          }.prefix(Self.maximumPresentedMessages).map(\.element.id)
        }
        let retained = Set(newestIDs(by: \.watermark)).union(newestIDs(by: \.createdAt))
        state.presented = presented.filter { retained.contains($0.id) }
        dropped += presented.filter { !retained.contains($0.id) }.map(\.createdAt)
      }
      if let repaired = state.repaired {
        // Entries are newest pairing first, so ties keep the most recent pairings.
        let retained = Set(
          repaired.enumerated().sorted {
            $0.element.createdAt == $1.element.createdAt
              ? $0.offset < $1.offset : $0.element.createdAt > $1.element.createdAt
          }.prefix(Self.maximumRepairedMessages).map(\.offset))
        let current = Array(repaired.enumerated())
        state.repaired = current.filter { retained.contains($0.offset) }.map(\.element)
        dropped += current.filter { !retained.contains($0.offset) }.map(\.element.createdAt)
      }
      if state.presented != nil || state.repaired != nil {
        state.forgottenThrough = max(state.forgottenThrough ?? .min, dropped.max() ?? .min)
      }
      let encoder = JSONEncoder()
      var data = try encoder.encode(state)
      while data.count > Self.maximumBytes {
        if !state.avatars.isEmpty {
          state.avatars.removeLast()
        } else if !state.metadata.isEmpty {
          state.metadata.removeLast()
        } else {
          throw BuzzNotificationCacheError.oversizedRecord
        }
        data = try encoder.encode(state)
      }
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try data.write(to: file, options: .atomic)
    }
    return result
  }

  /// Throws unless `scope`'s store may be used right now. A key that can't be read
  /// for now is not a revoked scope: callers that treat a revoked store as having
  /// nothing to offer must not treat this one so.
  private func requireCurrent(_ scope: BuzzNotificationCacheScope) throws {
    switch standing(scope) {
    case .current: return
    case .revoked: throw BuzzNotificationCacheError.revoked
    case .keyUnavailable: throw BuzzNotificationCacheError.keyUnavailable
    }
  }

  /// Replaces a store that can't be used with an empty one that says its history is
  /// lost. What the old store recorded as shown or paired is unknown, so the new one
  /// has forgotten everything through now, and a repair pairs nothing created by
  /// then. When the new store can't be written the old one is removed instead, which
  /// leaves no such record.
  private func replaceUnreadableStore(at file: URL) throws {
    var state = State()
    state.forgottenThrough = Int(now().timeIntervalSince1970)
    do {
      try JSONEncoder().encode(state).write(to: file, options: .atomic)
    } catch {
      try FileManager.default.removeItem(at: file)
    }
  }

  private func locked<T>(_ operation: () throws -> T) throws -> T {
    Self.processLock.lock()
    defer { Self.processLock.unlock() }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let descriptor = open(root.appendingPathComponent("cache.lock").path, O_CREAT | O_RDWR, 0o600)
    guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    defer { close(descriptor) }
    guard flock(descriptor, LOCK_EX) == 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    defer { flock(descriptor, LOCK_UN) }
    return try operation()
  }
}
