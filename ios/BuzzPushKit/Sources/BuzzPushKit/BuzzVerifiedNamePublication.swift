import Darwin
import Foundation

/// Stages one bounded, already validated record off the delivery path. Only the
/// serial optional writer owns this object; it is not an ordering or retention policy.
final class BuzzVerifiedNamePublication {
  enum Failure: Error {
    case invalidSize
  }

  static let slotSuffix = ".json"
  static let stagingPrefix = ".pending-"
  static let stagedFileName = "snapshot"

  private let containerURL: URL
  private let scope: BuzzNotificationCacheScope
  private let destination: URL
  private var stagingDirectory: URL?

  init(
    encoding: Data, maximumBytes: Int, containerURL: URL, scope: BuzzNotificationCacheScope
  ) throws {
    guard !encoding.isEmpty, encoding.count <= maximumBytes else { throw Failure.invalidSize }
    let destination = Self.fileURL(containerURL: containerURL, scope: scope)
    let directory = destination.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let staging = directory.appendingPathComponent("\(Self.stagingPrefix)\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
    do {
      #if os(iOS)
        let options: Data.WritingOptions = .completeFileProtectionUntilFirstUserAuthentication
      #else
        let options: Data.WritingOptions = []
      #endif
      try encoding.write(to: staging.appendingPathComponent(Self.stagedFileName), options: options)
    } catch {
      try? FileManager.default.removeItem(at: staging)
      throw error
    }
    self.containerURL = containerURL
    self.scope = scope
    self.destination = destination
    stagingDirectory = staging
  }

  deinit {
    if let stagingDirectory { try? FileManager.default.removeItem(at: stagingDirectory) }
  }

  static func directoryURL(containerURL: URL) -> URL {
    containerURL.appendingPathComponent("verified-name-snapshots", isDirectory: true)
  }

  static func slotName(for scope: BuzzNotificationCacheScope) -> String {
    scope.directoryName + slotSuffix
  }

  static func fileURL(containerURL: URL, scope: BuzzNotificationCacheScope) -> URL {
    directoryURL(containerURL: containerURL).appendingPathComponent(slotName(for: scope))
  }

  /// Consumes the staged write, including on rejection or I/O failure. Check the
  /// live scope after staging and just before making the file visible. A required
  /// state change racing the check or rename cannot retarget the original file.
  /// Readers must independently require a current scope.
  func publish(loadPrivateKey: (String) -> String?) throws -> Bool {
    guard let stagingDirectory else { return false }
    self.stagingDirectory = nil
    defer { try? FileManager.default.removeItem(at: stagingDirectory) }
    let staged = stagingDirectory.appendingPathComponent(Self.stagedFileName)
    guard BuzzVerifiedNameAdmission.currentScope(
      containerURL: containerURL, communityID: scope.communityID,
      relayURL: scope.relayOrigin, account: scope.account,
      notificationSessionID: scope.sessionID, loadPrivateKey: loadPrivateKey
    ) == scope else { return false }

    // Both paths are on the same volume. The staged file is never a read target.
    try staged.withUnsafeFileSystemRepresentation { source in
      try destination.withUnsafeFileSystemRepresentation { target in
        guard let source, let target else { throw CocoaError(.fileWriteInvalidFileName) }
        guard rename(source, target) == 0 else {
          throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
      }
    }
    return true
  }
}
