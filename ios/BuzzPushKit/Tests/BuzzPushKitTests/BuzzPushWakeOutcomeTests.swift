import Foundation
import XCTest

@testable import BuzzPushKit

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

final class BuzzPushWakeOutcomeTests: XCTestCase {
  private struct Fixture: Decodable {
    struct Case: Decodable {
      let name: String
      let record: [String: AnyDecodable]
    }
    let cases: [Case]
  }

  /// Decodes any JSON value so a fixture record can be compared as plain JSON.
  private struct AnyDecodable: Decodable {
    let value: Any
    init(from decoder: Decoder) throws {
      let container = try decoder.singleValueContainer()
      if let int = try? container.decode(Int64.self) {
        value = int
      } else {
        value = try container.decode(String.self)
      }
    }
  }

  private static let fixtureURL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .appendingPathComponent("../../../../test-fixtures/push-wake-outcomes.json")

  func testEncodesEachSharedFixtureRecordExactly() throws {
    let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: Self.fixtureURL))
    XCTAssertFalse(fixture.cases.isEmpty)
    for testCase in fixture.cases {
      let record = testCase.record.mapValues(\.value)
      let outcome = BuzzPushWakeOutcome(
        result: try XCTUnwrap(
          BuzzPushWakeOutcome.Result(rawValue: try XCTUnwrap(record["outcome"] as? String))),
        reason: (record["reason"] as? String).map { try! XCTUnwrap(.init(rawValue: $0)) },
        failure: (record["failure"] as? String).map { try! XCTUnwrap(.init(rawValue: $0)) },
        receivedAt: Date(
          timeIntervalSince1970: Double(try XCTUnwrap(record["received_at_ms"] as? Int64)) / 1000),
        durationMillis: try XCTUnwrap(record["duration_ms"] as? Int64))

      let encoded = try XCTUnwrap(
        JSONSerialization.jsonObject(with: JSONEncoder().encode(outcome)) as? NSDictionary)
      XCTAssertEqual(encoded, record as NSDictionary, testCase.name)
      XCTAssertEqual(
        try JSONDecoder().decode(
          BuzzPushWakeOutcome.self, from: JSONSerialization.data(withJSONObject: record)),
        outcome, testCase.name)
    }
  }

  func testStoreKeepsTheNewestRecordsUpToItsLimit() throws {
    let container = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    addTeardownBlock { try? FileManager.default.removeItem(at: container) }
    let store = BuzzPushWakeOutcomeStore(containerURL: container, maximumRecords: 3)
    // Something else in the folder is neither read nor dropped.
    try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
    try Data().write(to: store.directory.appendingPathComponent("unrelated.tmp"))

    let record = "0001797000000005-\(UUID().uuidString).json"
    let orphan = store.directory.appendingPathComponent(record + ".sb-e570b677-LL7AL7")
    let fresh = store.directory.appendingPathComponent(record + ".sb-e570b677-T2tzrr")
    try Data().write(to: orphan)
    try FileManager.default.setAttributes(
      [.modificationDate: Date.distantPast], ofItemAtPath: orphan.path)
    try Data().write(to: fresh)

    // Saved out of order: the arrival time decides which are oldest.
    for seconds in [1_797_000_004, 1_797_000_001, 1_797_000_005, 1_797_000_002, 1_797_000_003] {
      try store.save(
        BuzzPushWakeOutcome(
          result: .shown, receivedAt: Date(timeIntervalSince1970: Double(seconds)),
          durationMillis: 10))
    }

    let names = try FileManager.default.contentsOfDirectory(atPath: store.directory.path).sorted()
    XCTAssertEqual(names.filter { $0.hasSuffix(".json") }.count, 3)
    XCTAssertTrue(names.contains("unrelated.tmp"))
    XCTAssertTrue(names.contains(fresh.lastPathComponent))
    XCTAssertFalse(names.contains(orphan.lastPathComponent))
    let kept = try names.filter { $0.hasSuffix(".json") }.map {
      try JSONDecoder().decode(
        BuzzPushWakeOutcome.self,
        from: Data(contentsOf: store.directory.appendingPathComponent($0)))
    }
    XCTAssertEqual(kept.map(\.receivedAtMillis), [1_797_000_003_000, 1_797_000_004_000, 1_797_000_005_000])
    XCTAssertEqual(store.directory.lastPathComponent, BuzzPushWakeOutcomeStore.directoryName)
  }

  func testTallyNamesWhyAWakeEndedGeneric() {
    typealias Reason = BuzzPushWakeOutcome.Reason
    typealias Failure = BuzzPushWakeOutcome.Failure
    let rows: [(String, (BuzzPushWakeTally) -> Void, Reason, Failure?)] = [
      ("nothing asked", { _ in }, .notQueried, nil),
      ("every relay answered", { $0.noteAsked(communities: 2) }, .nothingNew, nil),
      ("a relay failed", { $0.noteAsked(communities: 1); $0.noteFailure(.other) }, .relayFailed, .other),
      (
        "a timeout outranks a refused sign-in",
        {
          $0.noteAsked(communities: 3)
          $0.noteFailure(.other)
          $0.noteFailure(.authRefused)
          $0.noteFailure(.timeout)
        }, .relayFailed, .timeout
      ),
      (
        "a refused sign-in outranks other failures",
        { $0.noteAsked(communities: 2); $0.noteFailure(.other); $0.noteFailure(.authRefused) },
        .relayFailed, .authRefused
      ),
      (
        "a picked message outranks a failed relay",
        { $0.noteAsked(communities: 2); $0.noteFailure(.timeout); $0.noteClaimed() },
        .unshowable, nil
      ),
    ]
    for (name, note, reason, failure) in rows {
      let tally = BuzzPushWakeTally()
      note(tally)
      XCTAssertEqual(tally.genericReason.0, reason, name)
      XCTAssertEqual(tally.genericReason.1, failure, name)
    }
  }
}

/// The resolver's part: what it tells the tally on each way a query can end.
extension BuzzPushNotificationResolverTests {
  func testTallyCountsNoCommunityAsNotQueried() {
    let tally = BuzzPushWakeTally()

    XCTAssertNil(resolve(makeResolver(communitiesData: nil, tally: tally)))
    XCTAssertEqual(tally.genericReason.0, .notQueried)
  }

  func testTallyCountsHowARelayQueryFailed() throws {
    let rows: [(String, (URLRequest) throws -> (HTTPURLResponse, Data), BuzzPushWakeOutcome.Reason, BuzzPushWakeOutcome.Failure?)] = [
      ("refused sign-in", { Self.response($0, status: 401, data: Data()) }, .relayFailed, .authRefused),
      ("forbidden", { Self.response($0, status: 403, data: Data()) }, .relayFailed, .authRefused),
      ("server error", { Self.response($0, status: 503, data: Data()) }, .relayFailed, .other),
      (
        "relay query deadline",
        { Self.response($0, status: 503, data: Data(#"{"error":"query timed out"}"#.utf8)) },
        .relayFailed, .timeout
      ),
      (
        "relay deadline in an oversized body",
        {
          Self.response(
            $0, status: 503,
            data: Data((#"{"error":"query timed out"}"# + String(repeating: " ", count: 4096)).utf8))
        },
        .relayFailed, .other
      ),
      ("unreadable answer", { Self.response($0, status: 200, data: Data("no".utf8)) }, .relayFailed, .other),
      ("timed out twice", { _ in throw URLError(.timedOut) }, .relayFailed, .timeout),
      ("offline", { _ in throw URLError(.notConnectedToInternet) }, .relayFailed, .other),
      ("nothing in the answer", { Self.response($0, status: 200, data: Data("[]".utf8)) }, .nothingNew, nil),
    ]
    for (name, handler, reason, failure) in rows {
      URLProtocolStub.reset()
      URLProtocolStub.handler = handler
      let tally = BuzzPushWakeTally()

      XCTAssertNil(
        resolve(makeResolver(communitiesData: try snapshotData([community()]), tally: tally)), name)
      XCTAssertEqual(tally.genericReason.0, reason, name)
      XCTAssertEqual(tally.genericReason.1, failure, name)
    }
  }
}
