import Darwin
import Foundation

/// Validates the sign-in named by an optional verified-name export. A Flutter
/// receipt identifies a sign-in; it is not authorization on its own.
public enum BuzzVerifiedNameAdmission {
  /// Reads the required snapshot and its current signing key, off the delivery
  /// path. Call for queued work and again before committing to this exact scope.
  /// A result is not a lock or a permit to write into a replacement sign-in.
  public static func currentScope(
    containerURL: URL, communityID: String, relayURL: String, account: String,
    notificationSessionID: String, loadPrivateKey: (String) -> String?
  ) -> BuzzNotificationCacheScope? {
    guard !communityID.isEmpty, communityID.utf8.count <= 1_024,
      account.utf8.count == 64, account == account.lowercased(),
      notificationSessionID.utf8.count == 36, UUID(uuidString: notificationSessionID) != nil,
      let relayOrigin = BuzzPushPresentationCacheStore.canonicalRelayOrigin(relayURL),
      let rows = persistedCommunities(containerURL: containerURL)
    else { return nil }

    let candidates = rows.filter { $0.id == communityID }
    guard candidates.count == 1, let row = candidates.first,
      let scope = BuzzNotificationCacheScope(community: row),
      scope.relayOrigin == relayOrigin, scope.account == account,
      scope.sessionID == notificationSessionID,
      scope.matchesAccountKey(loadPrivateKey(communityID))
    else { return nil }
    return scope
  }

  /// `nil` means there is no trustworthy replacement snapshot. Only an actual
  /// decoded empty community list authorizes a sign-out cleanup.
  static func persistedCommunities(containerURL: URL) -> [PushLeaseCommunity]? {
    let file = containerURL.appendingPathComponent(BuzzPushPresentationCacheStore.fileName)
    let byteLimit = BuzzPushPresentationCacheStore.maximumSnapshotBytes
    let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard descriptor >= 0 else { return nil }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? handle.close() }
    // Check the opened inode, not the path, which required sync replaces atomically.
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_size >= 0, info.st_size <= byteLimit,
      let data = try? handle.read(upToCount: byteLimit + 1), data.count == info.st_size,
      let snapshot = try? JSONDecoder().decode(BuzzPushPresentationCacheSnapshot.self, from: data),
      snapshot.version == BuzzPushPresentationCacheSnapshot.currentVersion,
      snapshot.communities.count <= BuzzPushPresentationCacheStore.maximumCommunities
    else { return nil }
    return snapshot.communities
  }
}
