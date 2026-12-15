import BuzzPushKit
import Foundation
import Intents
import UserNotifications

final class NotificationService: UNNotificationServiceExtension {
  private var handoff: BuzzNotificationHandoff<UNNotificationContent>?
  private var resolvedScope: BuzzNotificationCacheScope?
  private var bestAttemptContent: UNMutableNotificationContent?
  /// What this push delivers, once its outcome is known. A repair may still be running.
  private var ownContent: UNNotificationContent?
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
    ownContent = nil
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
    bestAttemptContent = content
    var cleanUserInfo = content.userInfo
    cleanUserInfo.removeValue(forKey: BuzzPushNavigationTarget.userInfoKey)
    cleanUserInfo.removeValue(forKey: BuzzNotificationReplyContext.userInfoKey)
    // Until the outcome is known, this content is delivered only if time runs out.
    content.userInfo = BuzzGenericNotificationMarker.setting(
      .expired(receivedAt: receivedAt), in: cleanUserInfo)
    // Only a resolved message offers Reply; the extension sets it below.
    content.categoryIdentifier = ""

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
        self.ownContent = self.resolved(outcome, into: content, receivedAt: receivedAt)
      },
      completion: { [weak self] _ in
        guard let self else { return }
        // finish re-checks scope, authorization and age restriction.
        self.finish(self.ownContent ?? content)
      })
  }

  /// The content for this push now that its outcome is known.
  private func resolved(
    _ outcome: BuzzPushResolveOutcome, into content: UNMutableNotificationContent,
    receivedAt: Date
  ) -> UNNotificationContent {
    guard let resolution = outcome.resolution else {
      // Says what the generic notification is waiting on, or clears the marker when
      // a message was claimed and no later push will offer it again.
      content.userInfo = BuzzGenericNotificationMarker.setting(
        BuzzGenericNotificationMarker(outcome: outcome, receivedAt: receivedAt),
        in: content.userInfo)
      return content
    }
    guard let scope = resolution.notificationScope, Self.environment.isCurrent(scope),
      resolver?.isStillAuthorized() == true
    else { return Self.restrictedFallback(from: content) }
    resolvedScope = scope
    // Cleared before anything else, so content that expiry delivers part-way
    // through never shows a message and still carries the marker.
    content.userInfo = BuzzGenericNotificationMarker.setting(nil, in: content.userInfo)
    resolution.apply(to: content, selectedCommunityID: Self.environment.selectedCommunityID)
    bestAttemptContent = content
    return communicationPresenter.present(ordinaryContent: content, resolution: resolution)
  }

  override func serviceExtensionTimeWillExpire() {
    if let content = ownContent ?? bestAttemptContent {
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
