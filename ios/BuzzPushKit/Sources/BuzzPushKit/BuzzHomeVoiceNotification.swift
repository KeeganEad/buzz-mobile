import Foundation

/// The foreground Home turn already presents signed messages arriving in its active Bestie DM.
public struct BuzzHomeVoiceNotification: Sendable {
  let communityID: String
  let channelID: String
  let sender: String
  let acceptedReply: String?
  let observeDirect: Bool
  public let expires: Date

  public init(communityID: String, channelID: String, sender: String, acceptedReply: String?, observeDirect: Bool, expires: Date) {
    self.communityID = communityID
    self.channelID = channelID
    self.sender = sender
    self.acceptedReply = acceptedReply
    self.observeDirect = observeDirect
    self.expires = expires
  }

  public func matches(_ target: BuzzPushNavigationTarget, reference: [String: String], requestID: String, now: Date) -> Bool {
    guard expires > now, target.communityID == communityID, target.channelID == channelID,
      reference["sender"] == sender else { return false }
    if let acceptedReply { return target.eventID == acceptedReply }
    if let parent = reference["parent"] { return parent == requestID }
    return observeDirect
  }
}
