import BackgroundTasks
import BuzzPushKit
import Flutter
import UIKit
import os.log

/// Lets iOS wake the app now and then to run Dart's usual refresh, so content
/// is current when the user next opens the app.
///
/// iOS grants the time at its own discretion through a `BGAppRefreshTask`.
/// This class schedules the request, hands each granted task to Dart over the
/// `buzz/background_refresh` channel and completes the task when Dart answers
/// or iOS runs out of patience. `BackgroundRefreshCoordinator` holds the run
/// when Dart is not attached yet and guarantees it completes once.
///
/// A task that arrives with no engine running, after a launch in the
/// background or after the scene's engine stopped, starts one first through
/// `startEngine`, and the run waits until its Dart attaches.
final class BuzzBackgroundRefresh {
  /// iOS decides when to run the task. This is only the earliest it may.
  private static let earliestBeginInterval: TimeInterval = 15 * 60

  private let coordinator = BackgroundRefreshCoordinator()
  /// `submit` blocks while it talks to the scheduler, so it runs here rather
  /// than on the main thread, which is also Dart's UI thread.
  private let scheduling = DispatchQueue(
    label: "buzz.background-refresh.schedule", qos: .utility)
  private let identifier: String
  private var channel: FlutterMethodChannel?
  private var enterBackgroundObserver: NSObjectProtocol?
  /// Starts the app's engine when none is running. Called before each run
  /// begins, so the run has a Dart to deliver it to.
  var startEngine: (() -> Void)?

  /// Whether a run is waiting for Dart or being refreshed by it.
  var isRunning: Bool { coordinator.isRunning }

  init() {
    identifier = Self.permittedIdentifier()
  }

  deinit {
    if let enterBackgroundObserver {
      NotificationCenter.default.removeObserver(enterBackgroundObserver)
    }
  }

  /// The one task identifier the app declares in its Info.plist, which derives
  /// it from the bundle identifier so every build's identifier matches.
  static func permittedIdentifier() -> String {
    let declared =
      Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers")
      as? [String]
    guard let declared, declared.count == 1, let identifier = declared.first,
      !identifier.isEmpty
    else {
      preconditionFailure(
        "Info.plist must declare exactly one BGTaskSchedulerPermittedIdentifiers entry")
    }
    return identifier
  }

  /// Registers the task handler, which iOS requires before launch finishes,
  /// and schedules a request whenever the app goes to the background.
  func register() {
    let registered = BGTaskScheduler.shared.register(
      forTaskWithIdentifier: identifier, using: .main
    ) { [weak self] task in
      guard let refresh = task as? BGAppRefreshTask else {
        assertionFailure("Unexpected background task type for \(task.identifier)")
        task.setTaskCompleted(success: false)
        return
      }
      self?.handle(refresh)
    }
    if !registered {
      reportFailure("iOS refused to register the background refresh task \(identifier)")
    }
    enterBackgroundObserver = NotificationCenter.default.addObserver(
      forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
    ) { [weak self] _ in
      self?.schedule()
    }
  }

  /// Connects the Dart side. Runs that were waiting are delivered once Dart
  /// calls `attach`.
  func attach(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(
      name: "buzz/background_refresh", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "attach" else {
        result(FlutterMethodNotImplemented)
        return
      }
      self?.dartAttached()
      result(nil)
    }
    self.channel = channel
  }

  /// The engine stopped. A run its Dart was refreshing can no longer answer,
  /// so it completes as failed now. A run Dart never saw waits for the next
  /// engine's `attach`.
  func detach() {
    channel?.setMethodCallHandler(nil)
    channel = nil
    coordinator.detach()
  }

  private func dartAttached() {
    coordinator.attach { [weak self] delivery in
      self?.deliver(delivery)
    }
  }

  private func handle(_ task: BGAppRefreshTask) {
    // Ask for the next run now: iOS may suspend the app as soon as this task
    // completes, before a request made after it is submitted.
    schedule()
    let run = beginRun { [scheduling] success in
      // Behind the submit above, so the next request is in before iOS can
      // suspend the app for this one.
      scheduling.async { task.setTaskCompleted(success: success) }
    }
    guard let run else {
      reportFailure("A background refresh began while another was still running")
      return
    }
    task.expirationHandler = { [weak self] in
      // The handler may run on any queue; the coordinator is main-queue only.
      DispatchQueue.main.async {
        guard let self else { return }
        if self.coordinator.expire(run: run) == .neverDelivered {
          // The engine started for this task did not attach in time.
          os_log(
            "Buzz background refresh expired before Dart attached", type: .info)
        }
      }
    }
  }

  /// Starts the engine if none is running, then begins a run that completes
  /// through `completeTask`. Returns nil when a run was already going.
  func beginRun(completeTask: @escaping (Bool) -> Void) -> Int? {
    startEngine?()
    return coordinator.begin(complete: completeTask)
  }

  private func deliver(_ delivery: BackgroundRefreshDelivery) {
    switch delivery {
    case .run(let id, let elapsed):
      guard let channel else {
        reportFailure("Dart attached to the background refresh without a channel")
        coordinator.finish(run: id, success: false)
        return
      }
      channel.invokeMethod("run", arguments: ["elapsedMs": Int(elapsed * 1000)]) {
        [weak self] reply in
        self?.dartReplied(reply, run: id)
      }
    case .expire:
      channel?.invokeMethod("expire", arguments: nil)
    }
  }

  private func dartReplied(_ reply: Any?, run id: Int) {
    guard let success = reply as? Bool else {
      // A FlutterError, a missing handler or a malformed answer: Dart did not
      // run the refresh, and that is a bug rather than a failed refresh.
      reportFailure("Dart could not run the background refresh: \(String(describing: reply))")
      coordinator.finish(run: id, success: false)
      return
    }
    coordinator.finish(run: id, success: success)
  }

  /// Asks iOS for the next run, replacing any request already pending. It
  /// fails where iOS offers no background
  /// refresh (the Simulator, or Background App Refresh turned off), which is
  /// expected there, so it is only logged.
  private func schedule() {
    let request = BGAppRefreshTaskRequest(identifier: identifier)
    request.earliestBeginDate = Date(timeIntervalSinceNow: Self.earliestBeginInterval)
    scheduling.async {
      do {
        try BGTaskScheduler.shared.submit(request)
      } catch {
        os_log(
          "Buzz could not schedule a background refresh: %{public}@", type: .info,
          error.localizedDescription)
      }
    }
  }

  private func reportFailure(_ message: String) {
    os_log("Buzz background refresh: %{public}@", type: .error, message)
    assertionFailure(message)
  }
}
