import XCTest
@testable import Newexplorer

// Build 43, feature 6: the Live Activity for copies and moves.
final class Build43LiveActivityTests: XCTestCase {
    private func state(_ title: String = "Copying a.mov", fraction: Double? = nil, outcome: String? = nil) -> TransferActivityAttributes.ContentState {
        TransferActivityAttributes.ContentState(title: title, detail: "", timing: "", fraction: fraction, outcome: outcome)
    }

    func testLiveActivitySendsAtMostOncePerSecondUnlessTheFileOrPercentJumps() {
        var pacer = LiveActivityPacer()
        XCTAssertTrue(pacer.shouldSend(state(fraction: 0.10), now: 100))
        // Same state again: nothing to send.
        XCTAssertFalse(pacer.shouldSend(state(fraction: 0.10), now: 105))
        // A small move inside the second waits.
        XCTAssertFalse(pacer.shouldSend(state(fraction: 0.12), now: 100.4))
        // Once a second has passed it goes out.
        XCTAssertTrue(pacer.shouldSend(state(fraction: 0.12), now: 101.1))
        // A 5-point jump or the next file goes out at once.
        XCTAssertTrue(pacer.shouldSend(state(fraction: 0.20), now: 101.2))
        XCTAssertTrue(pacer.shouldSend(state("Copying b.mov", fraction: 0.21), now: 101.3))
    }

    func testLiveActivityShowsPercentAndOutcome() {
        XCTAssertEqual(state().percentText, "…")
        XCTAssertEqual(state(fraction: 0.426).percentText, "42%")
        XCTAssertEqual(state(fraction: 1.7).percentText, "100%")
        XCTAssertEqual(state(outcome: "Done").percentText, "100%")
        XCTAssertEqual(state(outcome: "Cancelled").percentText, "–")
        XCTAssertEqual(TransferLiveActivity.outcome(cancelled: false, failed: false), "Done")
        XCTAssertEqual(TransferLiveActivity.outcome(cancelled: true, failed: false), "Cancelled")
        XCTAssertEqual(TransferLiveActivity.outcome(cancelled: false, failed: true), "Failed")
        XCTAssertEqual(state(outcome: "Done").symbol, "checkmark.circle.fill")
        XCTAssertEqual(state(outcome: "Failed").symbol, "exclamationmark.triangle.fill")
        XCTAssertEqual(state().symbol, "arrow.left.arrow.right.circle.fill")
    }
}
