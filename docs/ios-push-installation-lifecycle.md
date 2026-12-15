# iOS push installation ownership

The iOS relay lease address is installation-owned state, not a credential.
Community signing keys, membership, saved push choice and desired filters keep
their existing portability. Account and notification-extension key accessibility
is unchanged. Android keeps its existing authority, storage and backup behavior.

## Boundary and continuity

`BuzzPushLifecycle` is the process-wide native coordinator shared by enrollment,
grant reads and notification snapshot policy export, including headless starts.
It serializes work across suspension points. A device-only Keychain record pins
an epoch and the key of a successfully attested grant, independently of the
mutable generate-key slot. A fresh, domain-separated local App Attest assertion
proves that key is still usable. The probe makes no gateway request and never
renews a delegation. Successful continuity is cached for that exact epoch/key
for this process; storage is still read on each operation.

For first adoption only, successful historical grant records supply candidate
keys. A definitive `invalidKey` can try the next historical key; other errors
stop verification. Expired grants can still supply a continuity anchor. Once
pinned, an anchor never hands off to another key automatically, including after
gateway, token or delegation rollover.

An established anchor returning `invalidKey` means authority loss, not proof of
its cause. An empty successful native-authority read also starts a fresh epoch;
a failed, locked or malformed read is not empty. Unsupported App Attest and
transient errors do not permit legacy reuse or repeated rotation. An
initializing/unattested key never acts as the established anchor.

Historical grant origins are canonicalized before freezing native fallback IDs
(HTTP/WebSocket aliases, case, and explicit default ports coalesce). After
continuity succeeds, previously frozen noncanonical maps are durably repaired
without changing their epoch or importing new addresses. Conflicting saved
aliases require matching historical origin/ID evidence; unresolvable conflicts
or invalid origins fail closed, never reset authority.

Native reset commits the new epoch and a reset-pending journal before clearing
old local grants, enrollment journals and extension community snapshots. A
partial reset resumes that same epoch. Enrollment pins its successful key before
exposing a grant; a crash between grant save and pin save recovers from that
successful grant. No remote revocation is part of reset.

## Authoritative overlay

`IosPushLifecycle` stores a single device-only secure-storage document keyed by
community ID, member key and canonical relay origin. It owns lease IDs, accepted
subscriptions, generation cursors and pending tombstones. All saved memberships,
including hidden and disabled ones, enter the initial adoption transaction.
Portable fields are never fallback authority after overlay creation. Runtime
community epochs are intentionally omitted from community JSON.

With native continuity, first adoption keeps explicit community IDs, or the
frozen matching native per-origin fallback for legacy-null IDs. These entries
are **legacy-grandfathered**, never proven-exclusive. Adoption itself does not
rotate a healthy address or request new gateway authority. Missing overlay
records after initialization receive fresh addresses, not portable authority.

On epoch change, IDs are regenerated once for all overlay records and accepted
state/cursors/tombstones reset, preserving desired filters and the saved push
choice. Initialization writes and verifies the complete document before exposing
any ID. Retry after an ambiguous committed write rereads that document instead
of generating more IDs. Each new ID is 128 secure-random bits.

Lease reads, generation reservations, publications, opt-outs, acceptance callbacks
and outbox sends check epoch and exact address. Active relay submission also
checks after relay-session waits. Portable membership writes remain independent
of native work. Push-specific saves check membership identity/existence inside
the serialized final storage write, so removal during a suspended probe cannot
resurrect credentials or overwrite unrelated membership edits.

## Cleanup and availability tradeoffs

All pre-overlay pending opt-outs are conservatively quarantined, including
cursor-only legacy cleanup. All pre-format, copied and queue-only revocations
lack authority even if their address happens to match a local record. They stay
as local evidence and cannot reserve a generation, send, expire silently or
create timer loops. Post-format revocations require both their persisted epoch
and overlay ownership of the exact address. The iOS outbox uses a separate
device-only document; its crash-safe import retains the portable queue until a
replacement is written and verified. Android's queue format remains compatible.

Removal journals available state locally without probing or fetching grants.
An epoch-less journal is evidence only; a legacy-null address that cannot be
established is reported as uncertain, not as remotely disabled. Removed
credentials are retained in a cleanup journal only where an address was saved.
When membership JSON has lost its runtime epoch, removal may recover the exact
community/member/origin/address binding from the existing non-quarantined local
overlay, without creating authority or waiting for a probe. The worker must
still validate native continuity before publishing.
Native work never holds the local journal lock. Startup, authentication,
community switching and local removal do not await push verification. Signing-key
maintenance has an independent native snapshot section and runs before policy
verification. Credential replacement has its own ordered queue; newer membership
exports supersede suspended policy exports and captured enrollment refreshes,
so late success or failure cannot restore removed credentials.
Unverified policy export is rejected; one quarantined community
is omitted without blocking healthy community policies.

Quarantine intentionally sacrifices unprovable historical cleanup. Its settings
remain uncertain and attempts to reuse that address are refused, rather than
claiming that notifications stopped. There is no automatic quarantine takeover
or repair UI in this bounded change. Old notifications can continue until the
old authority expires (and another holder may renew it).

Gateway 409/nonretryable 4xx responses and relay lease refusals stop automatic
publication retries and show sanitized status with explicit Retry. Temporary
network/server errors and rate limiting retain bounded backoff. Status text
never includes gateway response bodies. No conflict or quota error authorizes
destructive cleanup, new IDs, key portability changes or delegation churn.

Opt-out and explicit Retry each have one ten-second tap-to-result budget,
including queue waits, continuity, storage, policy export, relay acknowledgement
and accepted-state persistence. Expired or disposed attempts fence subsequent
queued writes, UI updates and the final socket send. Already-issued platform
writes cannot be recalled; their late completion cannot authorize another
mutation or publication. Already-sent relay events remain unconfirmed until
reconciliation, preserving the existing pending tombstone guard.

## Historical and protocol limits

- App Attest continuity cannot prove that a legacy address was never cloned
  before this release. Grandfathered legacy copies may still share an address.
- There is no endpoint-conditioned relay retirement. A prior read is not a lock;
  it cannot authorize tombstoning an ambiguous old address.
- Reusing a grant at a new address can encounter duplicate-endpoint rejection.
  A fresh key with an already-live APNs token can encounter gateway conflict.
  Recovery may wait for actual old authority expiry; no fixed wait is promised.
- Genuine new installations can leave overlapping leases and hit relay quota.
  Stable IDs prevent retry-driven accumulation, not physical-reinstall quota
  accumulation. No migration tombstone is sent to hide this limitation.
- Notification-extension snapshot **export** is gated. The extension does not
  independently probe App Attest before reading an existing snapshot. Clearing
  stale snapshots is best-effort if the filesystem itself is unavailable; this
  is not an absolute suppression guarantee for copied on-disk presentation
  caches. Successful fresh reset clears communities so subsequent export makes
  fresh notification-session/dedupe scopes.

## Deliberate implementation bounds

No excluded Application Support marker is added: it is not strict restore proof,
and missing markers cannot distinguish a healthy first upgrade. The native
anchor supplies the lifecycle boundary without another crash-consistency state.
No optional token/grant/relay endpoint migration lookup is added: all adoption
is explicitly grandfathered, and no such lookup could prove exclusive ownership
or authorize historical cleanup. Pre-format cleanup is therefore quarantined
rather than selectively imported. Revocations are stored separately from the
overlay to preserve the existing durable retry worker, behind the same epoch and
address gate. No protocol, private-key policy or Android authority changes are
introduced.

## Verification

Repository tests cover native continuity/loss/rollover and reset journals;
overlay adoption, legacy fallback, hidden/disabled communities and failed writes;
copied and queue-only outboxes, retry scheduling and late epoch changes;
membership removal during suspended push saves; headless-style startup with a
held native probe; settings opt-out/re-enable and explicit recovery. Critical
continuity, epoch/address, timer-quarantine, guarded-save and Retry protections
have been mutation-checked by removing the protection, observing failure and
restoring it.

Host Swift and Flutter tests and an unsigned simulator test build cannot validate
real App Attest lifecycle invalidation, encrypted backup/Quick Start restoration,
APNs delivery, or deployed conflict/quota behavior. Those require dedicated
physical devices and an isolated test authority. No restore, uninstall, real
credential operation or remote push-authority mutation was performed here.

### Recorded repository checks

Commands ran with the repository's Hermit environment activated:

| Check | Result |
| --- | --- |
| `flutter test --no-pub` | 7,354 passed, 97 skipped, zero failures |
| `flutter analyze --no-pub` | No issues |
| `dart format --output=none --set-exit-if-changed .` | 1,559 files, zero changes; nested package lint-include resolution warnings |
| `swift test --package-path ios/BuzzPushKit` | 121 XCTest + 89 Swift Testing tests passed |
| `cd packages/buzz_secp256k1 && dart test` | 27 passed |
| Runner Debug simulator `xcodebuild ... CODE_SIGNING_ALLOWED=NO build-for-testing` | Succeeded; compiled tests, did not execute simulator tests |
| `git diff --check` | Passed |

The repository file-size script could not run because its imported
`../../scripts/check-file-sizes-core.mjs` is absent in this standalone checkout.
A direct line-count check confirmed every changed Dart production file is at or
below 1,200 lines; existing oversized untouched files were not changed. The
community provider's push helpers were split into a sibling part file rather
than raising its ceiling.
