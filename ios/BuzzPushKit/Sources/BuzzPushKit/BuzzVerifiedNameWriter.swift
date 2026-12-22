import Foundation

/// The app's single writer of verified-name frames and their cleanup. One serial
/// queue orders every frame and sweep, so cleanup never runs during a write and
/// frames commit in the order the app sent them.
public final class BuzzVerifiedNameWriter: @unchecked Sendable {
  /// Every outcome except `committed` should reach the app as a failure, so it
  /// sends the frame again on its next change.
  public enum Outcome: Equatable, Sendable {
    case committed
    /// The frame names a sign-in, receipt or key that is no longer current.
    case notCurrent
    /// The frame failed validation. When it named the current sign-in, that
    /// sign-in's stored labels were hidden.
    case rejected
    /// Storage failed, including a rejected frame whose labels couldn't be hidden.
    case failed
  }

  /// The largest encoded frame the writer decodes. The app caps each head's
  /// content and tag values at 4,096 UTF-16 units, and JSON can spend six bytes
  /// on one unit, so a frame of 256 heads stays under about 6.5 MB.
  public static let maximumFrameBytes = 8 << 20

  private let containerURL: URL
  private let loadPrivateKey: @Sendable (String) -> String?
  private let queue: DispatchQueue

  public convenience init(
    containerURL: URL, loadPrivateKey: @escaping @Sendable (String) -> String?
  ) {
    self.init(
      containerURL: containerURL, loadPrivateKey: loadPrivateKey,
      queue: DispatchQueue(label: "xyz.block.buzz.verified-name-writer", qos: .utility))
  }

  init(
    containerURL: URL, loadPrivateKey: @escaping @Sendable (String) -> String?,
    queue: DispatchQueue
  ) {
    self.containerURL = containerURL
    self.loadPrivateKey = loadPrivateKey
    self.queue = queue
  }

  /// Decodes, checks and commits one frame on the writer queue, off the caller's
  /// thread. `completion` runs on that queue.
  public func apply(
    _ arguments: [String: Any], completion: @escaping @Sendable (Outcome) -> Void
  ) {
    let frame = FrameArguments(value: arguments)
    let store = BuzzVerifiedNameSnapshotStore(containerURL: containerURL)
    let loadPrivateKey = self.loadPrivateKey
    queue.async {
      completion(Self.outcome { try store.apply(arguments: frame.value, loadPrivateKey: loadPrivateKey) })
    }
  }

  /// Decodes one JSON-encoded frame on the writer queue, then checks and commits
  /// it like `apply(_:completion:)`. The app encodes frames off its UI isolate,
  /// so the method channel only copies bytes. Bytes over `maximumFrameBytes`, or
  /// that aren't one JSON object, are `rejected` without a write: nothing in
  /// them names a sign-in.
  public func apply(
    frame data: Data, completion: @escaping @Sendable (Outcome) -> Void
  ) {
    let store = BuzzVerifiedNameSnapshotStore(containerURL: containerURL)
    let loadPrivateKey = self.loadPrivateKey
    queue.async {
      guard let arguments = Self.arguments(fromFrame: data) else {
        completion(.rejected)
        return
      }
      completion(Self.outcome { try store.apply(arguments: arguments, loadPrivateKey: loadPrivateKey) })
    }
  }

  /// The frame's fields, decoded as the method channel would have delivered
  /// them: dictionaries, arrays, strings, integer and boolean numbers, and null.
  static func arguments(fromFrame data: Data) -> [String: Any]? {
    guard data.count <= maximumFrameBytes,
      let object = try? JSONSerialization.jsonObject(with: data)
    else { return nil }
    return object as? [String: Any]
  }

  /// Removes files for sign-ins that ended, after any frame already queued. An
  /// incomplete pass resumes on the next call instead of retrying in a loop.
  public func sweep() {
    let containerURL = self.containerURL
    queue.async { _ = try? BuzzVerifiedNameRetention.sweep(containerURL: containerURL) }
  }

  static func outcome(_ apply: () throws -> Bool) -> Outcome {
    do {
      return try apply() ? .committed : .notCurrent
    } catch let failure as BuzzVerifiedNameSnapshotStore.Failure {
      switch failure {
      case .invalidFrame, .invalidObservation: return .rejected
      case .invalidFrameMaskNotPublished, .unreadableSnapshot: return .failed
      }
    } catch {
      return .failed
    }
  }
}

/// Method-channel arguments are immutable Foundation values once decoded, and
/// the writer only reads them.
private struct FrameArguments: @unchecked Sendable {
  let value: [String: Any]
}
