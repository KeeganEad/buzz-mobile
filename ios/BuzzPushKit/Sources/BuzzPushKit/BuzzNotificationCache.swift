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

/// Failures callers must report; revoked accounts must never use stale cache results.
public enum BuzzNotificationCacheError: Error {
  case revoked, invalidRecord, oversizedRecord, corruptStore
  /// The write's commit check said no: the claim it would record no longer holds.
  case withdrawn
  /// The cache stayed locked past the caller's deadline, so nothing was read or written.
  case busy
}

/// Extension-owned metadata storage. Each operation reads current disk state under
/// a process lock and publishes one complete snapshot with an atomic replacement.
/// Image HTTP response storage remains URLCache's responsibility.
public final class BuzzNotificationCache: @unchecked Sendable {
  public static let maximumBytes = 8 * 1024 * 1024
  public static let maximumAvatarBytes = 256 * 1024
  private static let processLock = NSLock()
  /// The group stage's own lock (see ``GroupState``), never taken with ``processLock``
  /// held, so its writes never hold up an ordinary claim or presentation.
  private static let groupProcessLock = NSLock()
  private static let lockFiles: Set<String> = ["cache.lock", "groups.lock"]
  private let root: URL
  private let now: () -> Date
  private let isCurrent: (BuzzNotificationCacheScope) -> Bool

  private struct State: Codable {
    var version = 1
    var metadata: [BuzzNotificationMetadata] = []
    var avatars: [BuzzNotificationAvatar] = []
    var avatarRequests: [String: String]?
    /// Messages already shown in a notification, newest first. Optional so stores
    /// written before it existed still decode.
    var presented: [PresentedMessage]?
  }

  /// What only group mention reads use, kept in its own file (`groups.json`) under its
  /// own lock, apart from the shown messages, presentation and avatars every push uses.
  private struct GroupState: Codable {
    var version = 1
    /// The first time this extension resolved a push for the scope, less the reorder
    /// window: no shown message moves it. Group mention reads use it when the app
    /// didn't say when push was turned on.
    var floor: Int?
    /// The viewer's groups as group mention reads last found them, so the next
    /// reads only the notices since then.
    var memory: GroupMemory?
    /// Group mentions judged not to notify, newest first, kept only so later pushes
    /// read no rosters for them: never shown, and no progress of any read.
    var quiet: [QuietMessage]?
  }

  private struct QuietMessage: Codable {
    let id: String
    let createdAt: Int
  }

  /// Largest group state kept; a larger file is discarded.
  static let maximumGroupStateBytes = 256 * 1024

  /// The viewer's groups (`joined`, each with the time it joined) as of `asOf`,
  /// from notices the relay signed with `key`.
  public struct GroupMemory: Codable, Equatable, Sendable {
    public let key: String
    public let asOf: Int
    public let joined: [String: Int]

    public init(key: String, asOf: Int, joined: [String: Int]) {
      self.key = key
      self.asOf = asOf
      self.joined = joined
    }
  }

  private struct PresentedMessage: Codable {
    let id: String
    /// The event's own `created_at`. Retention follows it, so an entry stays while the
    /// relay still ranks the event among the newest results.
    let createdAt: Int
    /// `createdAt` capped at the time it was shown, so a future-dated event can't hold
    /// back later messages.
    let watermark: Int
    /// True for a group mention, whose newest one is where group reads continue
    /// from. Nil for any other.
    var group: Bool? = nil
    var isGroup: Bool { group == true }
    /// Set only by development builds that kept group mentions judged quiet here.
    /// Such an entry was never shown, so it is dropped when read.
    var quiet: Bool? = nil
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

  public init(
    directory: URL,
    now: @escaping () -> Date = Date.init,
    isCurrent: @escaping (BuzzNotificationCacheScope) -> Bool
  ) {
    root = directory
    self.now = now
    self.isCurrent = isCurrent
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

  /// Claims the first of `candidates`, newest first, that hasn't been shown and isn't
  /// older than the newest message shown in any of `scopes` by more than
  /// ``presentationReorderWindow``, and returns its index. A push carries no event
  /// reference, so without this every push whose own event isn't the newest match would
  /// repeat the same message. One lock covers the whole selection, so concurrent pushes
  /// can't claim against a stale view, and only a claim writes. A revoked scope is
  /// skipped. Broken storage must not hide messages, so a candidate whose store can't
  /// be read or written is returned without being recorded.
  ///
  /// `groupMentions` candidates have already been bounded by ``groupStart(scope:)``, so
  /// they are held only to what was shown, not to the reorder window of other messages,
  /// which is measured against those messages alone; an event shown either way is never
  /// shown again, since the shown entries are one set kept for
  /// ``retentionSeconds``. A candidate is recorded only through `commit`, which runs under the
  /// lock as the very last step, after every other check, and is given the write
  /// itself: it writes only while the claim still holds (the wake not cancelled, its
  /// session current) and says whether it did, so a wake invalidated at any point
  /// before claims nothing.
  ///
  /// With a `deadline`, a cache another writer holds past it throws ``BuzzNotificationCacheError/busy``
  /// and claims nothing.
  public func claimFirstUnpresented(
    _ candidates: [(event: VerifiedNostrEvent, scope: BuzzNotificationCacheScope)],
    scopes: [BuzzNotificationCacheScope],
    groupMentions: Bool = false,
    deadline: DispatchTime? = nil,
    expired: (() -> Bool)? = nil,
    commit: @escaping (Int, () throws -> Void) throws -> Bool = { _, write in
      try write()
      return true
    }
  ) throws -> Int? {
    // Whether the claim's time is up: `expired` when the caller gives one,
    // otherwise whether `deadline` has passed.
    func isExpired() -> Bool {
      if let expired { return expired() }
      return deadline.map { DispatchTime.now() >= $0 } ?? false
    }
    return try locked(until: deadline) {
      var shown: [String: Result<[PresentedMessage], Error>] = [:]
      func presented(_ scope: BuzzNotificationCacheScope) -> Result<[PresentedMessage], Error> {
        if let cached = shown[scope.directoryName] { return cached }
        let result = Result { try unlockedAccess(scope) { $0.presented ?? [] } }
        shown[scope.directoryName] = result
        return result
      }
      let newestShown =
        groupMentions
        ? nil
        : (scopes + candidates.map(\.scope))
          .compactMap { scope in
            try? presented(scope).get().filter { !$0.isGroup }.map(\.watermark).max()
          }.max()
      let now = Int(now().timeIntervalSince1970)
      for (index, candidate) in candidates.enumerated() {
        // Past the deadline the whole scan ends, so the lock ordinary claims
        // need isn't held for the rest.
        if isExpired() { return nil }
        let watermark = min(candidate.event.createdAt, now)
        switch presented(candidate.scope) {
        case .failure(BuzzNotificationCacheError.revoked):
          continue
        case .failure(let error):
          NSLog("Notification dedupe unavailable: %@", String(describing: error))
          // Unreadable storage returns the candidate undeduped, but not once
          // the claim's time is up: nothing may be presented after it.
          if isExpired() { return nil }
          return index
        case .success(let entries):
          guard !entries.contains(where: { $0.id == candidate.event.id }) else { continue }
          if let newestShown, watermark < Self.presentationCutoff(after: newestShown) {
            continue
          }
        }
        // Nor is a write prepared (another decode and encode) once it is up.
        if isExpired() { return nil }
        do {
          try unlockedAccess(
            candidate.scope, write: true, commit: { write in try commit(index, write) }
          ) { state in
            state.presented =
              [PresentedMessage(
                id: candidate.event.id, createdAt: candidate.event.createdAt,
                watermark: watermark, group: groupMentions ? true : nil)]
              + (state.presented ?? [])
          }
        } catch BuzzNotificationCacheError.revoked {
          continue
        } catch BuzzNotificationCacheError.withdrawn {
          continue
        } catch {
          NSLog("Notification dedupe not recorded: %@", String(describing: error))
          // Returned undeduped only with time left, as for a failed read.
          if isExpired() { return nil }
        }
        return index
      }
      return nil
    }
  }

  /// Whether `event` is already presented in `scope`. A read only: it records
  /// nothing, and a store that can't be read answers false.
  public func isPresented(_ event: VerifiedNostrEvent, scope: BuzzNotificationCacheScope) -> Bool {
    (try? access(scope) { $0.presented ?? [] })?.contains { $0.id == event.id } ?? false
  }

  /// What a group mention read needs from `scope`: where it starts (the later of the
  /// floor and the newest group mention shown less the reorder window; the floor is
  /// `enabledAt`, when the app turned push on, if it gave one, and the scope's own
  /// otherwise), the viewer's groups remembered with the relay key `key`, and the ids
  /// already shown or judged quiet. One read of the shown messages, then one of the
  /// group state, never both locks at once. Anything dated after now, written while
  /// the clock ran fast, counts for nothing. A store that can't be read gives none of
  /// what it holds.
  public func groupRead(
    scope: BuzzNotificationCacheScope, key: String, enabledAt: Int?
  ) -> (start: Int?, memory: GroupMemory?, presented: Set<String>) {
    let now = Int(now().timeIntervalSince1970)
    func valid(_ time: Int?) -> Int? { time.flatMap { $0 <= now ? $0 : nil } }
    // Without the shared lock, so it never holds up an ordinary claim: every
    // write replaces the file whole, and a stale view only costs a group
    // candidate, which the group claim, under the lock, checks again.
    let shown = presentedWithoutLock(scope).map { presented in
      (
        // One written while the clock ran fast counts for nothing here; its
        // id still dedupes.
        newest: presented.filter { $0.isGroup && $0.watermark <= now }.map(\.watermark).max(),
        ids: Set(presented.map(\.id))
      )
    }
    let group = try? groupAccess(scope) { $0 }
    let floor = valid(enabledAt) ?? valid(group?.floor)
    let start = [floor, shown?.newest.map(Self.presentationCutoff(after:))].compactMap { $0 }.max()
    let memory = group?.memory.flatMap { $0.key == key && $0.asOf <= now ? $0 : nil }
    let quiet = Set((group?.quiet ?? []).map(\.id))
    return (start, memory, (shown?.ids ?? []).union(quiet))
  }

  /// `scope`'s shown entries as last written, read without the lock: nil when the
  /// sign-in isn't current or the file can't be read. Nothing is repaired here;
  /// that is for a locked access.
  private func presentedWithoutLock(_ scope: BuzzNotificationCacheScope) -> [PresentedMessage]? {
    guard isCurrent(scope) else { return nil }
    let file = root.appendingPathComponent(scope.directoryName, isDirectory: true)
      .appendingPathComponent("metadata.json")
    guard FileManager.default.fileExists(atPath: file.path) else { return [] }
    guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
      size <= Self.maximumBytes,
      let state = try? JSONDecoder().decode(State.self, from: Data(contentsOf: file)),
      state.version == 1
    else { return nil }
    return (state.presented ?? []).filter { $0.quiet != true }
  }

  /// Where group mention reads for `scope` start; see ``groupRead(scope:key:enabledAt:)``.
  public func groupStart(scope: BuzzNotificationCacheScope, enabledAt: Int?) -> Int? {
    groupRead(scope: scope, key: "", enabledAt: enabledAt).start
  }

  /// The viewer's groups remembered for `scope` with the relay key `key`; nil when none
  /// were, for another key, or dated after now. The scope is the sign-in, so another
  /// viewer never inherits them.
  public func groupMemory(scope: BuzzNotificationCacheScope, key: String) -> GroupMemory? {
    groupRead(scope: scope, key: key, enabledAt: nil).memory
  }

  /// Saves `memory` for `scope`. A store that can't be written forgets it.
  public func saveGroupMemory(_ memory: GroupMemory, scope: BuzzNotificationCacheScope) {
    _ = try? groupAccess(scope, write: true) { $0.memory = memory }
  }

  /// Remembers `events`, group mentions judged not to notify, so later group reads
  /// read no rosters for them (``groupRead(scope:key:enabledAt:)`` lists them). They
  /// were never shown, so no other read is affected. A store that can't be written
  /// forgets them.
  public func rememberQuiet(_ events: [VerifiedNostrEvent], scope: BuzzNotificationCacheScope) {
    _ = try? groupAccess(scope, write: true) { state in
      let known = Set((state.quiet ?? []).map(\.id))
      state.quiet =
        events.filter { !known.contains($0.id) }.map {
          QuietMessage(id: $0.id, createdAt: $0.createdAt)
        } + (state.quiet ?? [])
    }
  }

  /// How long a shown entry is kept: the longest look-back any read has, which is how
  /// long the relay keeps a wake deliverable (`EVENT_USEFUL_SECS` in its push runtime).
  public static let retentionSeconds = 3600

  /// Records each of `scopes`' fallback floor, the first time it is seen, as now less
  /// the reorder window. A floor dated after now, written while the clock ran fast,
  /// is replaced. A scope that can't be written gets none.
  public func recordFloors(_ scopes: [BuzzNotificationCacheScope]) {
    let now = Int(now().timeIntervalSince1970)
    for scope in scopes {
      _ = try? groupAccess(scope, write: true) { state in
        if let floor = state.floor, floor <= now { return }
        state.floor = Self.presentationCutoff(after: now)
      }
    }
  }

  /// Deletes abandoned sign-ins on the extension's next execution.
  public func removeRevokedScopes(keeping scopes: [BuzzNotificationCacheScope]) throws {
    try locked {
      let retained = Set(scopes.map(\.directoryName))
      for url in try FileManager.default.contentsOfDirectory(
        at: root, includingPropertiesForKeys: [.isDirectoryKey]
      ) where !Self.lockFiles.contains(url.lastPathComponent) {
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

  /// ``access(_:write:_:)`` for a caller that already holds the lock. A `commit`
  /// is given the final write, and throws `withdrawn` unless it ran it.
  private func unlockedAccess<T>(
    _ scope: BuzzNotificationCacheScope, write: Bool = false,
    commit: (() throws -> Void) throws -> Bool = { publish in
      try publish()
      return true
    },
    _ operation: (inout State) throws -> T
  ) throws -> T {
    guard isCurrent(scope) else { throw BuzzNotificationCacheError.revoked }
    let directory = root.appendingPathComponent(scope.directoryName, isDirectory: true)
    let file = directory.appendingPathComponent("metadata.json")
    var state = State()
    if FileManager.default.fileExists(atPath: file.path) {
      let attributes = try file.resourceValues(forKeys: [.fileSizeKey])
      guard let size = attributes.fileSize, size <= Self.maximumBytes else {
        try FileManager.default.removeItem(at: file)
        throw BuzzNotificationCacheError.corruptStore
      }
      do {
        state = try JSONDecoder().decode(State.self, from: Data(contentsOf: file))
      } catch {
        try FileManager.default.removeItem(at: file)
        throw BuzzNotificationCacheError.corruptStore
      }
      guard state.version == 1 else {
        try FileManager.default.removeItem(at: file)
        throw BuzzNotificationCacheError.corruptStore
      }
      state.presented = state.presented?.filter { $0.quiet != true }
    }
    let result = try operation(&state)
    guard isCurrent(scope) else { throw BuzzNotificationCacheError.revoked }
    if write {
      state.metadata = Array(state.metadata.sorted { $0.checkedAt > $1.checkedAt }.prefix(512))
      state.avatars = Array(state.avatars.sorted { $0.savedAt > $1.savedAt }.prefix(128))
      let profileAuthors = Set(
        state.metadata.filter { $0.event.kind == 0 }.map { $0.event.pubkey })
      state.avatarRequests = state.avatarRequests?.filter { profileAuthors.contains($0.key) }
      if let presented = state.presented {
        // The age check rejects anything older than the window, so those entries can
        // go, unless a group mention read can still reach them: one set of shown
        // entries serves both reads, and lasts as long as the longest look-back. A
        // future-dated entry stays while the relay may still rank it first.
        // With no ordinary entry, only the group reads' look-back bounds them.
        let cutoff = min(
          presented.filter { !$0.isGroup }.map(\.watermark).max()
            .map(Self.presentationCutoff(after:)) ?? .max,
          Int(now().timeIntervalSince1970) - Self.retentionSeconds)
        // Entries are newest claim first, so ties keep the most recent claims.
        let current = Array(presented.filter { $0.createdAt >= cutoff }.enumerated())
        // Each kind keeps its own newest entries, so group mentions never push the
        // ordinary messages' newest out, nor the other way round.
        func newestIDs(by key: (PresentedMessage) -> Int, group: Bool) -> [String] {
          current.filter { $0.element.isGroup == group }.sorted {
            key($0.element) == key($1.element)
              ? $0.offset < $1.offset : key($0.element) > key($1.element)
          }.prefix(Self.maximumPresentedMessages).map(\.element.id)
        }
        let retained = Set(
          [false, true].flatMap { group in
            newestIDs(by: \.watermark, group: group) + newestIDs(by: \.createdAt, group: group)
          })
        state.presented = current.map(\.element).filter { retained.contains($0.id) }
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
      let publish = {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
      }
      guard try commit(publish) else { throw BuzzNotificationCacheError.withdrawn }
    }
    return result
  }

  /// Reads, and with `write` replaces, `scope`'s group state, under the group lock
  /// only. Quiet entries no group read can reach any more are dropped, and the newest
  /// ``maximumPresentedMessages`` kept. A file that is unreadable or too large is
  /// discarded.
  private func groupAccess<T>(
    _ scope: BuzzNotificationCacheScope, write: Bool = false,
    _ operation: (inout GroupState) throws -> T
  ) throws -> T {
    try groupLocked {
      guard isCurrent(scope) else { throw BuzzNotificationCacheError.revoked }
      let directory = root.appendingPathComponent(scope.directoryName, isDirectory: true)
      let file = directory.appendingPathComponent("groups.json")
      var state = GroupState()
      if FileManager.default.fileExists(atPath: file.path) {
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize
        if let size, size <= Self.maximumGroupStateBytes,
          let decoded = try? JSONDecoder().decode(GroupState.self, from: Data(contentsOf: file)),
          decoded.version == 1
        {
          state = decoded
        } else {
          try FileManager.default.removeItem(at: file)
        }
      }
      let result = try operation(&state)
      guard write else { return result }
      let oldest = Int(now().timeIntervalSince1970) - Self.retentionSeconds
      state.quiet = state.quiet.map {
        Array($0.filter { $0.createdAt >= oldest }.prefix(Self.maximumPresentedMessages))
      }
      let data = try JSONEncoder().encode(state)
      guard data.count <= Self.maximumGroupStateBytes else {
        throw BuzzNotificationCacheError.oversizedRecord
      }
      guard isCurrent(scope) else { throw BuzzNotificationCacheError.revoked }
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try data.write(to: file, options: .atomic)
      // A removal of the sign-in that ran meanwhile, under the other lock, keeps its
      // directory gone.
      if !isCurrent(scope) {
        try? FileManager.default.removeItem(at: file)
        throw BuzzNotificationCacheError.revoked
      }
      return result
    }
  }

  private func groupLocked<T>(_ operation: () throws -> T) throws -> T {
    Self.groupProcessLock.lock()
    defer { Self.groupProcessLock.unlock() }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let descriptor = open(root.appendingPathComponent("groups.lock").path, O_CREAT | O_RDWR, 0o600)
    guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    defer { close(descriptor) }
    guard flock(descriptor, LOCK_EX) == 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    defer { flock(descriptor, LOCK_UN) }
    return try operation()
  }

  /// Runs `operation` holding the process lock and the cache's file lock. With a
  /// `deadline`, waits for them only until it, then throws ``BuzzNotificationCacheError/busy``.
  private func locked<T>(
    until deadline: DispatchTime? = nil, _ operation: () throws -> T
  ) throws -> T {
    func secondsLeft() -> TimeInterval {
      guard let deadline else { return .infinity }
      let now = DispatchTime.now().uptimeNanoseconds
      return deadline.uptimeNanoseconds > now
        ? TimeInterval(deadline.uptimeNanoseconds - now) / 1e9 : 0
    }
    if deadline == nil {
      Self.processLock.lock()
    } else if !Self.processLock.lock(before: Date(timeIntervalSinceNow: secondsLeft())) {
      throw BuzzNotificationCacheError.busy
    }
    defer { Self.processLock.unlock() }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let descriptor = open(root.appendingPathComponent("cache.lock").path, O_CREAT | O_RDWR, 0o600)
    guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    defer { close(descriptor) }
    if deadline == nil {
      guard flock(descriptor, LOCK_EX) == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }
    } else {
      // Another process (the app, or a second extension process) may hold it.
      while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
        let error = errno
        guard error == EWOULDBLOCK else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(error)) }
        guard secondsLeft() > 0 else { throw BuzzNotificationCacheError.busy }
        usleep(5_000)
      }
    }
    defer { flock(descriptor, LOCK_UN) }
    return try operation()
  }
}
