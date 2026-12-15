import Foundation
import Security

/// What reading a community's signing key found. A missing key and one that can't be
/// read yet both leave the community unasked, but only the second is expected to pass
/// without the app doing anything.
public enum BuzzSigningKeyRead: Equatable, Sendable {
  case key(String)
  /// No usable key is stored. The community can't be asked until the app stores one.
  case missing
  /// The key could not be read for now, as while the keychain is locked between a
  /// restart and the first unlock.
  case unavailable

  var key: String? {
    if case .key(let key) = self { return key }
    return nil
  }

  /// The read for what `SecItemCopyMatching` answered. Only an answer that says the
  /// item is not there counts as missing; any other failure may pass.
  static func keychain(status: OSStatus, data: Data?) -> BuzzSigningKeyRead {
    switch status {
    case errSecSuccess:
      return data.flatMap { String(data: $0, encoding: .utf8) }.map(BuzzSigningKeyRead.key)
        ?? .missing
    case errSecItemNotFound: return .missing
    default: return .unavailable
    }
  }
}

/// The stored state a notification is resolved from: the account snapshot and the
/// foreground-seen record in the app group, the signing keys and organization sessions
/// in the shared keychain group, and the notification cache. The service extension
/// builds one from its two identifiers; the app can build the same one from the same
/// two.
public final class BuzzNotificationEnvironment: @unchecked Sendable {
  /// `Info.plist` keys the app and its extensions carry the two identifiers under.
  public static let appGroupInfoKey = "BuzzAppGroupIdentifier"
  public static let keychainAccessGroupInfoKey = "BuzzKeychainAccessGroup"
  static let signingKeyService = "buzz.push.nse.signing"

  /// Shared by every notification the process handles, so consecutive ones reuse an
  /// assertion until it nears expiry.
  public let assertionIssuer: BuzzRelayAssertionIssuer?
  /// Nil when the process has nowhere to keep one.
  public let notificationCache: BuzzNotificationCache?
  public let avatarLoader: BuzzNotificationAvatarLoader?
  /// When the app was last open and connected to each community. The app writes it.
  public let foregroundSeen: BuzzForegroundSeenStore
  private let loadSnapshot: () -> Data?
  private let readPrivateKey: (String) -> BuzzSigningKeyRead
  private let loadPrivateKey: (String) -> String?
  private let loadContainerURL: () -> URL?
  private let loadSelectedCommunityID: () -> String?
  private let now: () -> Date

  public convenience init(bundle: Bundle = .main) {
    self.init(
      appGroupIdentifier: bundle.object(forInfoDictionaryKey: Self.appGroupInfoKey) as? String,
      keychainAccessGroup: bundle.object(forInfoDictionaryKey: Self.keychainAccessGroupInfoKey)
        as? String)
  }

  public convenience init(
    appGroupIdentifier: String?, keychainAccessGroup: String?,
    cacheRoot: URL? = BuzzNotificationStorage.cacheRoot()
  ) {
    let containerURL = {
      appGroupIdentifier.flatMap {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)
      }
    }
    let groupDefaults = appGroupIdentifier.flatMap(UserDefaults.init(suiteName:))
    self.init(
      loadSnapshotData: {
        Self.loadData(
          fileName: BuzzPushPresentationCacheStore.fileName, containerURL: containerURL(),
          maximumBytes: BuzzPushPresentationCacheStore.maximumSnapshotBytes)
      },
      readPrivateKey: { communityID in
        let item = Self.copyKeychainItem(
          service: Self.signingKeyService, account: communityID, accessGroup: keychainAccessGroup)
        return .keychain(status: item.status, data: item.data)
      },
      assertionIssuer: BuzzRelayAssertionIssuer(
        session: URLSession(configuration: .ephemeral),
        loadSession: {
          Self.loadSharedSession(
            account: BuzzOrganizationSession.keychainAccount, accessGroup: keychainAccessGroup)
        },
        loadHostedSession: {
          Self.loadSharedSession(
            account: BuzzOrganizationSession.hostedKeychainAccount,
            accessGroup: keychainAccessGroup)
        }),
      cacheRoot: cacheRoot,
      containerURL: containerURL,
      selectedCommunityID: { BuzzSelectedCommunity.id(in: groupDefaults) },
      foregroundSeenDefaults: groupDefaults)
  }

  /// The environment over explicit storage. Tests supply in-memory storage through it.
  init(
    loadSnapshotData: @escaping () -> Data?,
    readPrivateKey: @escaping (String) -> BuzzSigningKeyRead,
    assertionIssuer: BuzzRelayAssertionIssuer?,
    cacheRoot: URL?,
    containerURL: @escaping () -> URL?,
    selectedCommunityID: @escaping () -> String?,
    foregroundSeenDefaults: UserDefaults? = nil,
    now: @escaping () -> Date = Date.init
  ) {
    loadSnapshot = loadSnapshotData
    self.readPrivateKey = readPrivateKey
    let loadPrivateKey: (String) -> String? = { readPrivateKey($0).key }
    self.loadPrivateKey = loadPrivateKey
    self.assertionIssuer = assertionIssuer
    loadContainerURL = containerURL
    loadSelectedCommunityID = selectedCommunityID
    self.now = now
    foregroundSeen = BuzzForegroundSeenStore(defaults: foregroundSeenDefaults, now: now)
    let isCurrent: (BuzzNotificationCacheScope) -> Bool = { scope in
      Self.isCurrent(
        scope, communities: Self.communities(in: loadSnapshotData()),
        privateKey: loadPrivateKey(scope.communityID))
    }
    // One read of the key decides both questions, so a key that changes between two
    // reads can't make a signed-in community look signed out.
    let standing: (BuzzNotificationCacheScope) -> BuzzNotificationCacheStanding = { scope in
      Self.standing(
        scope, communities: Self.communities(in: loadSnapshotData()),
        key: readPrivateKey(scope.communityID))
    }
    notificationCache = cacheRoot.map {
      BuzzNotificationCache(
        directory: $0, now: now,
        repairAnswerRoot: {
          BuzzNotificationStorage.repairAnswerRoot(containerURL: containerURL())
        },
        ifAllowed: {
          BuzzAgeRestrictionSession.handoffIfAllowed(containerURL: containerURL(), deliver: $0)
        },
        standing: standing)
    }
    avatarLoader = cacheRoot.map {
      BuzzNotificationAvatarLoader(
        directory: $0, privateKey: loadPrivateKey, isCurrent: isCurrent,
        assertionIssuer: assertionIssuer)
    }
  }

  /// The app group's container, which also holds the age-restriction locks.
  public var containerURL: URL? { loadContainerURL() }

  /// The community selected in the app, the only one whose notifications offer Reply.
  public var selectedCommunityID: String? { loadSelectedCommunityID() }

  /// The communities in the account snapshot the app last wrote.
  public func communities() -> [PushLeaseCommunity] {
    Self.communities(in: loadSnapshot())
  }

  /// Whether `scope` is still a signed-in community whose stored key belongs to its
  /// account. Checked again before anything fetched for the scope is shown.
  public func isCurrent(_ scope: BuzzNotificationCacheScope) -> Bool {
    Self.isCurrent(
      scope, communities: communities(), privateKey: loadPrivateKey(scope.communityID))
  }

  /// Deletes what the cache holds for sign-ins that are no longer in the snapshot.
  ///
  /// A snapshot that can't be read or decoded, as between a restart and the first
  /// unlock, says nothing about who is signed in, so nothing is deleted for it: the
  /// record of what was shown has to outlast it. One that reads as holding no
  /// sign-in deletes them all.
  public func removeRevokedAccounts() {
    guard let notificationCache, let communities = Self.decodedCommunities(in: loadSnapshot())
    else { return }
    let scopes = communities.compactMap(BuzzNotificationCacheScope.init(community:))
    do { try notificationCache.removeRevokedScopes(keeping: scopes) } catch {
      NSLog("Notification cache cleanup failed: %@", String(describing: error))
    }
  }

  /// Deletes every answer saved from the repair's request. They hold message text, so
  /// the extension calls this when an age restriction has refused its notification,
  /// as the app's purge deletes them from its side. The app's hand-off calls it once
  /// no generic notification is left for a saved answer to replace.
  public func removeSavedRepairAnswers() {
    do {
      try BuzzNotificationStorage.removeRepairAnswers(containerURL: loadContainerURL())
    } catch {
      NSLog("Saved repair answers not removed: %@", String(describing: error))
    }
  }

  /// A resolver over this environment's accounts, keys and cache, sending on `session`.
  public func makeResolver(session: URLSession) -> BuzzPushNotificationResolver {
    BuzzPushNotificationResolver(
      session: session,
      loadCommunitiesData: loadSnapshot,
      readPrivateKey: readPrivateKey,
      notificationCache: notificationCache,
      avatarLoader: avatarLoader,
      assertionIssuer: assertionIssuer,
      now: now)
  }

  /// A repair pass over `resolver`, pairing through this environment's cache and
  /// posting to `center` only while no age restriction is in force. It leaves to the
  /// app what the foreground-seen record says the app has shown. Without a center the
  /// pass resolves a push and repairs nothing.
  public func makeRepair(
    resolver: BuzzPushNotificationResolver, center: BuzzGenericRepairCenter?,
    budget: TimeInterval = BuzzGenericNotificationRepair.defaultBudget,
    schedule: @escaping BuzzGenericNotificationRepair.Schedule =
      BuzzGenericNotificationRepair.wallClock
  ) -> BuzzGenericNotificationRepair {
    BuzzGenericNotificationRepair(
      resolver: resolver, cache: notificationCache, center: center,
      deliverIfAllowed: { [loadContainerURL] deliver in
        BuzzAgeRestrictionSession.handoffIfAllowed(
          containerURL: loadContainerURL(), deliver: deliver)
      },
      foregroundSeen: foregroundSeen.load,
      budget: budget, schedule: schedule)
  }

  /// The app's hand-off for a community it is open and connected to: it records the
  /// moment and removes from `center` the generic notifications that waited on it.
  public func makeForegroundHandoff(center: BuzzGenericRepairCenter) -> BuzzForegroundHandoff {
    BuzzForegroundHandoff(
      store: foregroundSeen, center: center,
      configuredCommunityIDs: { [self] in communities().map(\.id) },
      removeSavedAnswers: { [self] in removeSavedRepairAnswers() })
  }

  private static func isCurrent(
    _ scope: BuzzNotificationCacheScope, communities: [PushLeaseCommunity], privateKey: String?
  ) -> Bool {
    communities.contains { BuzzNotificationCacheScope(community: $0) == scope }
      && scope.matchesAccountKey(privateKey)
  }

  /// What the cache makes of `scope`'s store. A community that is still in the
  /// snapshot and whose key can't be read for now is not signed out: its store keeps
  /// what it has shown and paired, and can't be read until the key can. A missing
  /// key, another account's key and a community that has left the snapshot are all
  /// revoked.
  static func standing(
    _ scope: BuzzNotificationCacheScope, communities: [PushLeaseCommunity],
    key: BuzzSigningKeyRead
  ) -> BuzzNotificationCacheStanding {
    if isCurrent(scope, communities: communities, privateKey: key.key) { return .current }
    return key == .unavailable
      && communities.contains { BuzzNotificationCacheScope(community: $0) == scope }
      ? .keyUnavailable : .revoked
  }

  /// The snapshot's communities, with none for a snapshot that can't be read: no
  /// community is current then, so nothing is shown from it.
  private static func communities(in snapshot: Data?) -> [PushLeaseCommunity] {
    decodedCommunities(in: snapshot) ?? []
  }

  /// The snapshot's communities, or nil when it can't be read or decoded. That is
  /// not the same as a snapshot with no communities in it.
  private static func decodedCommunities(in snapshot: Data?) -> [PushLeaseCommunity]? {
    guard let snapshot else { return nil }
    return (try? JSONDecoder().decode(PushLeaseSnapshot.self, from: snapshot))?.communities
  }

  /// An account session the app shares for NIP-FI assertion issuance.
  private static func loadSharedSession(
    account: String, accessGroup: String?
  ) -> BuzzOrganizationSession? {
    loadKeychainData(
      service: BuzzOrganizationSession.keychainService, account: account,
      accessGroup: accessGroup
    ).flatMap { try? JSONDecoder().decode(BuzzOrganizationSession.self, from: $0) }
  }

  private static func loadKeychainData(
    service: String, account: String, accessGroup: String?
  ) -> Data? {
    copyKeychainItem(service: service, account: account, accessGroup: accessGroup).data
  }

  /// One keychain item's data, with the status the keychain answered. Data is
  /// returned only with `errSecSuccess`.
  private static func copyKeychainItem(
    service: String, account: String, accessGroup: String?
  ) -> (status: OSStatus, data: Data?) {
    var query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    if let accessGroup, !accessGroup.isEmpty {
      query[kSecAttrAccessGroup as String] = accessGroup
    }
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    return (status, status == errSecSuccess ? item as? Data : nil)
  }

  private static func loadData(fileName: String, containerURL: URL?, maximumBytes: Int) -> Data? {
    guard let fileURL = containerURL?.appendingPathComponent(fileName),
      let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey]),
      let fileSize = values.fileSize,
      fileSize <= maximumBytes
    else { return nil }
    return try? Data(contentsOf: fileURL)
  }
}
