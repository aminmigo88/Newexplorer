import Foundation

// File actions (paste, rename, delete…) run one at a time, in the order they were started.
// An action that comes while another is running waits here instead of checking every tenth of a second,
// and actions that wait start in the order they came.
@MainActor
final class ActionLine {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var queued = 0

    var waiting: Int { queued }

    // Returns once nothing is running and every action that came earlier has started.
    func turn(busy: () -> Bool) async {
        guard queued > 0 || busy() else { return }
        queued += 1
        defer { queued -= 1 }
        var first = true
        while first || busy() {
            // Back in front of the line when woken too early, so nobody overtakes it.
            let front = !first
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if front { waiters.insert(continuation, at: 0) } else { waiters.append(continuation) }
            }
            first = false
        }
    }

    // Lets the first waiting action check again. Called each time the app stops being busy.
    func wake() {
        guard !waiters.isEmpty else { return }
        waiters.removeFirst().resume()
    }
}
