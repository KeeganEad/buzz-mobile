import Darwin
import Foundation

/// Reclaims only the optional writer's files, never required notification state.
enum BuzzVerifiedNameRetention {
  enum Outcome: Equatable {
    case complete
    case noReadableSnapshot
    case directoryBudgetReached
  }

  static let maximumEntries = 4 * BuzzPushPresentationCacheStore.maximumCommunities

  /// Call only on the sole optional writer's serial queue, between writes with
  /// no live stage. Do not pass in a captured receipt set: required sync may
  /// have committed a replacement before this sweep got to run.
  static func sweep(containerURL: URL) throws -> Outcome {
    let root = BuzzVerifiedNamePublication.directoryURL(containerURL: containerURL)
    let directory = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard directory >= 0 else {
      if errno == ENOENT { return .complete }
      throw fileError()
    }
    guard let stream = fdopendir(directory) else {
      let error = fileError()
      close(directory)
      throw error
    }
    defer { closedir(stream) }

    // Collect a bounded window before unlinking, so removing an entry cannot
    // affect traversal. Don't recurse or materialize an entire directory.
    var slots: [String] = []
    var stages: [String] = []
    var outcome = Outcome.complete
    for index in 0...maximumEntries {
      errno = 0
      guard let entry = readdir(stream) else {
        if errno != 0 { throw fileError() }
        break
      }
      if index == maximumEntries {
        outcome = .directoryBudgetReached
        break
      }
      let capacity = Int(entry.pointee.d_namlen) + 1
      let name = withUnsafePointer(to: entry.pointee.d_name) {
        $0.withMemoryRebound(to: CChar.self, capacity: capacity) {
          String(validatingCString: $0)
        }
      }
      guard let name else { continue }
      if isSlot(name) { slots.append(name) }
      if isStage(name) { stages.append(name) }
    }
    guard let rows = BuzzVerifiedNameAdmission.persistedCommunities(containerURL: containerURL)
    else { return .noReadableSnapshot }
    // Admission may reject a duplicate ID or a temporarily missing key. Keep
    // every persisted scope, since it can become admissible again with the same
    // receipt. Only a genuinely different or removed scope loses its slot.
    let retained = Set(rows.compactMap(BuzzNotificationCacheScope.init(community:))
      .map(BuzzVerifiedNamePublication.slotName(for:)))

    var firstError: Error?
    for slot in slots where !retained.contains(slot) {
      do { try unlinkRegularFile(slot, in: directory) }
      catch { if firstError == nil { firstError = error } }
    }
    for stage in stages {
      do { try removeAbandonedStage(stage, in: directory) }
      catch { if firstError == nil { firstError = error } }
    }
    if let firstError { throw firstError }
    return outcome
  }

  private static func isSlot(_ name: String) -> Bool {
    let suffix = BuzzVerifiedNamePublication.slotSuffix
    return name.hasSuffix(suffix) && name.utf8.count == 64 + suffix.utf8.count
      && name.utf8.dropLast(suffix.utf8.count).allSatisfy {
        (48...57).contains($0) || (97...102).contains($0)
      }
  }

  private static func isStage(_ name: String) -> Bool {
    let prefix = BuzzVerifiedNamePublication.stagingPrefix
    guard name.hasPrefix(prefix), name.utf8.count == prefix.utf8.count + 36,
      let id = UUID(uuidString: String(name.dropFirst(prefix.count)))
    else { return false }
    return name == prefix + id.uuidString
  }

  private static func removeAbandonedStage(_ name: String, in directory: Int32) throws {
    let stage = openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard stage >= 0 else {
      if errno == ENOENT || errno == ENOTDIR || errno == ELOOP { return }
      throw fileError()
    }
    defer { close(stage) }
    try unlinkRegularFile(BuzzVerifiedNamePublication.stagedFileName, in: stage)
    // A real stage was either empty or contained just `snapshot`. Never remove
    // unknown contents recursively, even in a reserved-name directory.
    if unlinkat(directory, name, AT_REMOVEDIR) != 0,
      errno != ENOENT, errno != ENOTEMPTY, errno != EEXIST
    { throw fileError() }
  }

  private static func unlinkRegularFile(_ name: String, in directory: Int32) throws {
    var info = stat()
    guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
      if errno == ENOENT { return }
      throw fileError()
    }
    guard info.st_mode & S_IFMT == S_IFREG else { return }
    if unlinkat(directory, name, 0) != 0, errno != ENOENT { throw fileError() }
  }

  private static func fileError() -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
  }
}
