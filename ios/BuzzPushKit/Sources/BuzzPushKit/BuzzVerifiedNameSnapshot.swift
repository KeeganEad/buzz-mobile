import Foundation

/// Durable evidence and the labels eligible in the last committed frame. Keep
/// them in one record: a reader must not see a new window with an old fence.
struct BuzzVerifiedNameSnapshot: Codable {
  static let currentVersion = 1

  struct Head: Codable, Equatable {
    let id: String
    let createdAt: Int

    func outranks(_ other: Self) -> Bool {
      createdAt > other.createdAt || (createdAt == other.createdAt && id < other.id)
    }
  }

  struct Fence: Codable {
    let confirmedAtMilliseconds: Int64
    /// The best signed head, even if a later absence or frame made it ineligible.
    let head: Head?
  }

  struct Label: Codable {
    let name: String
    let confirmedAtMilliseconds: Int64
  }

  let version: Int
  let scope: BuzzNotificationCacheScope
  let authority: String?
  let authorityConfirmedAtMilliseconds: Int64
  /// Require new subject confirmation after a signer change or disable. Use
  /// the highest authority or subject time already seen, even if a reset's
  /// timestamp moved backwards or a prior signer returns after reopen.
  let authorityCutoffMilliseconds: Int64?
  private let fences: [String: [String: Fence]]
  private var eligible: [String: Label]

  var orderingCount: Int { fences.values.reduce(0) { $0 + $1.count } }

  /// The id of the head this record holds for `subject` under `signer`. Every
  /// head here passed the full signature check when its frame was admitted.
  func admittedHeadID(signer: String, subject: String) -> String? {
    fences[signer]?[subject]?.head?.id
  }

  /// Whether this record has any entry for `subject` under `signer`, a head or
  /// an absence. A subject without one needs room to be added.
  func hasRecord(signer: String, subject: String) -> Bool {
    fences[signer]?[subject] != nil
  }
  private var latestSubjectConfirmation: Int64 {
    fences.values.reduce(0) { floor, subjects in
      subjects.values.reduce(floor) { max($0, $1.confirmedAtMilliseconds) }
    }
  }

  /// This is eligibility in the stored window, not a notification lookup. A
  /// reader must separately enforce expiry and the live sign-in at delivery.
  func windowLabel(for pubkey: String) -> Label? { eligible[pubkey] }

  /// Rejecting an export tells us nothing about the relay. Keep every accepted
  /// fact and its clocks, but stop displaying labels from this window.
  func maskingDisplayWindow() -> Self? {
    guard !eligible.isEmpty else { return nil }
    var masked = self
    masked.eligible.removeAll()
    return masked
  }

  init(
    frame: BuzzVerifiedNameExport, scope: BuzzNotificationCacheScope,
    previous: Self?, maximumOrderingRecords: Int
  ) {
    version = Self.currentVersion
    self.scope = scope
    authority = frame.authority
    let sameAuthority = previous?.authority == frame.authority
    // Signer observations are serialized by the exporter. An intermediate
    // signer-only reset can be older than the current clock; don't sort it out
    // of the sequence. Use time as a floor for positive eligibility, not to
    // skip a real clear, and never move the floor backwards.
    if let previous, !sameAuthority || frame.authority == nil {
      authorityCutoffMilliseconds = [frame.authorityConfirmedAtMilliseconds,
        previous.authorityConfirmedAtMilliseconds, previous.authorityCutoffMilliseconds ?? 0,
        previous.latestSubjectConfirmation].max()
    } else {
      authorityCutoffMilliseconds = previous?.authorityCutoffMilliseconds
    }
    if let previous, sameAuthority {
      authorityConfirmedAtMilliseconds = max(previous.authorityConfirmedAtMilliseconds,
        frame.authorityConfirmedAtMilliseconds)
    } else {
      authorityConfirmedAtMilliseconds = frame.authorityConfirmedAtMilliseconds
    }

    var fences = previous?.fences ?? [:]
    var eligible: [String: Label] = [:]
    if let signer = frame.authority {
      var signerFences = fences.removeValue(forKey: signer) ?? [:]
      var count = previous?.orderingCount ?? 0
      for subject in frame.subjects {
        let old = signerFences[subject.pubkey]
        if old == nil {
          // Dropping the oldest fence would allow a stale head to come back.
          guard count < maximumOrderingRecords else { continue }
          count += 1
        }
        let oldLabel = sameAuthority ? previous?.eligible[subject.pubkey] : nil
        let update = Self.observe(subject, old: old, oldLabel: oldLabel,
          authorityCutoff: authorityCutoffMilliseconds)
        signerFences[subject.pubkey] = update.fence
        eligible[subject.pubkey] = update.label
      }
      if !signerFences.isEmpty { fences[signer] = signerFences }
      // A frame naming no one is no new window: the first discovery refresh
      // after a late receipt confirms the signer before any name. This
      // sign-in keeps the labels it holds until a frame names someone; each
      // still ages out on its own confirmation time.
      if frame.subjects.isEmpty, sameAuthority, let previous {
        eligible = previous.eligible
      }
    }
    self.fences = fences
    self.eligible = eligible
  }

  private static func observe(
    _ subject: BuzzVerifiedNameExport.Subject, old: Fence?, oldLabel: Label?,
    authorityCutoff: Int64?
  ) -> (fence: Fence, label: Label?) {
    let time = subject.confirmedAtMilliseconds
    let watermark = max(time, old?.confirmedAtMilliseconds ?? time)
    switch subject.evidence {
    case .absent:
      // Drop eligibility without rewinding the signed rank or clock. Only a
      // clean absence advances the clock without also carrying a signed head.
      return (Fence(confirmedAtMilliseconds: watermark, head: old?.head), nil)
    case .head(let id, let createdAt, let name):
      let head = Head(id: id, createdAt: createdAt)
      if let old, let prior = old.head, head != prior, !head.outranks(prior) {
        return (old, nil)
      }
      let fence = Fence(confirmedAtMilliseconds: watermark, head: head)
      guard let name, authorityCutoff.map({ time > $0 }) ?? true else { return (fence, nil) }
      if let old, time <= old.confirmedAtMilliseconds {
        // Unchanged frames and authority-only refreshes may carry the same
        // evidence, but can neither refresh it nor restore a hidden label.
        // They can change its form: a changed "Show people by" choice comes
        // as the same evidence, and the name is from the same signed head.
        guard time == old.confirmedAtMilliseconds, old.head == head,
          oldLabel?.confirmedAtMilliseconds == time else { return (fence, nil) }
        return (fence, Label(name: name, confirmedAtMilliseconds: time))
      }
      return (fence, Label(name: name, confirmedAtMilliseconds: time))
    }
  }

  func isValid(for scope: BuzzNotificationCacheScope, maximumOrderingRecords: Int) -> Bool {
    guard version == Self.currentVersion, self.scope == scope,
      orderingCount <= maximumOrderingRecords, eligible.count <= BuzzVerifiedNameExport.maximumSubjects,
      authorityConfirmedAtMilliseconds > 0,
      authorityCutoffMilliseconds.map({ $0 > 0 }) ?? true,
      authority.map(Self.isKey) ?? eligible.isEmpty
    else { return false }
    for (signer, subjects) in fences {
      guard Self.isKey(signer), !subjects.isEmpty else { return false }
      for (subject, fence) in subjects {
        guard Self.isKey(subject), fence.confirmedAtMilliseconds > 0,
          fence.head.map({ Self.isKey($0.id) && $0.createdAt >= 0 }) ?? true
        else { return false }
      }
    }
    return eligible.allSatisfy { subject, label in
      guard let authority, let fence = fences[authority]?[subject], fence.head != nil,
        label.confirmedAtMilliseconds == fence.confirmedAtMilliseconds,
        authorityCutoffMilliseconds.map({ label.confirmedAtMilliseconds > $0 }) ?? true
      else { return false }
      return !label.name.isEmpty && label.name.unicodeScalars.count <= 64
    }
  }

  private static func isKey(_ value: String) -> Bool {
    value.utf8.count == 64 && value.utf8.allSatisfy {
      (48...57).contains($0) || (97...102).contains($0)
    }
  }
}
