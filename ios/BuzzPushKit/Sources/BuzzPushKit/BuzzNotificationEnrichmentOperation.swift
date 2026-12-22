import Foundation

/// One notification's presentation deadline, independent of the lifetime of its fetches.
final class BuzzNotificationEnrichmentOperation {
  enum RefreshResult {
    /// The sender's newest profile, or nil when the request failed and it is unknown.
    case profile(VerifiedNostrEvent?)
    /// The relay answered and has no profile for the sender.
    case noProfile
    case channel(VerifiedNostrEvent?, VerifiedNostrEvent?)
  }
  typealias Refresh = (Bool, Bool, @escaping (RefreshResult) -> Void) -> Void
  private let event: VerifiedNostrEvent
  private let community: PushLeaseCommunity
  private let scope: BuzzNotificationCacheScope
  private let cache: BuzzNotificationCache
  typealias LoadAvatar = (
    String, BuzzNotificationCacheScope, @escaping (Result<Data, Error>) -> Void
  ) -> Void
  typealias ScheduleDeadline = (DispatchQueue, @escaping () -> Void) -> Void
  private let loadAvatar: LoadAvatar?
  private let scheduleDeadline: ScheduleDeadline
  private let scheduleVerifiedNameWait: ScheduleDeadline
  private let now: () -> Date
  private let isCurrent: () -> Bool
  private let refresh: Refresh
  typealias BeginVerifiedName = () -> (any BuzzVerifiedNameRead)?
  private let beginVerifiedName: BeginVerifiedName?
  /// Begun only once the first cache read leaves no fresh ordinary name, so a sender
  /// whose cached profile already names them costs no verified-name read.
  private var verifiedName: (any BuzzVerifiedNameRead)?
  private var completion: ((BuzzPushResolution?) -> Void)?
  private let queue = DispatchQueue(label: "buzz.notification.enrichment")
  private let workQueue = DispatchQueue(
    label: "buzz.notification.enrichment.storage", qos: .utility)
  private var pendingProfile = false
  private var pendingChannel = false
  private var avatarLoading = false
  /// This delivery's request confirmed that the sender has no profile.
  private var profileMissing = false
  private var verifiedNameSettled = false
  private var verifiedNameWaitStarted = false
  private var profile: BuzzNotificationMetadata?
  private var channel: BuzzNotificationMetadata?
  private var membership: BuzzNotificationMetadata?
  private var avatar: BuzzNotificationAvatar?

  init(
    event: VerifiedNostrEvent, community: PushLeaseCommunity, scope: BuzzNotificationCacheScope,
    cache: BuzzNotificationCache, avatarLoader: BuzzNotificationAvatarLoader?,
    now: @escaping () -> Date, isCurrent: @escaping () -> Bool,
    loadAvatar: LoadAvatar? = nil,
    scheduleDeadline: @escaping ScheduleDeadline = { queue, action in
      queue.asyncAfter(deadline: .now() + 1.5, execute: DispatchWorkItem(block: action))
    },
    scheduleVerifiedNameWait: @escaping ScheduleDeadline = { queue, action in
      queue.asyncAfter(
        deadline: .now() + BuzzNotificationEnrichmentOperation.verifiedNameWait,
        execute: DispatchWorkItem(block: action))
    },
    beginVerifiedName: BeginVerifiedName? = nil,
    refresh: @escaping Refresh, completion: @escaping (BuzzPushResolution?) -> Void
  ) {
    self.event = event
    self.community = community
    self.scope = scope
    self.cache = cache
    self.loadAvatar =
      loadAvatar
      ?? avatarLoader.map { loader in
        { source, scope, completion in
          loader.load(source: source, scope: scope, completion: completion)
        }
      }
    self.scheduleDeadline = scheduleDeadline
    self.scheduleVerifiedNameWait = scheduleVerifiedNameWait
    self.now = now
    self.isCurrent = isCurrent
    self.refresh = refresh
    self.beginVerifiedName = beginVerifiedName
    self.completion = completion
  }

  func start() {
    queue.async { [self] in
      scheduleDeadline(queue) { [self] in deliver() }
      readCache { [self] in
        // Nothing begins once the deadline has delivered.
        if completion != nil && !cachedOrdinaryNameIsFresh { verifiedName = beginVerifiedName?() }
        verifiedName?.whenSettled(on: queue) { [self] in
          verifiedNameSettled = true
          deliverIfReady()
        }
        let refreshProfile = profile?.isFresh(at: now()) != true
        let refreshChannel =
          channelID != nil
          && (channel?.isFresh(at: now()) != true || membership?.isFresh(at: now()) != true)
        if refreshProfile || refreshChannel {
          pendingProfile = refreshProfile
          pendingChannel = refreshChannel
          refresh(refreshProfile, refreshChannel) { [self] result in
            workQueue.async { [self] in
              if isCurrent() {
                do {
                  switch result {
                  case .profile(let profile):
                    if let profile { try cache.save(event: profile, scope: scope) }
                  case .noProfile: break
                  case .channel(let channel, let membership):
                    try cache.saveChannel(channel: channel, membership: membership, scope: scope)
                  }
                } catch { report(error) }
              }
              readCache { [self] in
                switch result {
                case .profile: pendingProfile = false
                case .noProfile:
                  pendingProfile = false
                  profileMissing = true
                case .channel: pendingChannel = false
                }
                if !pendingProfile { fetchAvatar() }
              }
            }
          }
          if !pendingProfile { fetchAvatar() }
        } else {
          fetchAvatar()
        }
      }
    }
  }

  private var channelID: String? {
    BuzzPushNotificationResolver.tagValue("h", in: event)
  }

  private func readCache(completion: @escaping () -> Void) {
    workQueue.async { [self] in
      var loaded = BuzzNotificationCache.Presentation()
      do {
        loaded = try cache.presentation(
          scope: scope, sender: event.pubkey,
          channelID: channelID, authority: community.relayMetadataPubkey?.lowercased())
      } catch { report(error) }
      let snapshot = loaded
      queue.async { [self] in
        profile = snapshot.profile
        avatar = snapshot.avatar
        channel = snapshot.channel
        membership = snapshot.membership
        completion()
      }
    }
  }

  private var avatarIsFresh: Bool {
    guard let avatar else { return false }
    let age = now().timeIntervalSince(avatar.savedAt)
    return age >= 0 && age < BuzzNotificationMetadata.freshness
  }

  private func fetchAvatar() {
    guard !avatarLoading else { return }
    guard isCurrent(), let profile, let source = BuzzNotificationCache.picture(profile.event),
      avatar?.source != source || !avatarIsFresh, let loadAvatar
    else {
      deliverIfReady()
      return
    }
    avatarLoading = true
    // Decoding and persistence cannot occupy the delivery deadline's queue.
    workQueue.async { [self] in
      let requestID: String
      do {
        guard
          let registered = try cache.beginAvatarRequest(
            profileID: profile.event.id, pubkey: event.pubkey, scope: scope)
        else {
          readCache { [self] in
            avatarLoading = false
            deliverIfReady()
          }
          return
        }
        requestID = registered
      } catch {
        report(error)
        readCache { [self] in
          avatarLoading = false
          deliverIfReady()
        }
        return
      }
      loadAvatar(source, scope) { [self] result in
        workQueue.async { [self] in
          switch result {
          case .success(let data):
            do {
              try cache.saveAvatar(
                data, source: source, profileID: profile.event.id, requestID: requestID,
                pubkey: event.pubkey, scope: scope)
            } catch { report(error) }
          case .failure(let error): report(error)
          }
          readCache { [self] in
            avatarLoading = false
            deliverIfReady()
          }
        }
      }
    }
  }

  private func deliverIfReady() {
    guard !pendingProfile && !pendingChannel && !avatarLoading else { return }
    // Only a sender with no ordinary name waits for the verified-name read, for at
    // most `verifiedNameWait` once everything else is ready, and the deadline still
    // bounds the whole delivery.
    if verifiedName != nil && !verifiedNameSettled && verifiedNameMayFill {
      guard !verifiedNameWaitStarted else { return }
      verifiedNameWaitStarted = true
      scheduleVerifiedNameWait(queue) { [self] in
        verifiedNameSettled = true
        deliverIfReady()
      }
      return
    }
    deliver()
  }

  /// The longest a sender with no ordinary name waits for the local verified-name
  /// read after the rest of the notification is ready. A read that isn't done by
  /// then leaves the notification without a sender label.
  static let verifiedNameWait: TimeInterval = 0.05

  /// A verified name may label only a sender with no ordinary name: a fresh profile
  /// without one, or no profile at all once the relay has said so. A sender whose
  /// profile is unknown, or known only from a stale copy, keeps the ordinary
  /// presentation, so the same person never shows under two different names.
  private var verifiedNameMayFill: Bool {
    guard let profile else { return profileMissing }
    return profile.isFresh(at: now())
      && BuzzPushPresentationCacheStore.profileMetadata(profile.event).displayName == nil
  }

  /// The cached profile is fresh and names the sender, so no verified name can label
  /// this delivery: a fresh profile isn't refreshed, and its own name always wins.
  private var cachedOrdinaryNameIsFresh: Bool {
    guard let profile, profile.isFresh(at: now()) else { return false }
    return BuzzPushPresentationCacheStore.profileMetadata(profile.event).displayName != nil
  }

  private func deliver() {
    guard let completion else { return }
    self.completion = nil
    guard isCurrent() else {
      verifiedName?.cancel()
      completion(nil)
      return
    }
    // The verified name is taken once, as the ordinary presentation is chosen, and it
    // can label only a sender with no ordinary name. If it isn't ready by the deadline,
    // the notification has no sender label and nothing later replaces it.
    let readyVerifiedName = verifiedName?.takeIfReady(at: now())
    verifiedName?.cancel()
    let fillName = verifiedNameMayFill ? readyVerifiedName : nil
    let cachedProfile = profile.map { record in
      let metadata = BuzzPushPresentationCacheStore.profileMetadata(record.event)
      return BuzzPushCachedProfile(
        communityID: community.id, relayOrigin: scope.relayOrigin,
        pubkey: event.pubkey, displayName: metadata.displayName,
        pictureHash: metadata.pictureHash, avatarPNG: avatar?.data,
        eventID: record.event.id, eventCreatedAt: record.event.createdAt,
        cachedAt: Int(record.checkedAt.timeIntervalSince1970))
    }
    let cachedChannel = community.relayMetadataPubkey.flatMap {
      BuzzPushNotificationResolver.ephemeralChannel(
        metadataEvent: channel?.event, membershipEvent: membership?.event, cached: nil,
        communityID: community.id, relayOrigin: scope.relayOrigin, relayMetadataPubkey: $0,
        cachedAt: Int(now().timeIntervalSince1970))
    }
    completion(
      BuzzPushNotificationResolver.makeResolution(
        event: event, community: community, profile: cachedProfile, channel: cachedChannel,
        verifiedName: fillName))
  }

  private func report(_ error: Error) {
    // These records are a rebuildable cache. Failure is observable, and the
    // next notification retries rather than treating it as an authoritative empty profile.
    NSLog("Notification enrichment failed: %@", String(describing: error))
  }
}
