---
status: proposed
---

# Background work runs in the app's own Flutter engine

When iOS wakes the mobile app in the background, for example for a [quick send](../../CONTEXT.md#quick-send), the work runs in the app's normal Dart code, in the same Flutter engine the window uses. The app starts its engine when the process launches, so a cold background launch, with or without a window, runs `main()` before the intent's `perform()` asks Dart for anything. The engine stops when the window's scene disconnects, and work that arrives after that, before a new scene, starts a fresh one the same way. A quick send at a launch with no window still can't be answered there, because the quick send host doesn't mount while the app is detached, so it fails at its 20 s deadline, as on main.

When iOS resumes a suspended app for a refresh, the app reads memberships, metadata, DM visibility and names, Huddle starts, latest messages and unread history through signed HTTP queries. Each grant checks its own deadline, expiry and foreground transition before issuing more work. A foreground list read supersedes it. The grant neither starts nor extends a live connection.

A cold launch for a `BGAppRefreshTask` reaches Dart the same way, but the refresh skips it: it refreshes only an app that has been opened since launch and has its channel list loaded. So background refresh covers only an app iOS resumes from suspension; refreshing on a cold launch is future work. Until then, a cold launch still costs what any background launch does: once sign-in settles, startup connects the relay session and reads the channel list once, and the grace period closes the socket. The cold-launch work either removes that or uses it for the refresh. A task that arrives after the scene's engine stopped completes as failed at once rather than start a new engine.

## Considered options

- **A second, lightweight engine for background work.** Rejected because it runs in its own isolate. While the app is also open, both would hold their own relay session and caches for the same community, for example its channel list and local pending messages, and could race, and avoiding that needs cross-engine coordination.
- **Reimplementing the background work natively.** Rejected because even a quick send needs the community's authenticated relay session, finding or opening the Bestie DM, and the same message tags the app writes. Duplicating that in Swift would have to stay wire-compatible with the Dart implementation.

## Consequences

A background launch still builds the widget tree, so background work can live in a widget that Home always builds and act through providers. It must not assume the app is in the foreground: once the app has been in the background past its grace period, the relay session has closed its socket, so work that publishes, such as a notification reply, reconnects for its duration. A refresh only needs HTTP. A background wake pays the cost of starting the app's Dart code.
