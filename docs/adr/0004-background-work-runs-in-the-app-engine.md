---
status: proposed
---

# Background work runs in the app's own Flutter engine

When iOS wakes the mobile app in the background, for example for a [quick send](../../CONTEXT.md#quick-send), the work runs in the app's normal Dart code, in the same Flutter engine the window uses. The first caller starts the engine. A foreground launch starts it when the window scene connects. Starting it earlier can leave Flutter waiting for frames on an unfolded iPhone Duo. Without a scene, a quick send starts the engine before waiting for Dart to be ready, and a [notification reply](0004-notification-reply.md) starts it after iOS saves the text and sets the deadline, so startup counts against the reply's time budget. Other notification actions start the engine before forwarding the response to Flutter. The engine stops when the window's scene disconnects, and work that arrives after that, before a new scene, starts a fresh one the same way. A quick send at a launch with no window still can't be answered there, because the quick send host doesn't mount while the app is detached, so it fails at its 20 s deadline, as on main.

When iOS resumes a suspended app for a refresh, the app reads memberships, metadata, DM visibility and names, Huddle starts, latest messages and unread history through signed HTTP queries. Each grant checks its own deadline, expiry and foreground transition before issuing more work. A foreground list read supersedes it. The grant neither starts nor extends a live connection.

On a cold background launch for a `BGAppRefreshTask`, the app registers the task handler but does not start Flutter for the refresh. Without an attached engine the task completes as failed. If another action has started Flutter, the refresh still requires a previous foreground session and a loaded channel list.

## Activity freshness

Refresh the Activity feed when iOS gives the app a background refresh opportunity and check again when the app returns to the foreground. The first read improves what the user sees immediately. The second catches changes since that read, including anything missed if iOS skipped or interrupted it. For example, if a mention arrives after the background refresh, show the in-memory feed immediately and add the mention when the foreground check completes.

The longer-term plan is to keep the feed and its progress together for each account and community. After the initial load, request a bounded batch of changes, including updates and removals. Advance progress only through changes saved successfully. If the app falls behind, continue from that point. A missing or invalid checkpoint calls for a bounded initial load. A background read must yield to foreground work, and a rate limit on that read must not delay a send.

Today both reads fetch the latest bounded feed into memory. The background read shares the channel refresh deadline and request budget. The foreground read can replace it even when membership has not changed.

## Considered options

- **A second, lightweight engine for background work.** Rejected because it runs in its own isolate. While the app is also open, both would hold their own relay session and caches for the same community, for example its channel list and local pending messages, and could race, and avoiding that needs cross-engine coordination.
- **Reimplementing the background work natively.** Rejected because even a quick send needs the community's authenticated relay session, finding or opening the Bestie DM, and the same message tags the app writes. Duplicating that in Swift would have to stay wire-compatible with the Dart implementation.

## Consequences

A background launch that starts Flutter builds the widget tree, so background work can live in a widget that Home always builds and act through providers. It must not assume the app is in the foreground: once the app has been in the background past its grace period, the relay session has closed its socket, so work that publishes, such as a notification reply, reconnects for its duration. A refresh only needs HTTP. A background wake pays the cost of starting the app's Dart code.
