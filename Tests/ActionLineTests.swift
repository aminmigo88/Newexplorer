import XCTest
@testable import Newexplorer

// Fix 12 (build 49): file actions wait their turn and start in the order they came.
@MainActor final class ActionLineTests: XCTestCase {
    @MainActor private final class Board {
        var busy = true
        var order: [String] = []
    }

    private func settle() async { for _ in 0..<20 { await Task.yield() } }

    func testNothingRunningStartsAtOnce() async {
        let line = ActionLine()
        await line.turn { false }
        XCTAssertEqual(line.waiting, 0)
    }

    func testWaitingActionsStartInOrder() async {
        let line = ActionLine()
        let board = Board()
        var tasks: [Task<Void, Never>] = []
        for name in ["1", "2", "3", "4"] {
            tasks.append(Task { @MainActor in
                await line.turn { board.busy }
                board.busy = true
                board.order.append(name)
            })
            await settle()
        }
        XCTAssertEqual(line.waiting, 4)
        XCTAssertEqual(board.order, [])
        // Each finished action frees the app and wakes the next one; extra wakes don't let anyone overtake.
        for count in 1...4 {
            board.busy = false
            line.wake()
            line.wake()
            await settle()
            XCTAssertEqual(board.order, Array(["1", "2", "3", "4"].prefix(count)))
        }
        for task in tasks { await task.value }
        XCTAssertEqual(line.waiting, 0)
    }

    func testWokenTooEarlyKeepsItsPlace() async {
        let line = ActionLine()
        let board = Board()
        let a = Task { @MainActor in await line.turn { board.busy }; board.order.append("a") }
        await settle()
        let b = Task { @MainActor in await line.turn { board.busy }; board.order.append("b") }
        await settle()
        // Woken while still busy: "a" checks, finds the app busy and goes back to the front.
        line.wake()
        await settle()
        XCTAssertEqual(board.order, [])
        board.busy = false
        line.wake()
        await settle()
        XCTAssertEqual(board.order.first, "a")
        line.wake()
        await a.value
        await b.value
        XCTAssertEqual(board.order, ["a", "b"])
    }
}
