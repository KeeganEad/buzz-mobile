import Foundation

/// What one push wake ended as, saved for the app to count the next time it opens.
///
/// See "Push wake outcomes" in `docs/mobile-diagnostic-reporting.md`. The extension has no
/// reporting of its own, so it leaves one record per push in the app group and the app reads
/// it. A record holds no community, relay, message or person: only fixed values and times.
/// The raw values are the names the app's Dart enums use.
public struct BuzzPushWakeOutcome: Codable, Equatable, Sendable {
  public enum Result: String, Codable, Sendable {
    /// A notification with the message's own text.
    case shown
    /// A notification with fixed text, for `reason`.
    case generic
  }

  /// Why a wake showed fixed text instead of a message.
  public enum Reason: String, Codable, Sendable {
    /// The system's time limit ended the wake before a message was ready.
    case expired
    /// No community could be asked: none configured, or its key could not be read.
    case notQueried
    /// At least one relay gave no usable answer, and no message was found elsewhere.
    case relayFailed
    /// Every relay answered, with nothing that had not already been shown.
    case nothingNew
    /// A message was picked but could not be shown, for example its text was empty.
    case unshowable
    /// The sign-in or age setting no longer allowed showing it.
    case restricted
  }

  /// How a relay's answer failed, for `relayFailed`.
  public enum Failure: String, Codable, Sendable {
    case timeout
    /// The relay refused the request's sign-in (401 or 403).
    case authRefused
    case other
  }

  public let version: Int
  public let result: Result
  public let reason: Reason?
  public let failure: Failure?
  /// When the push arrived, in milliseconds since 1970 on the phone's clock.
  public let receivedAtMillis: Int64
  /// From the push arriving to the notification being handed to the system.
  public let durationMillis: Int64

  public static let currentVersion = 1

  public init(
    result: Result, reason: Reason? = nil, failure: Failure? = nil,
    receivedAt: Date, durationMillis: Int64
  ) {
    precondition((result == .generic) == (reason != nil), "a generic wake has a reason")
    precondition(failure == nil || reason == .relayFailed, "only a relay failure has a kind")
    version = Self.currentVersion
    self.result = result
    self.reason = reason
    self.failure = failure
    receivedAtMillis = Int64((receivedAt.timeIntervalSince1970 * 1000).rounded(.down))
    self.durationMillis = max(0, durationMillis)
  }

  enum CodingKeys: String, CodingKey {
    case version = "v"
    case result = "outcome"
    case reason
    case failure
    case receivedAtMillis = "received_at_ms"
    case durationMillis = "duration_ms"
  }
}

/// The records waiting for the app, one file per wake in the app group.
public struct BuzzPushWakeOutcomeStore {
  /// Under the app group container; the app reads the same folder.
  public static let directoryName = "PushWakeOutcomes"
  /// Beyond this, the oldest records are dropped, so a phone whose app is never opened keeps
  /// at most a few tens of kilobytes.
  public static let maximumRecords = 500

  public let directory: URL
  private let maximumRecords: Int

  public init(containerURL: URL, maximumRecords: Int = Self.maximumRecords) {
    directory = containerURL.appendingPathComponent(Self.directoryName, isDirectory: true)
    self.maximumRecords = maximumRecords
  }

  /// Writes `outcome` as its own file, then drops the oldest files beyond the limit.
  ///
  /// The name starts with the arrival time, zero padded, so names sort oldest first. The
  /// write is atomic, so the app never reads half a record; it reads only `.json` names.
  public func save(_ outcome: BuzzPushWakeOutcome) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let name = String(format: "%016lld", outcome.receivedAtMillis) + "-" + UUID().uuidString
    try JSONEncoder().encode(outcome).write(
      to: directory.appendingPathComponent(name + ".json"), options: .atomic)
    try dropOldest()
  }

  private func dropOldest() throws {
    let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    // Foundation's atomic writes can leave <record>.json.sb-… files behind if iOS kills
    // the extension. Spare concurrent writers well beyond a wake's lifetime.
    let cutoff = Date().addingTimeInterval(-300)
    for name in files where !name.hasSuffix(".json") && name.contains(".json.sb-") {
      let url = directory.appendingPathComponent(name)
      guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
        values.isRegularFile == true, let modified = values.contentModificationDate, modified < cutoff
      else { continue }
      try? FileManager.default.removeItem(at: url)
    }
    let names = files.filter { $0.hasSuffix(".json") }.sorted()
    for name in names.prefix(max(0, names.count - maximumRecords)) {
      // The app may have taken it already.
      try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
    }
  }
}

/// What the resolver saw during one wake, so a wake that finds no message can say why.
public final class BuzzPushWakeTally: @unchecked Sendable {
  private let lock = NSLock()
  private var asked = 0
  private var failures: [BuzzPushWakeOutcome.Failure] = []
  private var claimed = false
  private var restricted = false

  public init() {}

  func noteAsked(communities: Int) {
    lock.lock()
    asked += communities
    lock.unlock()
  }

  func noteFailure(_ failure: BuzzPushWakeOutcome.Failure) {
    lock.lock()
    failures.append(failure)
    lock.unlock()
  }

  func noteRestricted() {
    lock.lock()
    restricted = true
    lock.unlock()
  }

  func noteClaimed() {
    lock.lock()
    claimed = true
    lock.unlock()
  }

  /// Why a wake that showed no message ended generic.
  ///
  /// With more than one failed relay, a timeout wins over a refused sign-in, and that over
  /// any other failure: the first is what the time limit question needs counted.
  public var genericReason: (BuzzPushWakeOutcome.Reason, BuzzPushWakeOutcome.Failure?) {
    lock.lock()
    defer { lock.unlock() }
    if asked == 0 { return (.notQueried, nil) }
    if restricted { return (.restricted, nil) }
    if claimed { return (.unshowable, nil) }
    for failure in [BuzzPushWakeOutcome.Failure.timeout, .authRefused, .other]
    where failures.contains(failure) {
      return (.relayFailed, failure)
    }
    return (.nothingNew, nil)
  }
}
