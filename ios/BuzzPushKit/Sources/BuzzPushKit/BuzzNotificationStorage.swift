import Foundation

/// Where notification state that outlives one push is kept on disk.
public enum BuzzNotificationStorage {
  static let cacheDirectoryName = "notification-enrichment-v1"
  static let repairAnswerDirectoryName = "notification-repair-answers-v1"

  /// The directory holding ``BuzzNotificationCache`` and the avatar loader's files, or
  /// nil when the process has no Caches directory. Every caller gets the location
  /// from here, so it is decided in one place.
  public static func cacheRoot(fileManager: FileManager = .default) -> URL? {
    fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first?
      .appendingPathComponent(cacheDirectoryName, isDirectory: true)
  }

  /// The directory holding the answers ``BuzzNotificationCache`` saves from the
  /// repair's request, one file for each community's sign-in.
  ///
  /// Those files hold message text, which nothing under ``cacheRoot(fileManager:)``
  /// does. They are kept in the app group's container and not beside the cache's
  /// stores, which are in the extension's own Caches directory, because the app must
  /// be able to delete them: its age-restriction purge and its sign-out run in the
  /// app's process, which can't open the extension's directories.
  public static func repairAnswerRoot(containerURL: URL?) -> URL? {
    containerURL?.appendingPathComponent(repairAnswerDirectoryName, isDirectory: true)
  }

  /// The file in ``repairAnswerRoot(containerURL:)`` for one sign-in.
  static func repairAnswerFileName(_ scope: BuzzNotificationCacheScope) -> String {
    scope.directoryName + ".json"
  }

  /// Deletes the saved answers of every sign-in but `scopes`, and with none to keep
  /// the whole directory. Anything else in the directory goes too, such as what an
  /// interrupted write left behind. The app's age-restriction purge calls this,
  /// keeping nothing, as does its hand-off once no generic notification is left, and
  /// ``BuzzPushPresentationCacheStore/replaceCommunities(_:)`` does when the app
  /// replaces the account snapshot, keeping the snapshot's sign-ins. A directory
  /// that is not there is not an error.
  ///
  /// It takes no lock. Each saved answer is one file that is written whole, so a
  /// removal can only come before a write or after it.
  public static func removeRepairAnswers(
    containerURL: URL?, keeping scopes: [BuzzNotificationCacheScope] = []
  ) throws {
    guard let directory = repairAnswerRoot(containerURL: containerURL) else { return }
    try removeRepairAnswers(in: directory, keeping: scopes)
  }

  /// ``removeRepairAnswers(containerURL:keeping:)`` for a caller that has the
  /// directory.
  static func removeRepairAnswers(
    in directory: URL, keeping scopes: [BuzzNotificationCacheScope]
  ) throws {
    guard FileManager.default.fileExists(atPath: directory.path) else { return }
    let kept = Set(scopes.map(repairAnswerFileName))
    let doomed =
      kept.isEmpty
      ? [directory]
      : try FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: nil
      ).filter { !kept.contains($0.lastPathComponent) }
    var failure: Error?
    for url in doomed {
      // One file that can't be removed does not keep the others, and one that
      // another removal got to first is gone, which is all that was wanted.
      do { try FileManager.default.removeItem(at: url) } catch {
        if FileManager.default.fileExists(atPath: url.path) { failure = failure ?? error }
      }
    }
    if let failure { throw failure }
  }
}
