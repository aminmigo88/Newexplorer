import Photos
import XCTest
@testable import Newexplorer

// Fix 3 (build 49): a cancel or a failed write that comes before Photos returns the request ID
// still cancels the request once the ID arrives.
final class PhotosExportTests: XCTestCase {
    struct Broken: Error {}

    func testCancelBeforeRequestIDStillCancels() {
        let state = PhotoExportState()
        XCTAssertNil(state.stop(CancellationError()), "No ID to cancel yet")
        XCTAssertTrue(state.started(42), "The request must be cancelled as soon as its ID arrives")
        guard case .failure(let reason)? = state.finish() else { return XCTFail("Should end with the cancel") }
        XCTAssertTrue(reason is CancellationError)
    }

    func testCancelAfterRequestIDReturnsIt() {
        let state = PhotoExportState()
        XCTAssertFalse(state.started(7))
        XCTAssertEqual(state.stop(CancellationError()), 7)
    }

    func testFailedWriteBeforeIDIsCancelledLater() {
        let state = PhotoExportState()
        XCTAssertNil(state.write { throw Broken() })
        XCTAssertTrue(state.started(9))
        guard case .failure(let reason)? = state.finish() else { return XCTFail("Should end with the write error") }
        XCTAssertTrue(reason is Broken)
    }

    func testFailedWriteAfterIDReturnsIt() {
        let state = PhotoExportState()
        _ = state.started(5)
        XCTAssertEqual(state.write { throw Broken() }, 5)
    }

    func testNoWritesAfterStopAndFinishOnlyOnce() {
        let state = PhotoExportState()
        _ = state.started(3)
        var writes = 0
        XCTAssertNil(state.write { writes += 1 })
        _ = state.stop(CancellationError())
        XCTAssertNil(state.write { writes += 1 })
        XCTAssertEqual(writes, 1)
        XCTAssertNotNil(state.finish())
        XCTAssertNil(state.finish(), "Photos' completion must only resume once")
        XCTAssertNil(state.stop(CancellationError()), "Nothing to cancel after the end")
    }

    func testCleanRunSucceeds() {
        let state = PhotoExportState()
        XCTAssertFalse(state.started(1))
        XCTAssertNil(state.write {})
        guard case .success? = state.finish() else { return XCTFail("Should succeed") }
    }
}
