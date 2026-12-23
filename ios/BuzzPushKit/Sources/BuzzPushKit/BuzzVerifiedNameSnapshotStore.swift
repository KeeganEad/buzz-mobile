import Darwin
import Foundation

/// Private disk/window slice. Only the optional writer may apply frames, in
/// serial order. No Runner handler, retention trigger or delivery reader here.
struct BuzzVerifiedNameSnapshotStore {
  enum Failure: Error, Equatable {
    case unreadableSnapshot
    case invalidObservation
    case invalidFrame
    case invalidFrameMaskNotPublished
  }

  // Private candidate limits. Keep rank records for the whole sign-in (across
  // signer changes); when full, decline unseen subjects instead of evicting.
  static let maximumOrderingRecords = 1_024
  static let maximumSnapshotBytes = 512 * 1_024
  let containerURL: URL

  /// Admit the route before validating the body. An invalid, attributable
  /// export can hide this scope's committed labels, but is still an error.
  /// Run on the same optional queue as publication, between sweeps.
  @discardableResult
  func apply(arguments: [String: Any], loadPrivateKey: (String) -> String?) throws -> Bool {
    guard let route = BuzzVerifiedNameExport.Route(arguments: arguments)
    else { throw Failure.invalidFrame }
    guard let scope = route.currentScope(containerURL: containerURL, loadPrivateKey: loadPrivateKey)
    else { return false }
    // Read once, before decoding, so a head this record already holds under the
    // same signer isn't verified again, and neither is one it has no room to add.
    // An unreadable record still fails the commit.
    let previous = Result { try snapshot(for: scope) }
    let admitted = try? previous.get()
    let admission = BuzzVerifiedNameExport.Admission(
      heldHead: { admitted?.admittedHeadID(signer: $0, subject: $1) },
      hasRecord: { admitted?.hasRecord(signer: $0, subject: $1) ?? false },
      room: max(0, Self.maximumOrderingRecords - (admitted?.orderingCount ?? 0)))
    guard let frame = BuzzVerifiedNameExport(arguments: arguments, admission: admission),
      Self.hasValidTimes(frame)
    else {
      try maskRejectedFrame(for: scope, loadPrivateKey: loadPrivateKey)
      throw Failure.invalidFrame
    }
    return try commit(frame, scope: scope, previous: previous.get(), loadPrivateKey: loadPrivateKey)
  }

  /// Apply a decoded export. The raw entry point is the one that handles
  /// rejected input; neither path acknowledges a failed publication.
  @discardableResult
  func apply(_ frame: BuzzVerifiedNameExport, loadPrivateKey: (String) -> String?) throws -> Bool {
    guard Self.hasValidTimes(frame) else { throw Failure.invalidObservation }
    guard let scope = frame.route.currentScope(
      containerURL: containerURL, loadPrivateKey: loadPrivateKey)
    else { return false }
    return try commit(frame, scope: scope, previous: snapshot(for: scope),
      loadPrivateKey: loadPrivateKey)
  }

  private static func hasValidTimes(_ frame: BuzzVerifiedNameExport) -> Bool {
    frame.authorityConfirmedAtMilliseconds > 0 && frame.subjects.allSatisfy { subject in
      guard subject.confirmedAtMilliseconds > 0 else { return false }
      if case .head(_, let createdAt, _) = subject.evidence { return createdAt >= 0 }
      return true
    }
  }

  private func maskRejectedFrame(for scope: BuzzNotificationCacheScope,
    loadPrivateKey: (String) -> String?) throws
  {
    do {
      // A missing file or already-empty window needs no write. An unreadable
      // record must not be reset, since that could discard ordering history.
      guard let masked = try snapshot(for: scope)?.maskingDisplayWindow() else { return }
      guard try publish(masked, loadPrivateKey: loadPrivateKey)
      else { throw Failure.invalidFrameMaskNotPublished }
    } catch {
      // Keep errors in the rejected-frame class. A caller must not report that
      // the mask committed; the previous file may still be readable.
      throw Failure.invalidFrameMaskNotPublished
    }
  }

  /// `previous` is this scope's committed record, read on this queue. A
  /// corrupt/unavailable record throws before here rather than reading as a new
  /// sign-in, since rebuilding it as empty would silently drop durable
  /// withdrawal fences.
  private func commit(_ frame: BuzzVerifiedNameExport, scope: BuzzNotificationCacheScope,
    previous: BuzzVerifiedNameSnapshot?, loadPrivateKey: (String) -> String?) throws -> Bool
  {
    let next = BuzzVerifiedNameSnapshot(frame: frame, scope: scope, previous: previous,
      maximumOrderingRecords: Self.maximumOrderingRecords)
    guard next.isValid(for: scope, maximumOrderingRecords: Self.maximumOrderingRecords)
    else { throw Failure.invalidObservation }
    return try publish(next, loadPrivateKey: loadPrivateKey)
  }

  private func publish(_ snapshot: BuzzVerifiedNameSnapshot, loadPrivateKey: (String) -> String?)
    throws -> Bool
  {
    let publication = try BuzzVerifiedNamePublication(encoding: JSONEncoder().encode(snapshot),
      maximumBytes: Self.maximumSnapshotBytes, containerURL: containerURL, scope: snapshot.scope)
    return try publication.publish(loadPrivateKey: loadPrivateKey)
  }

  /// Synchronous disk primitive for the writer and host tests, not a delivery
  /// entry point. Merely loading a record confers neither freshness nor access.
  func snapshot(for scope: BuzzNotificationCacheScope) throws -> BuzzVerifiedNameSnapshot? {
    let url = BuzzVerifiedNamePublication.fileURL(containerURL: containerURL, scope: scope)
    let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard descriptor >= 0 else {
      if errno == ENOENT { return nil }
      throw Failure.unreadableSnapshot
    }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_size > 0, info.st_size <= Self.maximumSnapshotBytes,
      let data = try? handle.read(upToCount: Self.maximumSnapshotBytes + 1),
      data.count == info.st_size,
      let snapshot = try? JSONDecoder().decode(BuzzVerifiedNameSnapshot.self, from: data),
      snapshot.isValid(for: scope, maximumOrderingRecords: Self.maximumOrderingRecords)
    else { throw Failure.unreadableSnapshot }
    return snapshot
  }
}
