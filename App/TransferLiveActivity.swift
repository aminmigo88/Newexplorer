import ActivityKit
import Foundation

/// Decides when a new progress state is worth sending to the Live Activity. iOS limits how often an
/// activity may change, so updates go out at most once a second, unless the title changes (next file) or
/// the percent moves by at least 5 points.
struct LiveActivityPacer {
    static let interval: TimeInterval = 1.0
    static let percentStep = 0.05
    private var lastSent: TimeInterval?
    private var lastState: TransferActivityAttributes.ContentState?

    mutating func shouldSend(_ state: TransferActivityAttributes.ContentState, now: TimeInterval) -> Bool {
        guard state != lastState else { return false }
        let titleChanged = state.title != lastState?.title
        let jump = abs((state.fraction ?? 0) - (lastState?.fraction ?? 0)) >= Self.percentStep
        let due = lastSent.map { now - $0 >= Self.interval } ?? true
        guard due || titleChanged || jump else { return false }
        lastSent = now
        lastState = state
        return true
    }
}

/// Shows a running copy or move on the Lock Screen and in the Dynamic Island.
/// On iOS 26 and later the system's own progress view for the continued transfer already shows there,
/// so no activity is started while the system holds that task.
@MainActor
final class TransferLiveActivity {
    static let shared = TransferLiveActivity()

    private var activity: Activity<TransferActivityAttributes>?
    private var pacer = LiveActivityPacer()

    /// The text shown once a transfer ends.
    nonisolated static func outcome(cancelled: Bool, failed: Bool) -> String {
        cancelled ? "Cancelled" : failed ? "Failed" : "Done"
    }

    func begin(verb: String, title: String) {
        guard activity == nil, !BackgroundTransfer.shared.isHoldingTask,
              ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        pacer = LiveActivityPacer()
        let state = TransferActivityAttributes.ContentState(title: title, detail: "", timing: "Calculating size…", fraction: nil, outcome: nil)
        _ = pacer.shouldSend(state, now: ProcessInfo.processInfo.systemUptime)
        do {
            activity = try Activity.request(attributes: TransferActivityAttributes(verb: verb),
                                            content: ActivityContent(state: state, staleDate: nil))
        } catch {
            activity = nil
        }
    }

    func update(title: String, detail: String, timing: String, fraction: Double?) {
        guard let activity else { return }
        let state = TransferActivityAttributes.ContentState(title: title, detail: detail, timing: timing, fraction: fraction, outcome: nil)
        guard pacer.shouldSend(state, now: ProcessInfo.processInfo.systemUptime) else { return }
        Task { await activity.update(ActivityContent(state: state, staleDate: nil)) }
    }

    /// The transfer and any queued behind it ended. The final state stays on the Lock Screen for a few seconds.
    func end(title: String, outcome: String) {
        guard let activity else { return }
        self.activity = nil
        let state = TransferActivityAttributes.ContentState(title: title, detail: "", timing: "", fraction: 1, outcome: outcome)
        Task {
            await activity.end(ActivityContent(state: state, staleDate: nil),
                               dismissalPolicy: .after(Date().addingTimeInterval(4)))
        }
    }
}
