import Foundation
import Security
import XCTest

@testable import BuzzPushKit

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

final class BuzzGenericNotificationRepairTests: XCTestCase {
  private typealias Fixtures = BuzzPushNotificationResolverTests

  func testAKeyTheKeychainCantReadYetIsNotTakenForAMissingOne() {
    let stored = Data(Fixtures.privateKey.utf8)
    let rows: [(name: String, status: OSStatus, data: Data?, expected: BuzzSigningKeyRead)] = [
      ("the key is stored", errSecSuccess, stored, .key(Fixtures.privateKey)),
      ("no key is stored", errSecItemNotFound, nil, .missing),
      ("what is stored is not text", errSecSuccess, Data([0xFF]), .missing),
      ("the keychain is locked after a restart", errSecInteractionNotAllowed, nil, .unavailable),
      ("the keychain fails some other way", errSecNotAvailable, nil, .unavailable),
    ]
    for row in rows {
      XCTAssertEqual(
        BuzzSigningKeyRead.keychain(status: row.status, data: row.data), row.expected, row.name)
    }

    // What the cache is told of a community's store for each read. Only a community
    // that is still signed in can have a key that is merely unreadable.
    let community = PushLeaseCommunity(
      id: "community-a", name: "a", relayUrl: "https://a.example", pubkey: Fixtures.ownPubkey,
      policies: [], notificationSessionID: "test-session")
    let scope = BuzzNotificationCacheScope(community: community)!
    let stores:
      [(name: String, signedIn: Bool, key: BuzzSigningKeyRead, expected: BuzzNotificationCacheStanding)] =
        [
          ("signed in, with its key", true, .key(Fixtures.privateKey), .current),
          ("signed in, and the key can't be read for now", true, .unavailable, .keyUnavailable),
          ("signed in, with no key stored", true, .missing, .revoked),
          ("signed in, with another account's key", true, .key(Fixtures.profilePrivateKey), .revoked),
          ("signed out, and the key can't be read for now", false, .unavailable, .revoked),
          ("signed out, with its key still stored", false, .key(Fixtures.privateKey), .revoked),
        ]
    for row in stores {
      XCTAssertEqual(
        BuzzNotificationEnvironment.standing(
          scope, communities: row.signedIn ? [community] : [], key: row.key),
        row.expected, row.name)
    }
  }
}
