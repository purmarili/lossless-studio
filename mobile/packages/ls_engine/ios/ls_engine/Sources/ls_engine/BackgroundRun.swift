import BackgroundTasks
import UIKit

/// Lets an export finish after the user leaves the app.
///
/// iOS 26 and later: a "continued processing" task. The system shows the export's progress
/// (with a stop button) and keeps the app running. Earlier versions only give the app about
/// half a minute after it leaves the screen, which is enough for short lossless exports.
///
/// All methods are called on the main thread.
final class BackgroundRun {
  static let shared = BackgroundRun()

  private var registered = false
  private var running = false
  private var fraction = 0.0
  private var onStop: (() -> Void)?
  private var task: AnyObject?   // BGContinuedProcessingTask; AnyObject because of availability
  private var grace: UIBackgroundTaskIdentifier = .invalid

  /// Listed in the app's Info.plist under BGTaskSchedulerPermittedIdentifiers.
  private var identifier: String { (Bundle.main.bundleIdentifier ?? "app") + ".export" }

  /// [onStop] runs when the user stops the export from the system's progress display, or when
  /// the system has to end it.
  func begin(title: String, onStop: @escaping () -> Void) {
    end(success: false)
    running = true
    fraction = 0
    self.onStop = onStop
    grace = UIApplication.shared.beginBackgroundTask(withName: "export") { [weak self] in
      self?.endGrace()
    }
    if #available(iOS 26.0, *) { submit(title: title) }
  }

  func progress(_ value: Double) {
    fraction = min(max(value, 0), 1)
    if #available(iOS 26.0, *), let task = task as? BGContinuedProcessingTask {
      task.progress.completedUnitCount = Int64(fraction * 1000)
    }
  }

  func end(success: Bool) {
    guard running else { return }
    running = false
    onStop = nil
    if #available(iOS 26.0, *), let task = task as? BGContinuedProcessingTask {
      task.progress.completedUnitCount = success ? 1000 : task.progress.completedUnitCount
      task.setTaskCompleted(success: success)
    }
    task = nil
    endGrace()
  }

  private func endGrace() {
    guard grace != .invalid else { return }
    UIApplication.shared.endBackgroundTask(grace)
    grace = .invalid
  }

  @available(iOS 26.0, *)
  private func submit(title: String) {
    // Without the identifier in Info.plist the scheduler would stop the app: check first.
    let permitted = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
    guard permitted.contains(identifier) else { return }
    if !registered {
      registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { [weak self] task in
        guard let task = task as? BGContinuedProcessingTask else {
          task.setTaskCompleted(success: false)
          return
        }
        self?.started(task)
      }
    }
    guard registered else { return }
    let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: title, subtitle: "Exporting your video")
    request.strategy = .fail   // start now or not at all: the export itself is already running
    // Effects are drawn on the graphics chip; without this, only lossless exports can continue.
    if BGTaskScheduler.supportedResources.contains(.gpu) { request.requiredResources = .gpu }
    try? BGTaskScheduler.shared.submit(request)
  }

  @available(iOS 26.0, *)
  private func started(_ task: BGContinuedProcessingTask) {
    guard running else {
      task.setTaskCompleted(success: true)   // the export finished before the system got here
      return
    }
    self.task = task
    task.progress.totalUnitCount = 1000
    task.progress.completedUnitCount = Int64(fraction * 1000)
    task.expirationHandler = { [weak self] in
      DispatchQueue.main.async {
        guard let self, self.running else { return }
        let stop = self.onStop
        self.end(success: false)
        stop?()
      }
    }
  }
}
