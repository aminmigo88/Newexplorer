import BackgroundTasks
import Foundation
import ObjectiveC
import UIKit

// Keeps a copy, move, paste or Send to going after you leave NewExplorer.
// On iOS 26 and later the system runs it as a continued processing task: it shows the progress with a Stop
// button outside the app. Swiping the app away in the app switcher still stops it. Every iOS version also gets
// the usual short grace period, so a transfer that is about to finish isn't cut off.
//
// CI builds with the iOS 18.5 SDK, which doesn't declare BGContinuedProcessingTask, so the request is created
// by name at run time and the task is reached through NSProgressReporting and `updateTitle:subtitle:`.

/// The running task the system shows while a transfer continues outside the app.
protocol ContinuedTransferTask: AnyObject {
    func report(completed: Int64, total: Int64)
    func retitle(_ title: String, subtitle: String)
    func finish(success: Bool)
}

/// Asks the system for a continued task. `launched` gets the task when it starts; `expired` runs when the
/// system or the person stops it.
protocol ContinuedTaskScheduler: AnyObject {
    func submit(id: String, title: String, subtitle: String,
                launched: @escaping @MainActor (ContinuedTransferTask) -> Void,
                expired: @escaping @MainActor () -> Void) -> Bool
    func cancel(id: String)
}

final class SystemContinuedTask: ContinuedTransferTask {
    private let task: BGTask

    init(_ task: BGTask) {
        self.task = task
    }

    func report(completed: Int64, total: Int64) {
        guard let progress = (task as? ProgressReporting)?.progress else { return }
        if progress.totalUnitCount != total { progress.totalUnitCount = total }
        progress.completedUnitCount = completed
    }

    func retitle(_ title: String, subtitle: String) {
        let selector = NSSelectorFromString("updateTitle:subtitle:")
        guard task.responds(to: selector) else { return }
        _ = task.perform(selector, with: title as NSString, with: subtitle as NSString)
    }

    func finish(success: Bool) {
        task.setTaskCompleted(success: success)
    }
}

final class SystemContinuedTaskScheduler: ContinuedTaskScheduler {
    func submit(id: String, title: String, subtitle: String,
                launched: @escaping @MainActor (ContinuedTransferTask) -> Void,
                expired: @escaping @MainActor () -> Void) -> Bool {
        // Before iOS 26 there is no such request; the grace period is all there is.
        guard let request = BackgroundTransfer.makeRequest(identifier: id, title: title, subtitle: subtitle) else { return false }
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: nil) { task in
            task.expirationHandler = {
                Task { @MainActor in expired() }
            }
            Task { @MainActor in launched(SystemContinuedTask(task)) }
        }
        guard registered else { return false }
        do {
            try BGTaskScheduler.shared.submit(request)
            return true
        } catch {
            return false
        }
    }

    func cancel(id: String) {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id)
    }
}

@MainActor
final class BackgroundTransfer {
    static let shared = BackgroundTransfer()

    /// "<bundle ID>.transfer" when Info.plist permits "<bundle ID>.transfer.*". Without that entry the system
    /// would refuse the request, so none is made.
    nonisolated static func identifierPrefix(bundleID: String?, permitted: [String]?) -> String? {
        guard let bundleID, !bundleID.isEmpty, let permitted else { return nil }
        let prefix = bundleID + ".transfer"
        return permitted.contains(prefix + ".*") ? prefix : nil
    }

    nonisolated static var appIdentifierPrefix: String? {
        identifierPrefix(bundleID: Bundle.main.bundleIdentifier,
                         permitted: Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String])
    }

    /// BGContinuedProcessingTaskRequest(identifier:title:subtitle:) found by name; nil before iOS 26.
    nonisolated static func makeRequest(identifier: String, title: String, subtitle: String) -> BGTaskRequest? {
        guard let requestClass = NSClassFromString("BGContinuedProcessingTaskRequest") else { return nil }
        let allocSelector = NSSelectorFromString("alloc")
        let initSelector = NSSelectorFromString("initWithIdentifier:title:subtitle:")
        guard let allocMethod = class_getClassMethod(requestClass, allocSelector),
              let initMethod = class_getInstanceMethod(requestClass, initSelector) else { return nil }
        typealias Alloc = @convention(c) (AnyObject, Selector) -> UnsafeMutableRawPointer?
        typealias Initialize = @convention(c) (UnsafeMutableRawPointer, Selector, NSString, NSString, NSString) -> UnsafeMutableRawPointer?
        let alloc = unsafeBitCast(method_getImplementation(allocMethod), to: Alloc.self)
        let initialize = unsafeBitCast(method_getImplementation(initMethod), to: Initialize.self)
        // alloc hands over an owned object; init takes it over and hands back an owned object (or nil).
        guard let blank = alloc(requestClass as AnyObject, allocSelector),
              let made = initialize(blank, initSelector, identifier as NSString, title as NSString, subtitle as NSString) else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(made).takeRetainedValue() as? BGTaskRequest
    }

    private struct Job {
        let id: String
        var task: ContinuedTransferTask?
    }

    private let scheduler: ContinuedTaskScheduler
    private let prefix: String?
    private let useGracePeriod: Bool
    private var job: Job?
    private var onExpire: (@MainActor () -> Void)?
    private var title = ""
    private var subtitle = ""
    private var completedUnits: Int64 = 0
    private var totalUnits: Int64 = -1
    private var shownTitle = ""
    private var shownSubtitle = ""
    private var lastRetitle: TimeInterval = 0
    private var grace: UIBackgroundTaskIdentifier = .invalid

    init(scheduler: ContinuedTaskScheduler = SystemContinuedTaskScheduler(),
         identifierPrefix: String? = BackgroundTransfer.appIdentifierPrefix,
         useGracePeriod: Bool = true) {
        self.scheduler = scheduler
        self.prefix = identifierPrefix
        self.useGracePeriod = useGracePeriod
    }

    /// True while the system holds a task for the current transfer (submitted or running).
    var isHoldingTask: Bool { job != nil }

    /// A transfer starts. A transfer that was queued behind another keeps the task that is already there.
    func begin(title: String, onExpire: @escaping @MainActor () -> Void) {
        self.onExpire = onExpire
        self.title = title
        subtitle = ""
        completedUnits = 0
        totalUnits = -1
        beginGracePeriod()
        if job != nil {
            push(force: true)
            return
        }
        guard let prefix else { return }
        let id = prefix + "." + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12))
        job = Job(id: id, task: nil)
        let submitted = scheduler.submit(id: id, title: title, subtitle: "Starting…", launched: { [weak self] task in
            self?.launched(id: id, task: task)
        }, expired: { [weak self] in
            self?.expired(id: id)
        })
        if !submitted, job?.id == id { job = nil }
    }

    /// Progress of the running transfer; `fraction` is nil while the size isn't known yet.
    func update(title: String, subtitle: String, fraction: Double?) {
        self.title = title
        self.subtitle = subtitle
        if let fraction, fraction.isFinite {
            completedUnits = Int64((min(max(fraction, 0), 1) * 1000).rounded(.down))
            totalUnits = 1000
        } else {
            completedUnits = 0
            totalUnits = -1
        }
        push(force: false)
    }

    /// The transfer (and any queued behind it) ended.
    func end(success: Bool) {
        onExpire = nil
        if let current = job {
            job = nil
            if let task = current.task {
                if success { task.report(completed: 1000, total: 1000) }
                task.finish(success: success)
            } else {
                scheduler.cancel(id: current.id)
            }
        }
        endGracePeriod()
    }

    private func launched(id: String, task: ContinuedTransferTask) {
        guard job?.id == id else {
            // The transfer ended before the system started the task.
            task.finish(success: true)
            return
        }
        job?.task = task
        shownTitle = ""
        shownSubtitle = ""
        push(force: true)
    }

    private func expired(id: String) {
        guard let current = job, current.id == id else { return }
        job = nil
        current.task?.finish(success: false)
        let stop = onExpire
        onExpire = nil
        // The person tapped Stop, or the system needed the resources: stop the transfer like Cancel does.
        stop?()
    }

    private func push(force: Bool) {
        guard let task = job?.task else { return }
        task.report(completed: completedUnits, total: totalUnits)
        guard title != shownTitle || subtitle != shownSubtitle else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastRetitle >= 1 else { return }
        lastRetitle = now
        shownTitle = title
        shownSubtitle = subtitle
        task.retitle(title, subtitle: subtitle)
    }

    private func beginGracePeriod() {
        guard useGracePeriod, grace == .invalid else { return }
        grace = UIApplication.shared.beginBackgroundTask(withName: "NewExplorer transfer") { [weak self] in
            // iOS calls this on the main thread when the grace period runs out.
            MainActor.assumeIsolated {
                guard let self else { return }
                self.endGracePeriod()
            }
        }
    }

    private func endGracePeriod() {
        guard grace != .invalid else { return }
        UIApplication.shared.endBackgroundTask(grace)
        grace = .invalid
    }
}
