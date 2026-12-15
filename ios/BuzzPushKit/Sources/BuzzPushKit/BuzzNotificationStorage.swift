import Foundation

/// Where notification state that outlives one push is kept on disk.
public enum BuzzNotificationStorage {
  static let cacheDirectoryName = "notification-enrichment-v1"

  /// The directory holding ``BuzzNotificationCache`` and the avatar loader's files, or
  /// nil when the process has no Caches directory. Every caller gets the location
  /// from here, so it is decided in one place.
  public static func cacheRoot(fileManager: FileManager = .default) -> URL? {
    fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first?
      .appendingPathComponent(cacheDirectoryName, isDirectory: true)
  }
}
