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
  }
}
