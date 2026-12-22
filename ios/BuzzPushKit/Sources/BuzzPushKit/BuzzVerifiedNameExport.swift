import CoreFoundation
import Foundation

/// One validated, app-provided frame. This does not grant a write permit or
/// interpret confirmation times. The store must admit the sign-in and order
/// successive frames; an unlisted sender is not evidence of absence.
struct BuzzVerifiedNameExport: Sendable {
  /// Address only. A malformed body may be attributable, but only the live
  /// native snapshot and its matching key can admit this route.
  struct Route: Sendable {
    let communityID: String
    let relayURL: String
    let account: String
    let notificationSessionID: String

    init?(arguments: [String: Any]) {
      guard arguments["section"] as? String == "verifiedNames",
        let communityID = arguments["communityId"] as? String, !communityID.isEmpty,
        communityID.utf8.prefix(1_025).count <= 1_024,
        let relayURL = arguments["relayUrl"] as? String,
        relayURL.utf8.prefix(2_049).count <= 2_048,
        BuzzPushPresentationCacheStore.canonicalRelayOrigin(relayURL) != nil,
        let account = arguments["account"] as? String,
        BuzzVerifiedNameExport.isLowerHex(account, length: 64),
        let session = arguments["notificationSessionId"] as? String,
        session.utf8.prefix(37).count == 36, UUID(uuidString: session) != nil
      else { return nil }
      self.communityID = communityID
      self.relayURL = relayURL
      self.account = account
      notificationSessionID = session
    }

    func currentScope(containerURL: URL, loadPrivateKey: (String) -> String?)
      -> BuzzNotificationCacheScope?
    {
      BuzzVerifiedNameAdmission.currentScope(containerURL: containerURL, communityID: communityID,
        relayURL: relayURL, account: account, notificationSessionID: notificationSessionID,
        loadPrivateKey: loadPrivateKey)
    }
  }

  struct Subject: Equatable, Sendable {
    enum Evidence: Equatable, Sendable {
      case absent
      /// An authentic withdrawal or malformed replacement has no name but
      /// retains its event identity and position in the relay's order. The
      /// name is the form the frame asked for (see `fullNames`).
      case head(id: String, createdAt: Int, name: String?)
    }

    let pubkey: String
    let confirmedAtMilliseconds: Int64
    let evidence: Evidence
  }

  static let maximumSubjects = 256

  /// What the committed record already holds, so decoding spends a signature
  /// check only on a head the store can use.
  struct Admission {
    /// The head id held for a subject under a signer. It passed the full check
    /// when it was admitted.
    var heldHead: (_ signer: String, _ subject: String) -> String? = { _, _ in nil }
    /// Whether a subject has any record under a signer, a head or an absence.
    var hasRecord: (_ signer: String, _ subject: String) -> Bool = { _, _ in false }
    /// How many subjects without a record the store can still add, in frame order.
    var room = Int.max
  }
  private static let projectionKind = 30382
  private static let maximumProjectionUnits = 4096

  let route: Route
  let authority: String?
  let authorityConfirmedAtMilliseconds: Int64
  let subjects: [Subject]

  /// Decode on the optional writer, not the method-channel or delivery path.
  /// The app sends its already confirmed discovery provenance; this only
  /// checks that it matches the configured relay, not that discovery occurred.
  /// `admission` describes the committed record. A head it already holds passed
  /// the signature check when it was admitted, and a head for a subject the
  /// store has no room to add is dropped there, so for both only the id is
  /// checked. Every other head gets the full check.
  init?(arguments: [String: Any], admission: Admission = Admission()) {
    guard let route = Route(arguments: arguments),
      let origin = arguments["discoveryOrigin"] as? String,
      Self.matchesHTTPSOrigin(origin, relayURL: route.relayURL),
      let authorityConfirmedAt = Self.integer(arguments["authorityConfirmedAt"]),
      let rawDisabled = arguments["disabled"] as? NSNumber,
      CFGetTypeID(rawDisabled) == CFBooleanGetTypeID(),
      let fullNames = Self.flag(arguments["fullNames"]),
      let heads = arguments["heads"] as? NSArray, heads.count <= Self.maximumSubjects,
      let absent = arguments["absent"] as? NSArray,
      absent.count <= Self.maximumSubjects - heads.count
    else { return nil }

    let authority: String?
    if rawDisabled.boolValue {
      guard arguments["authority"] is NSNull, heads.count == 0, absent.count == 0 else { return nil }
      authority = nil
    } else {
      guard let signer = arguments["authority"] as? String, Self.isLowerHex(signer, length: 64)
      else { return nil }
      authority = signer
    }

    var subjects: [Subject] = []
    subjects.reserveCapacity(heads.count + absent.count)
    var seen = Set<String>()
    // New subjects take the store's room in frame order, heads first, as
    // `BuzzVerifiedNameSnapshot` admits them.
    var room = admission.room
    for raw in heads {
      guard let authority,
        let fields = raw as? NSDictionary,
        let confirmedAt = Self.integer(fields["confirmedAt"]),
        let event = Self.projection(fields["event"], signer: authority),
        let address = event.tags.first(where: { $0.first == "d" }),
        address.count >= 2, Self.isLowerHex(address[1], length: 64),
        seen.insert(address[1]).inserted
      else { return nil }
      let authentic: Bool
      if admission.heldHead(authority, address[1]) == event.id {
        authentic = event.hasValidID()
      } else if admission.hasRecord(authority, address[1]) {
        authentic = event.hasValidIDAndSignature()
      } else if room > 0 {
        room -= 1
        authentic = event.hasValidIDAndSignature()
      } else {
        // The store has no room for this subject and drops its head unread.
        authentic = event.hasValidID()
      }
      guard authentic else { return nil }
      subjects.append(
        Subject(pubkey: address[1], confirmedAtMilliseconds: confirmedAt,
          evidence: .head(id: event.id, createdAt: event.createdAt,
            name: Self.label(in: event, subject: address[1], fullNames: fullNames))))
    }
    for raw in absent {
      guard let fields = raw as? NSDictionary,
        let pubkey = fields["pubkey"] as? String, Self.isLowerHex(pubkey, length: 64),
        let confirmedAt = Self.integer(fields["confirmedAt"]), seen.insert(pubkey).inserted
      else { return nil }
      subjects.append(Subject(pubkey: pubkey, confirmedAtMilliseconds: confirmedAt, evidence: .absent))
    }
    self.route = route
    self.authority = authority
    authorityConfirmedAtMilliseconds = authorityConfirmedAt
    self.subjects = subjects
  }

  private static func matchesHTTPSOrigin(_ origin: String, relayURL: String) -> Bool {
    guard relayURL.utf8.prefix(2_049).count <= 2_048,
      origin.utf8.prefix(2_049).count <= 2_048,
      let canonicalRelay = BuzzPushPresentationCacheStore.canonicalRelayOrigin(relayURL),
      let relay = URLComponents(string: canonicalRelay), relay.scheme?.lowercased() == "https",
      let claimed = URLComponents(string: origin), claimed.scheme?.lowercased() == "https",
      claimed.user == nil, claimed.password == nil, claimed.query == nil, claimed.fragment == nil,
      claimed.percentEncodedPath.isEmpty || claimed.percentEncodedPath == "/",
      relay.port != nil || relay.rangeOfPort == nil,
      claimed.port != nil || claimed.rangeOfPort == nil,
      let host = relay.host?.lowercased(), !host.isEmpty, claimed.host?.lowercased() == host
    else { return false }
    let port = relay.port ?? 443
    return (1...65_535).contains(port) && (claimed.port ?? 443) == port
  }

  /// The app's "Show people by" choice. A frame without it, from a build that
  /// predates the setting, asks for display names; any other type is malformed.
  private static func flag(_ raw: Any?) -> Bool? {
    guard let raw else { return false }
    guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID()
    else { return nil }
    return number.boolValue
  }

  private static func integer(_ raw: Any?) -> Int64? {
    guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
      !["d", "f"].contains(String(cString: number.objCType))
    else { return nil }
    return number as? Int64
  }

  private static func projection(_ raw: Any?, signer: String) -> VerifiedNostrEvent? {
    guard let fields = raw as? NSDictionary,
      let id = fields["id"] as? String, isLowerHex(id, length: 64),
      let pubkey = fields["pubkey"] as? String, isLowerHex(pubkey, length: 64), pubkey == signer,
      let sig = fields["sig"] as? String, isLowerHex(sig, length: 128),
      integer(fields["kind"]) == Int64(projectionKind),
      let seconds = integer(fields["created_at"]), let createdAt = Int(exactly: seconds),
      let content = fields["content"] as? String, let rawTags = fields["tags"] as? NSArray
    else { return nil }
    // Match the producer's content/tag bound before copying arrays or verifying
    // a signature. Count each tag and element, including empty ones.
    var remaining = maximumProjectionUnits
    func reserve(_ value: String, overhead: Int = 0) -> Bool {
      guard overhead <= remaining else { return false }
      remaining -= overhead
      let units = value.utf16.prefix(remaining + 1).count
      guard units <= remaining else { return false }
      remaining -= units
      return true
    }
    guard reserve(content), rawTags.count <= remaining else { return nil }
    var tags: [[String]] = []
    for rawTag in rawTags {
      guard remaining > 0, let rawTag = rawTag as? NSArray else { return nil }
      remaining -= 1
      guard rawTag.count <= remaining else { return nil }
      var tag: [String] = []
      for rawValue in rawTag {
        guard let value = rawValue as? String, reserve(value, overhead: 1) else { return nil }
        tag.append(value)
      }
      tags.append(tag)
    }
    return VerifiedNostrEvent(id: id, pubkey: pubkey, createdAt: createdAt, kind: projectionKind,
      tags: tags, content: content, sig: sig)
  }

  /// The head's display name, or its full name when `fullNames` and it has
  /// one, as the app's chats show it. Both are validated either way, so the
  /// choice never changes which heads are eligible.
  private static func label(in head: VerifiedNostrEvent, subject: String, fullNames: Bool)
    -> String?
  {
    guard head.content.isEmpty, [7, 8].contains(head.tags.count) else { return nil }
    let required: Set<String> = [
      "d", "p", "active", "display_name", "username", "issuer_label", "verified_at",
    ]
    var tags: [String: String] = [:]
    for tag in head.tags {
      guard tag.count == 2, required.contains(tag[0]) || tag[0] == "full_name",
        tags.updateValue(tag[1], forKey: tag[0]) == nil
      else { return nil }
    }
    guard tags["d"] == subject, tags["p"] == subject, tags["active"] == "true",
      let name = tags["display_name"], validName(name),
      let username = tags["username"], validUsername(username),
      let issuer = tags["issuer_label"], validName(issuer),
      tags["full_name"].map(validName) ?? true,
      let rawTime = tags["verified_at"], rawTime.utf8.allSatisfy({ (48...57).contains($0) }),
      let time = Int(rawTime), time <= head.createdAt
    else { return nil }
    return fullNames ? tags["full_name"] ?? name : name
  }

  private static func isLowerHex(_ value: String, length: Int) -> Bool {
    value.utf8.prefix(length + 1).count == length
      && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }

  private static func validUsername(_ value: String) -> Bool {
    (1...64).contains(value.utf8.count) && value.utf8.allSatisfy {
      (48...57).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
    }
  }

  private static func validName(_ value: String) -> Bool {
    let scalars = value.unicodeScalars
    guard (1...64).contains(scalars.count),
      scalars.first?.properties.isWhitespace == false,
      scalars.last?.properties.isWhitespace == false,
      value.utf8.elementsEqual(value.precomposedStringWithCanonicalMapping.utf8)
    else { return false }
    return !scalars.contains { scalar in
      switch scalar.properties.generalCategory {
      case .control, .format, .surrogate, .privateUse, .unassigned,
        .lineSeparator, .paragraphSeparator: true
      default: false
      }
    }
  }
}
