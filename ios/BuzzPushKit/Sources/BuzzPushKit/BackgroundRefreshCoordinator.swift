import Foundation

/// What native tells Dart about the background refresh in progress.
public enum BackgroundRefreshDelivery: Equatable, Sendable {
    /// Start refreshing. `id` names the run, for `finish(run:success:)`.
    /// `elapsed` is how long the task has already been running, which
    /// includes time spent waiting for Dart to attach.
    case run(id: Int, elapsed: TimeInterval)
    /// iOS is ending the task: stop now.
    case expire
}

/// How an expiry found the run.
public enum BackgroundRefreshExpiry: Equatable, Sendable {
    /// No run was in progress.
    case idle
    /// Dart was told to stop, and the run was completed as failed.
    case stoppedDart
    /// Dart never attached, so it never saw the run. The run was completed as
    /// failed. This happens when iOS launches a terminated app for the task
    /// and Dart does not start in the background.
    case neverDelivered
}

/// Hands one iOS background refresh task at a time to Dart, and completes it
/// exactly once.
///
/// iOS may launch the app in the background only for this task, and run the
/// task handler before Dart has started. The coordinator keeps that run until
/// Dart attaches, like `APNsRegistrationBuffer` does for the push token.
///
/// All calls must come from one queue (the main queue in the app). iOS may
/// call the expiration handler on another queue, so hop to it first.
public final class BackgroundRefreshCoordinator {
    private struct Run {
        let id: Int
        let startedAt: Date
        let complete: (Bool) -> Void
        var delivered = false
    }

    private let now: () -> Date
    private var run: Run?
    private var runs = 0
    private var deliver: ((BackgroundRefreshDelivery) -> Void)?

    public init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    /// Whether a run is waiting for Dart or being refreshed by it.
    public var isRunning: Bool { run != nil }

    /// Whether the run is waiting for Dart to attach.
    public var isWaitingForDart: Bool { run.map { !$0.delivered } ?? false }

    /// Starts a run and returns its id, for `expire(run:)`. `complete` is
    /// called exactly once with whether the refresh succeeded. iOS runs one
    /// refresh task at a time, so a run that starts while another is in
    /// progress is completed as failed at once, and this returns nil.
    @discardableResult
    public func begin(complete: @escaping (Bool) -> Void) -> Int? {
        guard run == nil else {
            complete(false)
            return nil
        }
        runs += 1
        run = Run(id: runs, startedAt: now(), complete: complete)
        flush()
        return runs
    }

    /// Dart is ready to receive deliveries. Replaces an earlier attachment (a
    /// restarted engine), and delivers a run that was waiting.
    public func attach(_ deliver: @escaping (BackgroundRefreshDelivery) -> Void) {
        self.deliver = deliver
        flush()
    }

    /// Dart's engine stopped. A run it was refreshing will get no answer, so
    /// it completes as failed now. A run it never saw stays waiting for the
    /// next `attach`.
    public func detach() {
        deliver = nil
        guard let run, run.delivered else { return }
        self.run = nil
        run.complete(false)
    }

    /// Dart finished the run with this id. Ignored when that run already
    /// ended, such as by expiry, even if another run has begun since: a late
    /// answer must not end the next one. Returns whether this completed the
    /// run.
    @discardableResult
    public func finish(run id: Int, success: Bool) -> Bool {
        guard let run, run.id == id else { return false }
        self.run = nil
        run.complete(success)
        return true
    }

    /// iOS is ending the task that began the run with this id. Dart is told
    /// to stop if it was running it, and the run is completed as failed
    /// without waiting for Dart's answer. Like `finish(run:success:)`, this
    /// leaves any other run going: an ended task's handler must not end the
    /// next one.
    @discardableResult
    public func expire(run id: Int) -> BackgroundRefreshExpiry {
        guard let run, run.id == id else { return .idle }
        self.run = nil
        let wasDelivered = run.delivered
        if wasDelivered { deliver?(.expire) }
        run.complete(false)
        return wasDelivered ? .stoppedDart : .neverDelivered
    }

    private func flush() {
        guard var pending = run, !pending.delivered, let deliver else { return }
        pending.delivered = true
        run = pending
        // The wall clock can be set back while the run waits, by the user or a
        // network time update. That must not give Dart more time than iOS does.
        let elapsed = max(0, now().timeIntervalSince(pending.startedAt))
        deliver(.run(id: pending.id, elapsed: elapsed))
    }
}
