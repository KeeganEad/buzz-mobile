---
status: proposed
---

# Background work runs in the app's own Flutter engine

When iOS wakes the mobile app in the background, for example for a [quick send](../../CONTEXT.md#quick-send), the work runs in the app's normal Dart code, in the same Flutter engine the window uses. The app starts its engine when the process launches, so a cold background launch, with or without a window, runs `main()` before the intent's `perform()` asks Dart for anything. The engine stops when the window's scene disconnects, and work that arrives after that, before a new scene, starts a fresh one the same way. A quick send at a launch with no window still can't be answered there, because the quick send host doesn't mount while the app is detached, so it fails at its 20 s deadline, as on main.

When iOS resumes a suspended app for a refresh, the app reads memberships, metadata, DM visibility and names, Huddle starts, latest messages and unread history through signed HTTP queries. Each grant checks its own deadline, expiry and foreground transition before issuing more work. A foreground list read supersedes it. The grant neither starts nor extends a live connection.

A cold background launch uses the same HTTP refresh when the current account has a saved list. An iOS session built while paused, detached or inactive waits for a foreground resume or an explicit send before connecting. iOS can launch a background scene that Flutter reports as inactive. A foreground launch that passes through inactive starts live updates on resume. A notification reply checks membership locally when possible. If the list has yet to load, the reply requests a connection first so that load can finish. A grant skips an ongoing startup read to prevent the older response from overwriting newer memberships. A mounted Quick Send host can request a connection to look up an uncached Bestie or to send. Both operations release their holds when they finish. A grant waits up to five seconds for sign-in and leaves a first load to the foreground. A task delivered after the scene engine stopped still fails promptly.

## Considered options

- **A second, lightweight engine for background work.** Rejected because it runs in its own isolate. While the app is also open, both would hold their own relay session and caches for the same community, for example its channel list and local pending messages, and could race, and avoiding that needs cross-engine coordination.
- **Reimplementing the background work natively.** Rejected because even a quick send needs the community's authenticated relay session, finding or opening the Bestie DM, and the same message tags the app writes. Duplicating that in Swift would have to stay wire-compatible with the Dart implementation.

## Consequences

A background launch still builds the widget tree, so background work can live in a widget that Home always builds and act through providers. It must not assume the app is in the foreground: once the app has been in the background past its grace period, the relay session has closed its socket, so work that publishes, such as a notification reply, reconnects for its duration. A refresh only needs HTTP. A background wake pays the cost of starting the app's Dart code.
