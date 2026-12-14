# Buzz Mobile

Flutter mobile client for Buzz.

See [VISION_MOBILE.md](VISION_MOBILE.md) for intended behavior and
architecture.

## Builderlab builds

Three build-time settings, passed with Flutter's `--dart-define` (shell
environment variables alone are not read), choose the build's single
Builderlab. Set all three or none:

```bash
flutter run \
  --dart-define=BUZZ_DISTRIBUTION=public \
  --dart-define=BUZZ_BUILDERLAB_URL=https://app.builderlab.xyz \
  --dart-define=BUZZ_BUILDERLAB_RELAYS=communities.buzz.xyz
```

- `BUZZ_DISTRIBUTION`: `public` or `internal`. See the
  [public build](CONTEXT.md#public-build) and
  [internal build](CONTEXT.md#internal-build), and
  [ADR 0001](docs/adr/0001-internal-and-public-mobile-builds.md).
- `BUZZ_BUILDERLAB_URL`: the build's Builderlab HTTPS origin. On iOS, sign-in
  currently opens only Builderlab's own hosts (`app.builderlab.xyz`, or a
  `<tenant>.builderlab.xyz` organization) and their staging equivalents; the
  native browser bridge refuses any other origin.
- `BUZZ_BUILDERLAB_RELAYS`: comma-separated DNS domains whose relays use that
  Builderlab's session. Entries match the domain itself and its subdomains,
  case-insensitively. Use DNS names, not URLs or wildcards.

With none set, **Builderlab features are disabled**: no account login,
community creation, backup/recovery UI, reconnect prompts, or background account
restoration. QR/code pairing, community links and invites use Nostr-only entry.
Saved account keys and sessions are retained for a later enabled build.

A public build signs in with Builderlab's web account setup, and requires it for
communities under `BUZZ_BUILDERLAB_RELAYS`, which also places new communities
under the first domain. QR pairing and other communities stay available.

An internal build offers one **Sign in** action that goes to the organization's
single sign-on and then joins the community at its
`BUZZ_BUILDERLAB_RELAYS` host. It has no QR pairing, community switching or
community creation, refuses links to other relays, and hides communities on
other relays that an earlier build saved, keeping their keys.

An internal build takes exactly one `BUZZ_BUILDERLAB_RELAYS` entry, its
organization's relay host. It matches that exact host, not a domain, and the
relay always receives its Builderlab session's relay assertions.

## Home briefing

| Briefing | Listening | Reply |
| --- | --- | --- |
| ![Daily network summary](docs/buzz-home/briefing.png) | ![Bee listening in the garden](docs/buzz-home/listening.png) | ![Answer above the spoken question](docs/buzz-home/reply.png) |

Build with `--dart-define=BUZZ_VOICE_HOME=true` to open the briefing after
sign-in and keep the bee available across screens. Builds configured with
`BUZZ_HOME_DIRECT_NOVA=true` or a nonempty `BUZZ_HOME_CONVERSATION_URL`
enable this preview by default. Other builds start on the usual Home feed.
Choose **Voice Home** in the community menu to try the briefing there.

The briefing counts messages
visible to your account in the active community since midnight in your device’s
time zone. It groups them by channel or direct conversation and excludes
agent-only coordination. On busy relays the total is a lower bound. Pull in
from the left edge for Messages or from the right edge for Activity. Swipe
the sheet back toward its original edge to return to Home.

The greeting uses your cached profile name when available. The dotted meadow
blooms as the message count grows. Reduce Motion skips the entrance animation.

Pull up the yellow bee to speak. On Home, flick it up or diagonally into the
garden. The bee settles in the center. Faster throws scroll the flowers farther.
The conversation takes the place of the briefing. Reduce Motion keeps the
garden and bee still during the conversation.
Other screens stay in place behind a blur. Pause or tap the bee to finish.
When you see **Listening…**, the dots beside your Bestie’s name respond to
your voice. Tap the bee while a reply is loading audio or playing to interrupt
and ask a follow-up. Scroll longer replies. Pull the bee down, tap the close
button or press Escape to return.

With a configured Bestie, questions and follow-ups go to the selected
agent in your active community. The Bestie DM contains your words and the
reply. The signed request also identifies the current screen, viewport width
and the start and end of today in the phone’s time zone.

With the matching desktop Codex preview running your Bestie, ask “Show the
three busiest channels,” “What's happening in the second one?” and “Take me
there.” Pull the bee up again and say “Go back and make that this week.”
The same Bestie can look up activity, show a temporary sheet, open a channel
or update the sheet. Tap a linked row to open its channel or message. The
ranking uses the phone’s joined team channels and excludes DMs and solo chats.
Private and unlisted rows share counts without names or links.

The phone sends the app map, current view and ordered sheet data through
encrypted tool replies. The last sheet and confirmed destination remain
available for follow-ups for ten minutes in this app session, scoped to the
account, community and Bestie. The sheet itself is not posted to a channel.

Ask “What happened today?” to hear a short briefing where you are. If the
answer cites a Buzz conversation, say “Take me there” to open it. When you
ask to open a conversation and your Bestie replies with its link, the phone
opens the message or thread. If the answer identifies several conversations,
Buzz asks which you meant. From a conversation or another screen, pull up the
bee and say “Take me back to Home,” “Go back,” or “Switch to my messages.”
Home opens the briefing. Going back returns one level. Ask “Where am I?” to
hear your current screen. With navigation interpretation enabled, ask “Where
do I find mentions?” and then “Take me there.” Directions are spoken in place
until you ask to move.

Name a channel to open it in the active community. If the name is missing
from the loaded list, Buzz checks the channel directory. For similar names,
say “the second one” or the exact name. Say “Open the channel called Settings”
to distinguish a channel from the Settings screen.

Besties with phone tools can read your profile, unread Activity or recent
Activity and receive confirmation when the phone opens a destination. Activity
excerpts are shared only when enabled in the preview. Ask for a chart or image
to see a visual while hearing the takeaway.

On-device transcription and direct Nova playback are available in the iPhone
preview. With Nova configured, a playback failure leaves the answer on screen.
After a spoken answer the mic listens for a follow-up. After opening a
destination, the bee docks so you can use the screen or pull it up again.

When a community has no Bestie, open-ended requests use the optional `BUZZ_HOME_CONVERSATION_URL` HTTPS
service. The built-in briefing and navigation work with no service configured.
The service receives transcribed text and up to five recent turns from the
current bee session, plus the last lookup type and search query so follow-ups
can refer to it. Nova receives the short spoken reply. The recording stays on
the iPhone. By default, message excerpts stay on the phone. In an approved
development setup, `BUZZ_HOME_SHARE_RELAY_CONTEXT=true` and bridge option
`--allow-relay-context` enable a read-only answer step using at most four short
lookup excerpts. The bridge treats excerpts as untrusted data and exposes no
actions during that answer step.
The Mac development bridge in
`scripts/home-conversation-server.py` calls OpenAI Responses with
`store: false` and reads `OPENAI_API_KEY` from its own environment or the
`Buzz Home OpenAI` item in the Mac login keychain. The app can authenticate
with `BUZZ_HOME_CONVERSATION_TOKEN` and trust a development certificate using
`BUZZ_HOME_CONVERSATION_CERT` (base64 DER). Keep the phone and the Mac on the
same network for the local bridge.

For a personal iPhone build, `BUZZ_HOME_DIRECT_NOVA=true` adds
**Settings → Home voice**. Save a dedicated OpenAI project key there, then tap
**Test Nova**. The key stays in device-only Keychain storage for that Buzz
identity. For fallback navigation without a compatible Bestie host, Buzz can send
OpenAI the transcript, screen type,
whether a recent reply linked a conversation, and any section just suggested.
Channel names are matched on the phone. Buzz sends the spoken reply text
directly to OpenAI for Nova audio
over Wi-Fi or cellular. This mode bypasses the development bridge and uses
your selected Bestie for conversation. Select a hosted Bestie for replies
while Buzz Desktop is closed. Bestie messages can appear in Home before you
configure Nova. Home reads linked replies and can read the next new message
addressed to you in the same one-to-one Bestie DM while a voice request is
pending. If another message you sent intervenes, an unlinked message appears
as **New Bestie DM**. Home speaks only the first short takeaway and keeps the
full reply in the DM.

With a phone-capable Bestie, the agent can open Home, Messages, Activity,
Search, Settings, profiles, channels and linked conversations, or go back.
Buzz checks access in the active community before opening a conversation.
The phone confirms when the conversation screen opens. The timeline loads
the linked message separately. Requests sent to a Bestie whose host lacks
phone tools get an ordinary chat reply.

The bee nods and moves its wings while you talk, takes flight while Bestie
works, and moves its mouth during playback. Reduce Motion keeps the bee and voice dots still.

## Agent creation links

`buzz://agent/new?card=<id>` opens the Agents page and an editable, pre-filled
Create agent form for the active community. Opening a link never creates an
agent. A Builderlab agent card's QR leads to its share page
(`app.builderlab.xyz/a/<id>`), whose **Add to Buzz** button opens this link.

The app fetches `<avatars CDN>/<id>/agent.json` from the CDN for this build's
Builderlab environment (`HostedEnvironment.avatarsCdnOrigin`), never from a
host named by the link. The link carries only the id, so the QR stays small
however long the instructions are.

```json
{
  "id": "<id>",
  "name": "Scout",
  "avatarUrl": "https://<avatars CDN>/<id>/<revision>/avatar.png",
  "instructions": "Reply concisely.",
  "model": "<model catalog id>",
  "reasoningEffort": "high"
}
```

- `id` (the link's card id), `name` and `avatarUrl` (an `https` URL) are
  required. `instructions`, `model` and `reasoningEffort` are optional and left
  for the user when absent. A missing required field or a known field of the
  wrong type makes the card invalid, and no form opens. Other keys, including
  `v` and `description`, are ignored whatever their type. The card id is opaque
  to the app.
- Prefilled values are only a draft: Create applies its usual rules, so a name
  outside 1 to 64 letters, numbers, spaces, dots, hyphens or underscores, or
  instructions over 20,000 characters, must be edited before Create succeeds.
- The fetch shares the image loader's limits (`lib/shared/utils/bounded_fetch.dart`):
  it is aborted after 20 seconds without a byte or 5 minutes overall, and a card
  over 2 MB is rejected.
- `model` and `reasoningEffort` are pre-selected only if the live model catalog
  offers them (the effort only for that model).
- The link waits for sign-in and community load. It needs Builderlab login and a
  hosted community that supports remote agents. It reloads the signed-in
  account's agents first, and is dropped with a message if an unfinished agent
  setup exists (resume or discard that first) or the card can't be loaded.
- A link that arrives while Agents is open replaces it only when the list is
  all that's showing. With a form, profile or dialog open, the link is dropped
  with a message so unfinished work is kept.

The parser is `lib/shared/deeplink/agent_creation_link.dart`; the card reader
is `lib/features/agents/agent_creation_draft.dart`.

## Hosted relay authentication

`--dart-define=BUZZ_HOSTED_RELAY_AUTH=true` enables Builderlab relay assertions
and reconnect sign-in for a public build's `BUZZ_BUILDERLAB_RELAYS`. It
defaults off: configure backend assertion issuance before enabling mobile
authentication, and enable relay enforcement last.

## Setup

Use the Flutter SDK pinned by the repository. Activate Hermit from the repo
root before resolving packages or running any Flutter command:

```bash
cd /path/to/buzz-mobile
. ./bin/activate-hermit
./bin/just mobile-install
```

`mobile-build-android` intentionally builds with `--no-pub`. If an IDE or an
external Flutter SDK has touched `.dart_tool`, rerun `mobile-install`
with the pinned SDK before building so `flutter_test`, `sky_engine`, and the
engine all come from the same Flutter version.

### iOS toolchain

Use Xcode 27.1 for iOS development and build validation on an Apple silicon
Mac running macOS Tahoe 26.6 or later, as required by the
[Xcode 27 release notes](https://developer.apple.com/documentation/xcode-release-notes/xcode-27-release-notes).
Activate the repository's pinned Flutter SDK with Hermit as described above.

When multiple Xcode versions are installed, select the intended version for
the command with `DEVELOPER_DIR`, for example:

```bash
DEVELOPER_DIR=/Applications/Xcode-27.1.0.app/Contents/Developer xcodebuild -version
```

Adjust the path to your installation. Keep the compiler and SDK from the same
Xcode installation. The pinned Flutter native-assets tooling can discover the
globally selected SDK even when `DEVELOPER_DIR` selects another compiler, so
validate on a build machine whose default Xcode matches.

The native cryptography dependency is pinned upstream C source in
`ios/BuzzPushKit/Sources/CSecp256k1`; it requires no Swift build-plugin approval.
GitHub's mobile CI uses Xcode 27.2 on its `xcode-27` runner. Release builds
configure their toolchain separately.

## Run

```bash
# From repo root (applies a worktree-isolated debug identity and starts/reuses Simulator):
just mobile-dev

# Direct (uses the app's configured community; apply worktree overrides first):
cd mobile && flutter run --dart-define=BUZZ_PUSH_GATEWAY_URL=https://push.example
```

### Worktree-aware debug identity

Debug builds produced from a git worktree get a unique app identifier keyed
to the **worktree directory name**
(`xyz.block.buzz.dev.mobile.<slug>` on iOS,
`xyz.block.buzz.mobile.<slug>` on Android) plus a display-only branch label
in the app name (`Buzz (my-branch)`, or a short SHA when the worktree is
detached). Because the identifier follows the directory rather than the
branch, one worktree keeps exactly one installed app — and its login state —
across branch switches, and builds from multiple worktrees install side by
side, mirroring the desktop dev experience. Release and profile builds
always keep the production identity and name.

`just mobile-dev` and `just mobile-build-android` apply this automatically by
running `scripts/mobile-worktree-overrides.sh`, which writes two gitignored
files:

- `ios/Flutter/WorktreeOverrides.xcconfig` (included by Debug builds
  only; a developer's `AppOverrides.xcconfig` is included after it, so
  app-specific overrides like a personal `BUNDLE_IDENTIFIER` for device
  signing always win)
- `android/worktree.properties` (read by the debug build type only)

Android developers can keep a stable local test identity that takes precedence
over the generated worktree values by creating the gitignored
`android/AppOverrides.properties`:

```properties
appName=Buzz Pairing
applicationIdSuffix=.device_pairing_e2e1
```

These values are consumed by the debug build type only. The standard
`just mobile-build-android` command can still be used; regenerating
`worktree.properties` does not overwrite `AppOverrides.properties`. Release
and profile builds keep the production `Buzz` name and application ID.

For direct Xcode / Android Studio / `flutter run` development, run
`./scripts/mobile-worktree-overrides.sh` from the repo root once per branch
switch to refresh the display label (the install identity never changes);
the persisted files are then picked up by any subsequent build. In the main
checkout the script is a no-op that removes stale override files, restoring
the plain `Buzz` identity. To enable push in direct Xcode builds and Runner tests, supply a
`BUZZ_PUSH_GATEWAY_URL` build setting in the gitignored
`ios/Flutter/AppOverrides.xcconfig`; the build phase validates and
passes it through as a Flutter Dart define. Since `//` begins an xcconfig
comment, spell the origin as `BUZZ_PUSH_GATEWAY_URL = https:/$()/push.example`.

For an Android debug build that must remain installed alongside other Buzz
worktree builds, set an explicit launcher name and package suffix when invoking
the generator or a recipe that invokes it:

```bash
BUZZ_PUSH_GATEWAY_URL="https://push.example" \
BUZZ_ANDROID_DEBUG_APP_NAME="Buzz Huddles" \
BUZZ_ANDROID_DEBUG_ID_SUFFIX=".huddles_829c" \
./bin/just mobile-build-android
```

This example produces the debug-only package
`xyz.block.buzz.mobile.huddles_829c` with the launcher label `Buzz Huddles`.
The suffix must start with a dot followed by a lowercase letter and may contain
only lowercase letters, digits, and underscores. Release and profile builds
ignore these overrides and retain the production package and name.

To remove leftover worktree-suffixed installs from booted iOS simulators and
connected Android emulators, run `just mobile-clean` (add `--dry-run` via
`./scripts/mobile-worktree-clean.sh --dry-run` to preview). Production
installs are never touched.

### iOS push capability

Every iOS artifact builds and embeds the Notification Service Extension and
native push bridge. Runtime activation is fail-closed and scoped to the current
relay. After authenticated connectivity and a fully valid NIP-11 `buzz-push-v1` push
descriptor, Buzz independently requests display permission and registers with
APNs. Display denial or request failure does not gate the device token, gateway
enrollment, or lease publication, so a later user opt-in can display pushes
without rebuilding transport authority. An absent, malformed, or unreachable
descriptor leaves push inactive without partial enrollment.

Mobile builds without a gateway origin succeed with push unavailable. To enable
push, supply the gateway origin explicitly:

```bash
flutter build ios --dart-define=BUZZ_PUSH_GATEWAY_URL=https://push.example
flutter build apk --dart-define=BUZZ_PUSH_GATEWAY_URL=https://push.example
```

The iOS and Android build gates validate any supplied define, rejecting empty or
malformed values. Release/profile builds require an HTTPS origin without an
explicit port. An absent define disables permission requests, APNs registration,
gateway enrollment, and lease publication; Settings shows push as unavailable.
No production gateway is selected implicitly. Enrollment
grants and crash-recovery journals are scoped to this origin. Push has not
shipped to existing users, so there is no legacy-state or cross-gateway
migration. Changing gateways requires fresh enrollment; old installations
expire under their original gateway's lease policy. Current-gateway response
loss is still retried from the exact journaled request.

On Android the push wake also needs the distributor's Firebase project. Set
`BUZZ_FIREBASE_APP_ID`, `BUZZ_FIREBASE_API_KEY`, `BUZZ_FIREBASE_PROJECT_ID` and
`BUZZ_FIREBASE_SENDER_ID` in the build environment, from the Android app's
settings in that project. Set all four or none: the build fails on a partial
set, and a build with none has no push wake. Nothing Firebase-specific is
committed. Firebase Messaging's auto-init is off, so a configured build gets no
FCM token until the app enrolls for push.

Relay rollout remains an explicit deployment opt-in. Only deployments with
`BUZZ_PUSH_ENABLED=true` advertise the descriptor and process push. See
`docs/push-gateway-deployment.md` for the canonical gateway profile contract,
manual physical-device proof, measurements, and rollback procedure.

For local physical-device development, override the identity and sandbox
environments in the gitignored `ios/Flutter/AppOverrides.xcconfig`:

```xcconfig
BUNDLE_IDENTIFIER = com.example.buzz.mobile
BUZZ_DEVELOPMENT_TEAM = YOUR_TEAM_ID
BUZZ_IOS_PUSH_ENVIRONMENT = development
BUZZ_APP_ATTEST_ENVIRONMENT = development
BUZZ_PUSH_GATEWAY_URL = https:/$()/push.example
```

Use your personal bundle ID and team above. Provision both the parent and its
`.NotificationService` extension. Configure an isolated gateway with the matching
App Attest application ID, APNs topic and sandbox certificate. Development
attestation requires the explicit `personal-dev-app-attest` gateway build feature
and `BUZZ_PUSH_APP_ATTEST_ENVIRONMENT=development`; ordinary gateway builds accept
production attestation only. See `docs/push-gateway-deployment.md`.
Validate distributed builds separately using a signed release candidate and
its matching gateway configuration.

Parent app identifiers require Apple's Communication
Notifications capability and a regenerated app provisioning profile. The
Notification Service Extension profile does not require that capability.
Enable it on the personal development App ID for local rich-presentation
validation. Enabling it on distribution App IDs is
a release follow-up and is not performed by this repository change. Without a
matching parent profile, source and unit validation still work, but the app
cannot be signed for a physical device.

APNs and the gateway continue to carry only the constant opaque wake-up. The
extension fetches the message from the scoped relay, verifies message, sender
profile, and channel-metadata signatures, and uses a bounded App Group cache
for names and app-rendered avatar thumbnails. It never fetches an avatar URL;
missing, stale, or invalid enrichment falls back to the verified message with a
short sender pubkey, community subtitle, and no image.

## Channel section filters

Each section's options menu opens one sheet with Sort and Show controls using
the shared sheet header and checked list rows. On iPhone Duo, select **Filter…**
from the native section menu, which also retains its quick-sort actions. Show offers All, Unreads, and
Active; Active reveals inline 1-, 7-, 30-, and 90-day choices. Apply commits the
draft; Cancel discards it. A failed filter save keeps the draft for Retry.

On Messages, the All, Unreads, Favorites and project chips narrow the list in
place, and there is no Unread section: a row that looks unread (bold, dot or
count) stays in its own section past the preview and the active window, pinned
or not, and Next Unread visits each such row once. A collapsed Solo section is
skipped. Messages' View offers All chats and Active only; a section saved as
Unreads elsewhere lists as Active here, and changing just its window saves the
window beside the stored Unreads, which mobile overwrites only when a view is
picked. See all saves sorts against the sections live when it applies them.

Filtered sections offer **Show more** in the main list, expanding
the original sorted roster without changing the saved filter. Filtered-empty
sections retain their header, options and recovery control. Section membership
and sorting ownership are unchanged. Filter mode and duration are confirmed
together; sorting retains its existing asynchronous persistence contract.

Unreads uses the shared unread computation, including manually
marked unread channels and observed unread thread replies. Active uses verified
message timestamps; unavailable activity leaves channels visible with Retry.

Mobile reads and writes the encrypted kind-30078 `channel-filter` preference
for the current account and community. Its desktop counterpart is the separate
[buzz-app implementation](https://github.com/block/buzz-app/pull/1297), including
both browser and packaged-native writers. The legacy desktop client in
block/buzz does not implement this lane. Mobile preserves metadata registers,
null All tombstones, durations, and unrelated record fields.
A cached copy is display-only until a complete relay read succeeds. Writes read
the fresh record, publish one update, and confirm the mode and duration on relay
readback. Failed saves roll back locally; the sheet retains the draft for Retry
or Cancel.
Modes and durations share **whole-record last-write-wins** authority: the retained
Nostr event supplies both maps. `meta.g` supplies mode projection and tombstones,
not a separate per-section merge protocol. A fresh preflight preserves edits it
has seen, but crossed writes can lose an unseen edit, including another section's
edit. Readback confirms the requested mode and duration together; load/refresh
adopts the retained winning record. There is no conflict-free merge guarantee.

Within a supported v1 record, malformed groups, durations and register siblings
are discarded while valid siblings, reset tombstones and unrelated fields remain.
An explicit user save publishes and confirms that canonical repair. Oversized
records and unsupported schema versions remain read-only; cached display data
never becomes repair authority.

Preference refresh happens on load, foreground resume, and pull to refresh;
instant cross-device preference synchronization is not promised. Filter choices
are disabled while preferences are unavailable; hidden-channel navigation remains
available. Deleting a custom section immediately persists its local removal,
even offline. Unfiltered sections need no filter publication. Other sections get
best-effort filter cleanup; failure reports that cleanup was unavailable without
restoring the section. Never-reused section IDs make retained orphan filters
unreachable; no automatic cleanup retry or offline filter-save queue is added.

## Checks

```bash
dart format --output=none --set-exit-if-changed .
flutter analyze
flutter test
```

Or from the repo root: `just mobile-check` and `just mobile-test`.

When writing tests, favor a few journey tests that drive real user flows over
many small logic tests. See
[Testing Conventions](AGENTS.md#testing-conventions).

## Android release signing

Android release builds fail unless all upload-key inputs are supplied through the
environment:

- `BUZZ_ANDROID_UPLOAD_KEYSTORE_PATH`: path to a CI-vended keystore file
- `BUZZ_ANDROID_UPLOAD_KEYSTORE_PASSWORD`
- `BUZZ_ANDROID_UPLOAD_KEY_ALIAS`
- `BUZZ_ANDROID_UPLOAD_KEY_PASSWORD`

The keystore path must be absolute, and the keystore must remain outside the
repository. Development and debug builds do not require these variables.

Release pipelines that sign through the central APK Signer service instead of
a local upload keystore must set `BUZZ_ANDROID_RELEASE_SIGNING=external`. That
mode produces an unsigned release bundle and refuses to run if any
`BUZZ_ANDROID_UPLOAD_*` value is also set.

## Architecture

```
lib/
├── main.dart              # Entry point, Riverpod bootstrap
├── app.dart               # MaterialApp with theme
├── shared/
│   └── theme/             # Theme catalog and pairs, spacing tokens, extensions
└── features/
    └── home/              # Placeholder home surface
```

- **State management:** Riverpod + Hooks (`HookConsumerWidget`)
- **Theme:** selectable catalog, defaulting to the first-party `buzz` / `buzz-dark` pair; light/dark pairs such as Catppuccin Latte / Mocha match desktop
- **Spacing:** `Grid` tokens for consistent spacing
- **Linting:** `flutter_lints` + `riverpod_lint` via `custom_lint`
- **Feature isolation:** No cross-feature imports except `shared/`
