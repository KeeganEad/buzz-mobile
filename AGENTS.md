# AGENTS.md

Guidance for agents working in this repository. Start with [README.md](README.md) for setup, [CONTRIBUTING.md](CONTRIBUTING.md) for workflow, [VISION_MOBILE.md](VISION_MOBILE.md) for intended behavior and [REVIEWING.md](REVIEWING.md) for what review blocks on. Walk [Before opening a PR](#before-opening-a-pr) before every PR.

## Open-source boundary

This repository is public. Never commit values that only make sense inside Block: the employee-only bb-block community and its hosts (`block.builderlab.xyz`, `buzz.block.builderlab.xyz`, `*.communities.block.xyz`), private GitHub organizations or repositories, organization-specific SSH users, internal hosts, cloud accounts, IAM roles or buckets, internal ticket keys, `go/` links, internal Slack channels, or real employees' names and personal setups. Public Builderlab (`app.builderlab.xyz`, `*.communities.builderlab.xyz`) is supported and fine.

Distributor-specific values belong in the relevant release configuration: build-time settings for clients and deployment configuration for the relay. If a setting is missing, add a generic one; never hardcode a Block-only value or special-case a host or organization.

The rule covers functionality, not only identifiers. Every feature here must be generic: useful to any operator or distributor, with no knowledge of one company's internal services, workflows or identity setup. Functionality that only serves Block lives in Block's private repositories (release builds, deployment configuration, private plugins) and reaches this code only through generic settings or documented extension points that never name, detect or special-case a specific organization, plugin or service. Review judges a change's purpose and approach, not just its strings.

Tests, fixtures, docs, and examples use example values (`example.org`, `example-org`, fictional names).

The same goes for issues, PR text, commit messages and reviews: no quotes, links or attributions from internal discussions.

Reviewers treat a violation as a blocking finding.

## Where Buzz lives

This repository (`block/buzz-mobile`) holds the Buzz iOS and Android app. Buzz's open-source code is split across these repositories:

| Repo | Holds |
|------|-------|
| [block/buzz](https://github.com/block/buzz) | Relay and the web pages it serves (invite links, repositories, admin), NIP specifications, shared Rust crates and the `buzz` CLI |
| [block/buzz-app](https://github.com/block/buzz-app) | Desktop and web app |
| [block/buzz-mobile](https://github.com/block/buzz-mobile) | iOS and Android app |
| [block/buzz-plugins](https://github.com/block/buzz-plugins) | Directory of publicly installable Buzz plugins |

Protocol changes (event kinds, NIPs) start in block/buzz; the apps follow its specs. Every NIP spec lives in block/buzz `docs/nips/`, and its formal models in `docs/formal/nip-<name>/`; never in block/buzz-app or block/buzz-mobile. File issues in the repo that holds the code; mobile issues go to [block/buzz issues](https://github.com/block/buzz/issues), since this repo doesn't take issues yet.

## Mobile app

This is a Flutter app using Riverpod + Hooks.

Do not use the legacy desktop app in block/buzz as an implementation or design
reference: [block/buzz-app](https://github.com/block/buzz-app) supersedes it.
This does not relax cross-client wire compatibility: mobile must keep reading and writing the same
event payloads as other clients (for example the `channel-sort` NIP-78 payload,
which buzz-app also uses), even where a payload is documented only in code.

### Architecture

- **State management:** Riverpod + `flutter_hooks` (`HookConsumerWidget`)
- **Theme:** selectable catalog (`lib/shared/theme/theme_catalog.dart`); the default is the first-party `buzz` / `buzz-dark` pair, and light/dark pairs (for example Catppuccin Latte / Mocha) live in `theme_pairs.dart`
- **Features:** Isolated under `lib/features/`, shared code in `lib/shared/`
- **Nostr models:** `lib/shared/relay/nostr_models.dart` — event kinds must
  stay in sync with block/buzz's [`crates/buzz-core/src/kind.rs`](https://github.com/block/buzz/blob/main/crates/buzz-core/src/kind.rs)

### Rules

- **NEVER use `StatefulWidget`** — favor Riverpod for state and always use
  `HookConsumerWidget` or `ConsumerWidget` with `flutter_hooks` for local state.
  The `no_stateful_widget` lint enforces this.
- Agents may build and run the Flutter app when it materially helps implement,
  debug, or validate mobile changes. Prefer the smallest relevant command and
  reuse an already-running simulator/emulator and the app's configured staging
  or production community when that is sufficient. Do not start or rebuild
  local relay services unless the task specifically requires relay-side or
  isolated integration behavior.
- For iOS runtime validation, prefer `just mobile-dev`; it applies the
  worktree-specific debug identity and runs `flutter run`. Direct `flutter run`
  or IDE workflows are also allowed. Use `just mobile-build-android` only when
  an APK build is relevant to the task.
- Do not rebuild, reinstall, or relaunch merely for ceremony. Preserve Flutter's
  incremental build cache and use hot reload/restart where appropriate. Use
  `flutter clean` only when stale build artifacts are a credible cause. Run
  `flutter upgrade` only when the task explicitly requires a toolchain change.
- For user-visible or integration changes, exercise the affected workflow in a
  real app when practical and report the device/simulator, connected community,
  and workflow actually tested.
- **Do NOT use `print()`** — use `debugPrint()` or structured logging.
- Prefer `context.colors` and `context.textTheme` (via theme extensions)
  over raw `Theme.of(context)` calls.
- **Keep widgets small and composable.** One public widget per file; push
  private sub-widgets (`_Foo`) into sibling `part` files under a
  `<page>/` folder rather than growing the page file. Mobile's hard ceiling is
  **1200 lines/file**, enforced by the `max_file_lines` lint. If a file grows
  past it, **split the file — never raise the limit or add an ignore merely to
  admit that file.**
- Feature modules must not import from other feature modules — only from
  `shared/`.
- Use `Grid` tokens for spacing, `Radii` for border radius.

### Quality Checks

```bash
just mobile-install  # after any pubspec.yaml change; dart analyze doesn't resolve
dart format --output=none --set-exit-if-changed .
dart analyze --fatal-infos
flutter test
```

Or: `just mobile-fmt` (auto-fix), `just mobile-check` (fmt check and
analyzer), `just mobile-test` (tests). Pre-push and CI both run
`just mobile-check`. Use `dart analyze`, not `flutter analyze`: the analyzer
plugins (`riverpod_lint` and this repo's rules in `packages/buzz_lints`)
report asynchronously, and `flutter analyze` can exit before their results
arrive. The plugins check `lib/` only (`test/analysis_options.yaml` leaves
them out). Suppress a plugin diagnostic with the plugin prefix, e.g.
`// ignore: buzz_lints/no_stateful_widget`. Run `dart analyze --fatal-infos`
from the repo root with no directory argument, or `just mobile-check`: a
folder argument such as `lib/` silently skips every plugin rule. To check
one file, pass the library; a `part` file is only checked together with
its library. Analysis
with the plugins needs pub.dev, because the analysis server resolves them
on every start. Root analysis excludes `packages/buzz_lints`, so when you
change the lint rules, use `just mobile-check` or open `packages/buzz_lints`
in its own editor window.

To run the app locally with a worktree-specific debug identity and a
started or reused iOS Simulator:

```bash
just mobile-dev
```

This runs `flutter run` against the app's configured community; it does not
start Docker or local relay services.

When run from a git worktree, `just mobile-dev` (and `just
mobile-build-android`) give the debug build a per-worktree app identifier
(keyed to the worktree directory name) and a branch-labelled app name via
`scripts/mobile-worktree-overrides.sh`, so builds from multiple worktrees
install side by side. Release builds are unaffected. `just mobile-clean`
removes stale worktree-suffixed installs from simulators/emulators. See
[README.md](README.md) for direct Xcode / Android Studio usage.

### Testing Conventions

Favor a few functional tests over many small ones. Every test is code we
maintain, so each one must protect a distinct user outcome or invariant.

- **Start with journeys.** For each user-visible flow, write one widget test
  that drives it through real widgets, notifiers and coordinators. Assert what
  the user sees and what is durably saved, not internal stages or call counts.
  Where Flutter can observe it, include semantics and non-primary input in the
  journey: screen-reader labels and actions, keyboard, alternate gestures, text
  scale and reduced motion.
- **Prefer a whole-app journey for flows that cross screens.** Unread state,
  channel loading, reconnects and navigation fail between pages, where a
  one-page test cannot see. `test/journeys/app_journey.dart` boots `App()`
  signed in to the in-memory `FakeRelay` and reads the screen through
  semantics; add a step to a journey in `test/journeys/` before writing a
  page-level test. When a journey depends on relay behavior `FakeRelay` does
  not model, teach the fake that behavior faithfully or keep a focused test.
- **Put failure paths inside the journey.** Retry, cancel, resume and a second
  request arriving midway are steps of a journey, not separate tests.
- **Fake only external boundaries:** network, relay, OS, browser and storage.
  Keep the flow's own notifiers and coordinators real. Override boundary
  providers with `ProviderScope(overrides: [...])`, using
  `WidgetHelpers.testable()` or a custom `ProviderScope` + `MaterialApp`.
- **Use focused tests only for what a journey can't enumerate or observe.**
  That means security and data-loss invariants, protocol or crypto vectors,
  pure functions with many input combinations, and accessibility or platform
  behavior owned by native code that a widget journey can't observe, such as
  VoiceOver stops and traits, Dynamic Type layout and reduced motion in native
  views. Make them table-driven where cases repeat.
- **Extend before adding.** When a review finds a defect, add a step to an
  existing journey or a row to an existing table. Don't add a new test per
  finding. When a Review-Proven Rule says to test each path, cover the paths
  as journey steps or table rows.
- **Delete what a journey covers.** Remove a lower-level test once a journey
  demonstrably catches the same failures; passing through the same path is not
  enough. Keep distinct safety, interop, accessibility and native-platform
  invariants.
- **Prove it can fail.** Break the production code a test guards once and
  confirm the test fails. A test that only exercises a fake protects nothing.

### Before opening a PR

These are the problems review most often sends back. For each one your change
touches, say in the PR description how the change meets it.

- **Kept behavior.** Before you restyle, move or replace a screen, list every
  control, gesture, screen-reader action, haptic and keyboard path it has on
  `main`. Each still works afterwards, or is listed under "Removed or changed
  on purpose" in the PR description. Check compact iPhone in portrait and
  landscape, iPad split view, Duo folded and unfolded, and Android with
  three-button navigation. Present native sheets and players as sheets or
  `.overFullScreen`, never `.fullScreen`, which detaches the Flutter view and
  pauses the app.
- **User work.** Clear a draft, attachment or recording only once its send
  has succeeded, it is saved in the outbox, or it shows as a pending row that
  restores it if the send fails. Popping or replacing a page, switching tab,
  community or identity, and covering the composer keep unsaved work, unless
  the flow's spec says otherwise (a covered voice recording is cancelled; a
  notification reply that may have sent keeps no draft). Make that a journey
  step: stage the work, take the path, assert the outcome.
- **Frames.** Nothing you add rebuilds a page, a list, or a hidden or covered
  tab when what it shows hasn't changed, including on keyboard frames,
  animation frames, resume and incoming events. Decoding, crypto, parsing,
  ranking, big sorts and store writes run off the UI isolate. Say what bounds
  each new loop, regex, sort and store write at its worst case (thousands of
  members, a long catch-up). The
  [Live-Path Performance Rules](#live-path-performance-rules) cover the live
  message paths.
- **Network.** For each new request, the description says what triggers it
  (render, scroll, reconnect, resume, send) and how many fire per client.
  Keep optional lookups and background work off the critical path of send,
  open and save, and bound background work. Retries back off. One that can't
  succeed (rejected, unauthorized, not found) stops in a visible failed
  state; connection and queued-send retries continue until the network
  returns. Superseded searches abort. Downloads and decodes have a size
  bound. Two URLs for the same file share one cache entry, but never across
  communities or accounts.
- **Failure paths.** For each saved, synced or retried state, walk these
  cases: retry after partial success, app killed mid-write, disk full,
  reconnect, and community or identity switch while work is in flight. A
  failed or partial load shows as failed, never as empty or "all caught up",
  and content already loaded stays visible. Cache a transient failure no
  longer than its retry. Handle the exact error: "expired" and "missing" are
  different outcomes. One unreadable record or relay leaves unrelated actions
  working.
- **Synced records and older builds.** A saved or synced choice wins over a
  new default. Update synced records read-modify-write, keeping fields you
  don't recognize. Drafts, the outbox, settings and synced records load data
  written by older builds, and their new fields are optional. Don't write
  migrations for the derived message cache: rebuild it when a change makes
  its format incompatible. The description says how the change behaves
  against older relays and app versions still in use.
- **Every entry point.** A flow reached from cold launch, a notification
  action, Siri or Shortcuts, a widget, a deep link, the share sheet or a
  background engine start passes the same gates (age, sign-in, community) and
  checks (event signatures, path checks after resolving symlinks). Exercise a
  new entry point through that entry point. A simulator will do; use a
  physical device only for what a simulator can't do (Siri, real push
  delivery), and say in Testing if you couldn't.
- **Accessibility.** Text fits with the longest real values (names, titles,
  counts) at the largest accessibility text size, with no fixed-height text
  boxes. Honor Reduce Motion through both `MediaQuery.disableAnimationsOf`
  (Android) and `accessibilityFeatures.reduceMotion` (iOS). Headings set
  `headingLevel`; `header: true` alone isn't announced. Buttons and selected
  state carry their traits. Every gesture-only action has a screen-reader
  action, and content behind a modal is hidden from the screen reader.
  Changed colors keep contrast: 4.5:1 for text, 3:1 for controls.
- **Specs.** Read the surface's section of [VISION_MOBILE.md](VISION_MOBILE.md),
  any spec in [docs/](docs/) and the NIPs in block/buzz that it uses. Follow
  their rules, timeouts and wording. To depart from VISION_MOBILE.md or a
  `docs/` spec, change that doc in the same PR, with its owner's review for
  VISION_MOBILE.md. To depart from a NIP, link the block/buzz change to it.
- **Description matches the diff.** Every change the description claims is in
  the diff, and every removal in the diff is in the description.

### Live-Path Performance Rules

Changes that touch live relay delivery, timeline formatting, row caches, or
widgets mounted on active conversations must follow these four rules:

- **Per-flush, not per-event.** Batch live relay events inside the subscriber
  and publish derived state at most once per flush, never once per event.
- **`select` on broad providers.** Watch only the slice a widget or provider
  reads (for example `channelsProvider`, `relaySessionProvider`, or
  `channelMessagesProvider`) so unrelated fields do not trigger rebuilds.
- **Never republish unchanged state.** Compare before assigning notifier state
  or emitting lists/maps; keep object identity stable for untouched rows and
  `TimelineMessage` values.
- **New hot-path subscribers need a budget entry.** Any new subscriber on the
  live message, thread, or scroll paths must add a deterministic count-based
  assertion (no wall clock, no real timers) in
  `test/features/channels/channel_live_work_budget_journey_test.dart`.
