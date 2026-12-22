import CryptoKit
import Foundation
import Testing

@testable import BuzzPushKit

@Suite("Verified-name export wire")
struct BuzzVerifiedNameExportTests {
  @Test("The Flutter wire distinguishes signed heads, absence, signer refresh and disable")
  func flutterFrames() throws {
    let frames = try capturedFrames()
    let named = try #require(BuzzVerifiedNameExport(arguments: frames[0]))
    let signerOnly = try #require(BuzzVerifiedNameExport(arguments: frames[1]))
    let withdrawn = try #require(BuzzVerifiedNameExport(arguments: frames[2]))
    let disabled = try #require(BuzzVerifiedNameExport(arguments: frames[3]))
    let sender = String(repeating: "a", count: 64)
    let signer = "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
    let first = try eventMap(frames[0])
    let second = try eventMap(frames[2])
    let firstID = try #require(first["id"] as? String)
    let secondID = try #require(second["id"] as? String)
    #expect(named.route.communityID == "community")
    #expect(named.route.relayURL == "https://relay.example.org")
    #expect(named.route.account == String(repeating: "f", count: 64))
    #expect(named.route.notificationSessionID == "00000000-0000-4000-8000-000000000001")
    #expect(named.authority == signer)
    #expect(named.authorityConfirmedAtMilliseconds == 1_797_350_680_123)
    #expect(named.subjects == [
      .init(pubkey: sender, confirmedAtMilliseconds: 1_797_350_680_124,
        evidence: .head(id: firstID, createdAt: 1_700_000_001, name: "José Example")),
      .init(pubkey: String(repeating: "b", count: 64), confirmedAtMilliseconds: 1_797_350_680_125,
        evidence: .absent),
    ])
    #expect(signerOnly.authority == signer && signerOnly.subjects.isEmpty)
    #expect(withdrawn.subjects == [
      .init(pubkey: sender, confirmedAtMilliseconds: 1_797_350_680_126,
        evidence: .head(id: secondID, createdAt: 1_700_000_002, name: nil)),
    ])
    #expect(disabled.authority == nil && disabled.subjects.isEmpty)
    #expect(disabled.authorityConfirmedAtMilliseconds == 1_797_350_680_127)
  }

  @Test("Only HTTPS on the configured relay's effective origin is eligible")
  func matchingOrigin() throws {
    let base = try capturedFrames()[1]
    let cases: [(String, String, Bool)] = [
      ("wss://RELAY.example.org:443/", "https://relay.example.org", true),
      ("https://relay.example.org", "https://relay.example.org:443/", true),
      ("https://relay.example.org:8443", "https://relay.example.org:8443", true),
      ("https://relay.example.org:8443", "https://relay.example.org", false),
      ("https://relay.example.org", "https://elsewhere.example.org", false),
      ("https://relay.example.org", "https://relay.example.org:123456789012345678901234", false),
      ("https://relay.example.org", "https://user@relay.example.org", false),
      ("https://relay.example.org", "https://relay.example.org/?query=1", false),
      ("https://relay.example.org", "https://relay.example.org/location", false),
      ("https://relay.example.org", "http://relay.example.org", false),
      ("https://relay.example.org", "wss://relay.example.org", false),
      ("ws://relay.example.org", "https://relay.example.org", false),
    ]
    for (relay, origin, allowed) in cases {
      var wire = base
      wire["relayUrl"] = relay
      wire["discoveryOrigin"] = origin
      #expect((BuzzVerifiedNameExport(arguments: wire) != nil) == allowed,
        "Saved relay \(relay), confirmed origin \(origin)")
    }
  }

  @Test("Frames reject ill-typed clocks, ambiguous subjects and over-cap input")
  func boundedFrame() throws {
    let frames = try capturedFrames()
    let cases: [(field: String, value: Any?)] = [
      ("section", "communities"),
      ("communityId", String(repeating: "é", count: 513)),
      ("notificationSessionId", "legacy-before-first-sync-v1"),
      ("account", String(repeating: "F", count: 64)),
      ("authority", NSNull()),
      ("authority", String(repeating: "z", count: 64)),
      ("authorityConfirmedAt", true),
      ("authorityConfirmedAt", NSNumber(value: 1.0)),
      ("authorityConfirmedAt", NSNumber(value: UInt64.max)),
      ("disabled", NSNumber(value: 0)),
      ("disabled", true),
      ("fullNames", NSNumber(value: 1)),
      ("fullNames", "true"),
      ("fullNames", NSNull()),
      ("heads", nil),
      ("absent", [["pubkey": String(repeating: "b", count: 64), "confirmedAt": false]]),
    ]
    for (field, value) in cases {
      var wire = frames[0]
      wire[field] = value
      #expect(BuzzVerifiedNameExport(arguments: wire) == nil, "Rejected \(field)")
    }
    var incompleteDisable = frames[3]
    incompleteDisable.removeValue(forKey: "authority")
    #expect(BuzzVerifiedNameExport(arguments: incompleteDisable) == nil)

    var wire = frames[0]
    let absent: [[String: Any]] = (1..<256).map {
      ["pubkey": String(format: "%064x", $0), "confirmedAt": Int64(1_797_350_680_125)]
    }
    wire["absent"] = absent
    #expect(BuzzVerifiedNameExport(arguments: wire)?.subjects.count == 256)
    wire["absent"] = absent + [["pubkey": String(repeating: "b", count: 64), "confirmedAt": 1]]
    #expect(BuzzVerifiedNameExport(arguments: wire) == nil)
    wire["absent"] = [["pubkey": String(repeating: "a", count: 64), "confirmedAt": 1]]
    #expect(BuzzVerifiedNameExport(arguments: wire) == nil)
  }

  @Test("Rejects unproven projections but keeps a signed malformed winner as a head without a label")
  func projectionProof() throws {
    let base = try capturedFrames()[0]
    let first = try eventMap(base)
    let broken: [(String, Any)] = [
      ("id", String(repeating: "1", count: 64)),
      ("sig", String(repeating: "1", count: 128)),
    ]
    for (key, value) in broken {
      var event = first
      event[key] = value
      #expect(BuzzVerifiedNameExport(arguments: replacingHead(in: base, with: event)) == nil,
        "Rejected an altered \(key)")
    }
    var mismatched = base
    mismatched["authority"] = String(repeating: "b", count: 64)
    #expect(BuzzVerifiedNameExport(arguments: mismatched) == nil)

    let tags = try #require(first["tags"] as? [[String]])
    let decomposed = tags.map { $0.first == "display_name" ? ["display_name", "Jose\u{0301}"] : $0 }
    let malformed = try signedMap(tags: decomposed)
    let malformedID = try #require(malformed["id"] as? String)
    let parsed = try #require(BuzzVerifiedNameExport(arguments: replacingHead(in: base, with: malformed)))
    #expect(parsed.subjects.first?.evidence == .head(id: malformedID, createdAt: 1_700_000_003,
      name: nil))

    let wrongKind = try signedMap(tags: tags, kind: 0)
    let noAddress = try signedMap(tags: tags.filter { $0.first != "d" })
    let oversized = try signedMap(tags: tags, content: String(repeating: "é", count: 4_096))
    let overTagBudget = try signedMap(tags: tags + Array(repeating: [], count: 4_096))
    for event in [wrongKind, noAddress, oversized, overTagBudget] {
      #expect(BuzzVerifiedNameExport(arguments: replacingHead(in: base, with: event)) == nil)
    }
  }

  @Test("The name choice picks a signed head's full name, falling back to its display name")
  func nameChoice() throws {
    let base = try capturedFrames()[0]
    let tags = try #require(try eventMap(base)["tags"] as? [[String]])
    let full = try signedMap(tags: tags + [["full_name", "José María Example"]])
    let badFull = try signedMap(tags: tags + [["full_name", " José"]])
    let plain = try signedMap(tags: tags)
    func name(_ event: [String: Any], fullNames: Bool?) throws -> String? {
      var wire = replacingHead(in: base, with: event)
      wire["fullNames"] = fullNames
      let frame = try #require(BuzzVerifiedNameExport(arguments: wire))
      guard case .head(_, _, let name) = try #require(frame.subjects.first?.evidence)
      else { Issue.record("Expected a head"); return nil }
      return name
    }
    #expect(try name(full, fullNames: true) == "José María Example")
    #expect(try name(full, fullNames: false) == "José Example")
    #expect(try name(full, fullNames: nil) == "José Example",
      "A frame from a build before the setting asks for display names")
    #expect(try name(plain, fullNames: true) == "José Example")
    // As in the app, an invalid full name makes the head unusable in either form.
    #expect(try name(badFull, fullNames: true) == nil)
    #expect(try name(badFull, fullNames: false) == nil)
  }

  private func capturedFrames() throws -> [[String: Any]] {
    try #require(JSONSerialization.jsonObject(with: Data(Self.dartWire.utf8)) as? [[String: Any]])
  }

  private func eventMap(_ frame: [String: Any]) throws -> [String: Any] {
    let first = try #require((frame["heads"] as? [[String: Any]])?.first)
    return try #require(first["event"] as? [String: Any])
  }

  private func replacingHead(in frame: [String: Any], with event: [String: Any]) -> [String: Any] {
    var result = frame
    result["heads"] = [["event": event, "confirmedAt": Int64(1_797_350_680_128)]]
    return result
  }

  private func signedMap(tags: [[String]], kind: Int = 30382, content: String = "") throws
    -> [String: Any]
  {
    let secret = Array(repeating: UInt8(0), count: 31) + [1]
    let signer = VerifiedNostrEvent.hex(try NostrSchnorr.publicKey(secret: secret))
    let at = 1_700_000_003
    let bytes = try VerifiedNostrEvent.canonicalSerialization(
      pubkey: signer, createdAt: at, kind: kind, tags: tags, content: content)
    let digest = Array(SHA256.hash(data: bytes))
    let signature = try NostrSchnorr.sign(message: digest, secret: secret,
      auxiliaryRandomness: Array(repeating: 0, count: 32))
    return ["id": VerifiedNostrEvent.hex(digest), "pubkey": signer, "created_at": at,
      "kind": kind, "tags": tags, "content": content, "sig": VerifiedNostrEvent.hex(signature)]
  }

  // Captured from verifiedNamesPushPayload after a StandardMethodCodec
  // round trip. All accounts, relay origins and signatures here are fixtures.
  private static let dartWire = #"""
  [
    {
      "section": "verifiedNames",
      "communityId": "community",
      "notificationSessionId": "00000000-0000-4000-8000-000000000001",
      "relayUrl": "https://relay.example.org",
      "account": "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
      "discoveryOrigin": "https://relay.example.org",
      "authority": "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798",
      "authorityConfirmedAt": 1797350680123,
      "disabled": false,
      "fullNames": false,
      "heads": [
        {
          "event": {
            "id": "373f7a24fe7fbf7317d1f3eb22cd3bf6e2c5a62cd8603c8c34019d544a906db0",
            "pubkey": "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798",
            "created_at": 1700000001,
            "kind": 30382,
            "tags": [
              ["d", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"],
              ["p", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"],
              ["active", "true"],
              ["display_name", "José Example"],
              ["username", "jose"],
              ["issuer_label", "Example"],
              ["verified_at", "1700000000"]
            ],
            "content": "",
            "sig": "da1d57e9aeb385651f2bb318664bd2a3310f18aaceb0bf66c7b9a589972be6724d80549edd4279b48eb4adfd9a9b5f98581a5df328e30917bed1381114a5740e"
          },
          "confirmedAt": 1797350680124
        }
      ],
      "absent": [
        {
          "pubkey": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
          "confirmedAt": 1797350680125
        }
      ]
    },
    {
      "section": "verifiedNames",
      "communityId": "community",
      "notificationSessionId": "00000000-0000-4000-8000-000000000001",
      "relayUrl": "https://relay.example.org",
      "account": "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
      "discoveryOrigin": "https://relay.example.org",
      "authority": "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798",
      "authorityConfirmedAt": 1797350680123,
      "disabled": false,
      "fullNames": false,
      "heads": [],
      "absent": []
    },
    {
      "section": "verifiedNames",
      "communityId": "community",
      "notificationSessionId": "00000000-0000-4000-8000-000000000001",
      "relayUrl": "https://relay.example.org",
      "account": "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
      "discoveryOrigin": "https://relay.example.org",
      "authority": "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798",
      "authorityConfirmedAt": 1797350680123,
      "disabled": false,
      "fullNames": false,
      "heads": [
        {
          "event": {
            "id": "e070bc4bac522c725f8fd2d681195cc36534633b880e061f0ffc79f02d1d3de6",
            "pubkey": "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798",
            "created_at": 1700000002,
            "kind": 30382,
            "tags": [
              ["d", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"],
              ["p", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"],
              ["active", "false"]
            ],
            "content": "",
            "sig": "c0d67ba95f3135f210ef47343cc4c70b0c1464b492ce27496035b0ec2c9e7ae87d9b4968c740873d60cc96ee867b6e7bebd8e6d5a089b20a0b5540df6be8d0ae"
          },
          "confirmedAt": 1797350680126
        }
      ],
      "absent": []
    },
    {
      "section": "verifiedNames",
      "communityId": "community",
      "notificationSessionId": "00000000-0000-4000-8000-000000000001",
      "relayUrl": "https://relay.example.org",
      "account": "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
      "discoveryOrigin": "https://relay.example.org",
      "authority": null,
      "authorityConfirmedAt": 1797350680127,
      "disabled": true,
      "fullNames": false,
      "heads": [],
      "absent": []
    }
  ]
  """#
}
