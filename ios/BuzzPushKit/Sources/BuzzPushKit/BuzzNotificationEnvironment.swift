import Foundation
import Security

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
      loadPrivateKey: { communityID in
        Self.loadKeychainData(
          service: Self.signingKeyService, account: communityID, accessGroup: keychainAccessGroup
        ).flatMap { String(data: $0, encoding: .utf8) }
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
    loadPrivateKey: @escaping (String) -> String?,
    assertionIssuer: BuzzRelayAssertionIssuer?,
    cacheRoot: URL?,
    containerURL: @escaping () -> URL?,
    selectedCommunityID: @escaping () -> String?,
    foregroundSeenDefaults: UserDefaults? = nil,
    now: @escaping () -> Date = Date.init
  ) {
    loadSnapshot = loadSnapshotData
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
    notificationCache = cacheRoot.map {
      BuzzNotificationCache(directory: $0, now: now, isCurrent: isCurrent)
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
  public func removeRevokedAccounts() {
    guard let notificationCache else { return }
    let scopes = communities().compactMap(BuzzNotificationCacheScope.init(community:))
    do { try notificationCache.removeRevokedScopes(keeping: scopes) } catch {
      NSLog("Notification cache cleanup failed: %@", String(describing: error))
    }
  }

  /// A resolver over this environment's accounts, keys and cache, sending on `session`.
  public func makeResolver(session: URLSession) -> BuzzPushNotificationResolver {
    BuzzPushNotificationResolver(
      session: session,
      loadCommunitiesData: loadSnapshot,
      loadPrivateKey: loadPrivateKey,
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
      configuredCommunityIDs: { [self] in communities().map(\.id) })
  }

  private static func isCurrent(
    _ scope: BuzzNotificationCacheScope, communities: [PushLeaseCommunity], privateKey: String?
  ) -> Bool {
    communities.contains { BuzzNotificationCacheScope(community: $0) == scope }
      && scope.matchesAccountKey(privateKey)
  }

  private static func communities(in snapshot: Data?) -> [PushLeaseCommunity] {
    guard let snapshot,
      let decoded = try? JSONDecoder().decode(PushLeaseSnapshot.self, from: snapshot)
    else { return [] }
    return decoded.communities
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
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
    return item as? Data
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
