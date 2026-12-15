import BuzzPushKit
import Foundation
import Intents
import UserNotifications

final class NotificationService: UNNotificationServiceExtension {
  private var handoff: BuzzNotificationHandoff<UNNotificationContent>?
  private var resolvedScope: BuzzNotificationCacheScope?
  /// What is delivered if time runs out before this push's outcome is known. Expiry
  /// arrives on another thread than the one the outcome is handled on, so it is read
  /// and replaced under the lock, and content is put here only once it is complete
  /// and is not edited afterwards.
  private var bestAttemptContent: UNNotificationContent?
  /// What this push delivers, once its outcome is known. A repair may still be
  /// running, and expiry delivers this meanwhile, so it is read and replaced under
  /// the same lock.
  private var ownContent: UNNotificationContent?
  private let bestAttemptLock = NSLock()
  private var restrictedFallbackContent: UNMutableNotificationContent?
  private lazy var interactionCleanup = BuzzInteractionCleanupRetry(
    containerURL: Self.environment.containerURL, deletion: interactionDeletionDeadline)
  private let communicationPresenter = BuzzCommunicationNotificationPresenter()
  private let interactionDeletionDeadline = BuzzInteractionDeletionDeadline(
    timeout: 5,
    deleteAllInteractions: { completion in
      INInteraction.deleteAll(completion: completion)
    },
    scheduleTimeout: { delay, action in
      DispatchQueue.global(qos: .utility).asyncAfter(
        deadline: .now() + delay,
        execute: action
      )
    }
  )
  /// Accounts, keys and cache from the app group and keychain group. Process-wide, so
  /// consecutive notifications reuse an organization assertion until it nears expiry.
  private static let environment = BuzzNotificationEnvironment(bundle: .main)
  // A session per notification keeps a long-lived extension process from reusing
  // connections that went stale when the network path changed (for example a VPN
  // coming up or dropping).
  private var session: URLSession?
  private var resolver: BuzzPushNotificationResolver?
  private var repair: BuzzGenericNotificationRepair?

  override func didReceive(
    _ request: UNNotificationRequest,
    withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
  ) {
    let receivedAt = Date()
    resolvedScope = nil
    setOwnContent(nil)
    handoff = BuzzNotificationHandoff(handler: contentHandler)
    guard let content = request.content.mutableCopy() as? UNMutableNotificationContent else {
      finish(request.content)
      return
    }
    // Workaround until https://github.com/block/buzz/pull/8431 lands.
    if content.sound == nil { content.sound = .default }
    // Shown if the relay can't be reached in time. The gateway's fixed body is meant
    // to be replaced and reads like an instruction to the user.
    content.body = "You have a new message."
    restrictedFallbackContent = Self.restrictedFallback(from: content)
    var cleanUserInfo = content.userInfo
    cleanUserInfo.removeValue(forKey: BuzzPushNavigationTarget.userInfoKey)
    cleanUserInfo.removeValue(forKey: BuzzNotificationReplyContext.userInfoKey)
    // Until the outcome is known, this content is delivered only if time runs out.
    content.userInfo = BuzzGenericNotificationMarker.setting(
      .expired(receivedAt: receivedAt), in: cleanUserInfo)
    // Only a resolved message offers Reply; the extension sets it below.
    content.categoryIdentifier = ""
    setBestAttempt(content)

    let configuration = URLSessionConfiguration.ephemeral
    // The relay's hosts set a Cloudflare cookie the extension must never send back.
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    let session = URLSession(configuration: configuration)
    self.session = session
    let environment = Self.environment
    environment.removeRevokedAccounts()
    let resolver = environment.makeResolver(session: session)
    self.resolver = resolver
    // Resolves this push and, with what the relays return for it, replaces generic
    // notifications earlier pushes left behind.
    let repair = environment.makeRepair(
      resolver: resolver,
      center: BuzzGenericRepairPlatform.serviceExtensionRepairs
        ? BuzzUserNotificationRepairCenter(
          selectedCommunityID: { environment.selectedCommunityID })
        : nil)
    self.repair = repair
    repair.run(
      ownPush: { [weak self] outcome in
        guard let self else { return }
        // Kept, not delivered yet: if time runs out during the repair, expiry
        // delivers it.
        self.setOwnContent(
          self.resolved(outcome, replacing: content, receivedAt: receivedAt))
      },
      completion: { [weak self] _ in
        guard let self else { return }
        // finish re-checks scope, authorization and age restriction.
        self.finish(self.contentToDeliver() ?? content)
      })
  }

  /// The content for this push now that its outcome is known. `fallback` is what
  /// expiry delivers meanwhile, and is left as it was prepared.
  private func resolved(
    _ outcome: BuzzPushResolveOutcome, replacing fallback: UNNotificationContent,
    receivedAt: Date
  ) -> UNNotificationContent {
    if let resolution = outcome.resolution {
      guard let scope = resolution.notificationScope, Self.environment.isCurrent(scope),
        resolver?.isStillAuthorized() == true
      else { return Self.restrictedFallback(from: fallback) }
      resolvedScope = scope
    }
    // A copy: the message, or the generic text saying what it waits on, with no
    // marker when a message was claimed and no later push will offer it again.
    let content = outcome.content(
      replacing: fallback, receivedAt: receivedAt,
      selectedCommunityID: Self.environment.selectedCommunityID)
    setBestAttempt(content)
    guard let resolution = outcome.resolution else { return content }
    return communicationPresenter.present(ordinaryContent: content, resolution: resolution)
  }

  private func setBestAttempt(_ content: UNNotificationContent) {
    bestAttemptLock.lock()
    defer { bestAttemptLock.unlock() }
    bestAttemptContent = content
  }

  private func setOwnContent(_ content: UNNotificationContent?) {
    bestAttemptLock.lock()
    defer { bestAttemptLock.unlock() }
    ownContent = content
  }

  /// This push's own content once its outcome is known, and until then what was
  /// prepared in case time runs out.
  private func contentToDeliver() -> UNNotificationContent? {
    bestAttemptLock.lock()
    defer { bestAttemptLock.unlock() }
    return ownContent ?? bestAttemptContent
  }

  override func serviceExtensionTimeWillExpire() {
    if let content = contentToDeliver() {
      finish(content)
    }
  }

  private func finish(_ content: UNNotificationContent) {
    // Cancelling on expiry also stops a retry that is running or about to start, and
    // a repair before it adds or removes anything more.
    repair?.cancel()
    resolver?.cancel()
    session?.invalidateAndCancel()
    session = nil
    handoff?.finish(
      resolvedScope.map {
        Self.environment.isCurrent($0) && resolver?.isStillAuthorized() != false
      } == false
        ? Self.restrictedFallback(from: content) : content,
      restrictedFallback: restrictedFallbackContent ?? Self.restrictedFallback(from: content),
      handoffIfAllowed: { deliver in
        BuzzAgeRestrictionSession.handoffIfAllowed(
          containerURL: Self.environment.containerURL, deliver: deliver)
      }
    ) { [self] in
      // The service deadline cannot wait for Intents cleanup. The safe content
      // has already been handed back synchronously, including on expiration.
      let center = UNUserNotificationCenter.current()
      center.removeAllDeliveredNotifications()
      center.removeAllPendingNotificationRequests()
      // The answers saved from the repair's request hold message text.
      Self.environment.removeSavedRepairAnswers()
      interactionCleanup.request { error in
        if error != nil { NSLog("Notification cleanup failed; age access is unchanged.") }
        center.removeAllDeliveredNotifications()
        center.removeAllPendingNotificationRequests()
      }
    }
  }

  private static func restrictedFallback(
    from content: UNNotificationContent
  ) -> UNMutableNotificationContent {
    let fallback =
      (content.mutableCopy() as? UNMutableNotificationContent)
      ?? UNMutableNotificationContent()
    fallback.title = "Buzz"
    fallback.subtitle = ""
    fallback.body = "Open Buzz to view this message."
    fallback.threadIdentifier = ""
    fallback.categoryIdentifier = ""
    var userInfo = fallback.userInfo
    userInfo.removeValue(forKey: BuzzPushNavigationTarget.userInfoKey)
    userInfo.removeValue(forKey: BuzzNotificationReplyContext.userInfoKey)
    // Deliberately generic, so a later run must not treat it as waiting on a relay.
    fallback.userInfo = BuzzGenericNotificationMarker.setting(nil, in: userInfo)
    return fallback
  }
}
