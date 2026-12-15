import BuzzPushKit
import Foundation
import Security

/// Keychain-backed endpoint grant storage. The opaque grant is never written to
/// UserDefaults or logs. Dart can read the closed record through the push bridge.
final class BuzzPushEndpointGrantKeychainStore: BuzzPushEndpointGrantStore {
  private static let service = "buzz.push.endpoint-grants"
  private static let recordsAccount = "records-buzz-push-v1"
  private static let pendingAccount = "pending-buzz-push-v1"

  private let accessGroup: String?
  private let snapshotContainerURL: URL?

  init(accessGroup: String?, snapshotContainerURL: URL? = nil) {
    self.accessGroup = accessGroup
    self.snapshotContainerURL = snapshotContainerURL
  }

  func records() throws -> [BuzzPushEndpointGrantRecord] {
    var query = baseQuery(account: Self.recordsAccount)
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return [] }
    guard status == errSecSuccess, let data = result as? Data else {
      throw keychainError(status, operation: "read")
    }
    do {
      return try JSONDecoder().decode([BuzzPushEndpointGrantRecord].self, from: data)
    } catch {
      throw NSError(
        domain: "BuzzPushEndpointGrantStore",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Stored endpoint grants are invalid: \(error)"]
      )
    }
  }

  func save(_ record: BuzzPushEndpointGrantRecord) throws {
    var all = try records()
    all.removeAll {
      $0.gatewayOrigin == record.gatewayOrigin && $0.relayOrigin == record.relayOrigin
    }
    all.append(record)
    try replaceValue(all, account: Self.recordsAccount)
  }

  func pendingEnrollment(
    gatewayOrigin: String,
    relayOrigin: String
  ) throws -> BuzzPushPendingEnrollmentRecord? {
    try pendingEnrollments().first {
      $0.gatewayOrigin == gatewayOrigin && $0.relayOrigin == relayOrigin
    }
  }

  func savePendingEnrollment(_ record: BuzzPushPendingEnrollmentRecord) throws {
    var all = try pendingEnrollments()
    all.removeAll {
      $0.gatewayOrigin == record.gatewayOrigin && $0.relayOrigin == record.relayOrigin
    }
    all.append(record)
    try replaceValue(all, account: Self.pendingAccount)
  }

  func removePendingEnrollment(
    gatewayOrigin: String,
    relayOrigin: String
  ) throws {
    var all = try pendingEnrollments()
    all.removeAll {
      $0.gatewayOrigin == gatewayOrigin && $0.relayOrigin == relayOrigin
    }
    try replaceValue(all, account: Self.pendingAccount)
  }

  private func pendingEnrollments() throws -> [BuzzPushPendingEnrollmentRecord] {
    var query = baseQuery(account: Self.pendingAccount)
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return [] }
    guard status == errSecSuccess, let data = result as? Data else {
      throw keychainError(status, operation: "read pending enrollment")
    }
    do {
      return try JSONDecoder().decode([BuzzPushPendingEnrollmentRecord].self, from: data)
    } catch {
      throw NSError(
        domain: "BuzzPushEndpointGrantStore",
        code: 2,
        userInfo: [NSLocalizedDescriptionKey: "Stored pending enrollments are invalid: \(error)"]
      )
    }
  }

  private func replaceValue<T: Encodable>(_ value: T, account: String) throws {
    let data = try JSONEncoder().encode(value)
    let updateStatus = SecItemUpdate(
      baseQuery(account: account) as CFDictionary,
      [kSecValueData as String: data] as CFDictionary
    )
    if updateStatus == errSecSuccess { return }
    guard updateStatus == errSecItemNotFound else {
      throw keychainError(updateStatus, operation: "update")
    }

    var add = baseQuery(account: account)
    add[kSecValueData as String] = data
    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    let addStatus = SecItemAdd(add as CFDictionary, nil)
    guard addStatus == errSecSuccess else {
      throw keychainError(addStatus, operation: "add")
    }
  }

  private func baseQuery(account: String) -> [String: Any] {
    var query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: Self.service,
      kSecAttrAccount as String: account,
    ]
    if let accessGroup, !accessGroup.isEmpty {
      query[kSecAttrAccessGroup as String] = accessGroup
    }
    return query
  }

  private func keychainError(_ status: OSStatus, operation: String) -> Error {
    NSError(
      domain: NSOSStatusErrorDomain,
      code: Int(status),
      userInfo: [
        NSLocalizedDescriptionKey:
          "Endpoint grant Keychain \(operation) failed: \(SecCopyErrorMessageString(status, nil) ?? "unknown" as CFString)"
      ]
    )
  }
}

extension BuzzPushEndpointGrantRecord {
  var flutterArguments: [String: Any] {
    let arguments: [String: Any] = [
      "relayOrigin": relayOrigin,
      "relayPubkey": relayPubkey,
      "installationId": installationId,
      "endpointGrant": endpointGrant,
      "endpointHash": endpointHash,
      "endpointEpoch": endpointEpoch,
      "generation": generation,
      "expiresAt": expiresAt,
    ]
    return arguments
  }
}

extension BuzzPushEndpointGrantKeychainStore: BuzzPushLifecycleStoring {
  func lifecycleState() throws -> BuzzPushLifecycleState? {
    var query = baseQuery(account: "lifecycle-buzz-push-v1")
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = result as? Data else {
      throw keychainError(status, operation: "read lifecycle")
    }
    let state = try JSONDecoder().decode(BuzzPushLifecycleState.self, from: data)
    guard UUID(uuidString: state.epoch) != nil,
      state.anchorKeyID == nil || state.anchorKeyID?.isEmpty == false,
      !state.adoptLegacy || state.anchorKeyID != nil,
      state.anchorKeyID == nil || !state.resetPending
    else {
      throw NSError(
        domain: "BuzzPushLifecycle", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Stored push lifecycle is invalid."])
    }
    return state
  }

  func saveLifecycleState(_ state: BuzzPushLifecycleState) throws {
    try replaceValue(state, account: "lifecycle-buzz-push-v1")
  }

  func legacyLifecycleGrants() throws -> [BuzzPushEndpointGrantRecord] {
    try records()
  }

  func resetLifecycleAuthority() throws {
    // resetPending is committed first. Partial writes are retried under the
    // same epoch before grants or enrollment journals can be used again.
    if let snapshotContainerURL {
      try BuzzPushPresentationCacheStore(containerURL: snapshotContainerURL)
        .replaceCommunities([])
    }
    try replaceValue([BuzzPushEndpointGrantRecord](), account: Self.recordsAccount)
    try replaceValue([BuzzPushPendingEnrollmentRecord](), account: Self.pendingAccount)
  }
}
