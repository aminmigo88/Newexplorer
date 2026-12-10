import SwiftUI
import UIKit
import XCTest
@testable import Newexplorer

final class Build43Tests: XCTestCase {
    // MARK: - PC upload cancel

    // A cancel from the PC ends the upload with 409, so the dashboard shows "cancelled", not an error.
    func testCancelledPCUploadIsReportedAsCancelNotAsBrokenStream() {
        XCTAssertEqual(USBUploadOutcome.failure(cancelled: true, written: false, synced: true)?.status, 409)
        XCTAssertEqual(USBUploadOutcome.failure(cancelled: true, written: true, synced: true)?.body, "Upload cancelled.")
        XCTAssertEqual(USBUploadOutcome.failure(cancelled: false, written: false, synced: true)?.status, 400)
        XCTAssertEqual(USBUploadOutcome.failure(cancelled: false, written: true, synced: false)?.status, 400)
        XCTAssertNil(USBUploadOutcome.failure(cancelled: false, written: true, synced: true))
    }

    // MARK: - Viewer gestures

    // A short back swipe springs back (drag nil) instead of closing; a long one closes.
    @MainActor func testShortBackSwipeSpringsBackAndLongOneCloses() {
        var closed = 0
        var drags: [CGSize?] = []
        let pagerView = PagerView(count: 1, index: .constant(0),
                                  page: { PageController(index: $0, cancelWhenHidden: false) { .failure("") } },
                                  close: { closed += 1 }, drag: { drags.append($0) })
        let coordinator = pagerView.makeCoordinator()
        coordinator.finishBackSwipe(distance: 40, speed: 100, width: 402)
        XCTAssertEqual(closed, 0)
        XCTAssertEqual(drags.count, 1)
        XCTAssertTrue(drags.allSatisfy { $0 == nil })
        coordinator.finishBackSwipe(distance: 200, speed: 0, width: 402)
        XCTAssertEqual(closed, 1)
        XCTAssertEqual(drags.count, 1, "Closing doesn't spring back first")
    }

    // A photo closes the viewer only when pulled down far enough; a tap no longer closes it.
    @MainActor func testPhotoPullDownClosesAndTapsDontClose() throws {
        XCTAssertTrue(ZoomImageController.beginsPullDown(velocity: CGPoint(x: 10, y: 300), zoomedIn: false))
        XCTAssertFalse(ZoomImageController.beginsPullDown(velocity: CGPoint(x: 10, y: 300), zoomedIn: true))
        XCTAssertFalse(ZoomImageController.beginsPullDown(velocity: CGPoint(x: 300, y: 200), zoomedIn: false))
        XCTAssertFalse(ZoomImageController.beginsPullDown(velocity: CGPoint(x: 0, y: -300), zoomedIn: false))

        XCTAssertTrue(ZoomImageController.closesOnPullDown(distance: 150, speed: 0, height: 874))
        XCTAssertFalse(ZoomImageController.closesOnPullDown(distance: 100, speed: 0, height: 874))
        XCTAssertTrue(ZoomImageController.closesOnPullDown(distance: 50, speed: 900, height: 874))
        XCTAssertFalse(ZoomImageController.closesOnPullDown(distance: 30, speed: 900, height: 874))
        XCTAssertFalse(ZoomImageController.closesOnPullDown(distance: -200, speed: -900, height: 874))
        XCTAssertFalse(ZoomImageController.closesOnPullDown(distance: 200, speed: 0, height: 0))

        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 20)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        }
        let controller = ZoomImageController(image: image)
        var closed = 0
        controller.close = { closed += 1 }
        controller.loadViewIfNeeded()
        let scroll = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UIScrollView }.first)
        let recognizers = scroll.gestureRecognizers ?? []
        let taps = recognizers.compactMap { $0 as? UITapGestureRecognizer }
        XCTAssertEqual(taps.map(\.numberOfTapsRequired).sorted(), [1, 2])
        let pull = try XCTUnwrap(recognizers.first { $0.delegate === controller && $0 is UIPanGestureRecognizer })

        // The pager's page swipe waits for the pull-down; the photo's own scrolling doesn't.
        let pager = UIScrollView()
        XCTAssertTrue(controller.gestureRecognizer(pull, shouldBeRequiredToFailBy: pager.panGestureRecognizer))
        XCTAssertFalse(controller.gestureRecognizer(pull, shouldBeRequiredToFailBy: scroll.panGestureRecognizer))
        XCTAssertEqual(closed, 0)
    }

    // MARK: - Viewer Send uses the copy it already loaded

    // Send from an archive copies the file the viewer unpacked, and that file stays until the copy is done.
    @MainActor func testViewerSendCopiesTheLoadedFileAndCleanupWaitsForTheQueue() async throws {
        let base = try Files.workspace()
        defer { try? Files.fm.removeItem(at: base) }
        let note = base.appendingPathComponent("note.txt")
        try Data("hello build 43".utf8).write(to: note)
        let zip = try Files.zip([note], named: "pack", in: base)
        let ref = ArchiveRef(url: zip, parent: .local(base))
        let item = try XCTUnwrap(try ref.items().first { !$0.isFolder })
        let entry = Entry(id: item.rawPath, name: (item.path as NSString).lastPathComponent, isFolder: false, bytes: item.size, date: nil)
        let model = ViewerModel(ViewerRequest(items: [entry], start: 0, source: .archive(ref, ""), outcome: ViewerOutcome()))

        let loaded = try await model.file(for: entry)
        let source = model.sendSource(for: entry)
        guard case let .folder(_, folder) = source.from else { return XCTFail("Expected the unpacked copy, got \(source.from)") }
        XCTAssertEqual(folder.standardizedFileURL, loaded.deletingLastPathComponent().standardizedFileURL)
        XCTAssertEqual(source.entry.name, "note.txt")

        let target = base.appendingPathComponent("Target")
        try Files.fm.createDirectory(at: target, withIntermediateDirectories: false)
        let center = TransferCenter()
        let done = expectation(description: "sent")
        var report: TransferCenter.Report?
        center.start([source.entry], from: source.from, to: .local(target), move: false) { report = $0; done.fulfill() }
        // The viewer closes while the copy is still queued or running.
        model.cleanup(deferringRemovalTo: center)
        await fulfillment(of: [done], timeout: 20)
        XCTAssertEqual(report?.done, 1)
        XCTAssertNil(report?.failure)
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("note.txt")), Data("hello build 43".utf8))

        // Then the viewer's temporary files go.
        let deadline = Date().addingTimeInterval(10)
        while Files.fm.fileExists(atPath: loaded.path) && Date() < deadline { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertFalse(Files.fm.fileExists(atPath: loaded.path))
    }

    // MARK: - Undo delete

    // Rows of a delete that can still be undone are hidden in that folder only, and come back on Undo.
    @MainActor func testPendingDeleteHidesRowsOnlyInItsFolderUntilUndone() {
        let pane = Pane(label: "Build43UndoTest")
        defer { UserDefaults.standard.removeObject(forKey: "savedFolder.Build43UndoTest.spot") }
        let a = Entry(id: "a.txt", name: "a.txt", isFolder: false, bytes: 1, date: nil)
        let b = Entry(id: "b.txt", name: "b.txt", isFolder: false, bytes: 1, date: nil)
        pane.rows = [a, b]
        pane.setSelecting(true)
        pane.marked = ["a.txt", "b.txt"]

        pane.hidePending(["a.txt"], at: pane.location)
        XCTAssertEqual(pane.listed.map(\.id), ["b.txt"])
        XCTAssertEqual(pane.marked, ["b.txt"], "A row being deleted is no longer ticked")
        XCTAssertEqual(pane.deleteTargets(forContextRow: nil).map(\.id), ["b.txt"])

        // The same name in another folder isn't hidden.
        pane.hidePending(["b.txt"], at: .photos(nil))
        XCTAssertEqual(pane.listed.map(\.id), ["b.txt"])

        pane.showPending(["a.txt"], at: pane.location)
        XCTAssertEqual(pane.listed.map(\.id), ["a.txt", "b.txt"])
        XCTAssertNil(pane.pendingRemoval[pane.location.navigationKey])
    }

    @MainActor func testUndoOfferWaitsAFewSeconds() {
        XCTAssertEqual(UndoOffer.seconds, 5)
        var undone = 0
        let offer = UndoOffer(text: "Renamed to “b.txt”", undo: { undone += 1 })
        XCTAssertEqual(offer.symbol, "arrow.uturn.backward")
        XCTAssertNotEqual(offer.id, UndoOffer(text: "x", undo: {}).id)
        XCTAssertEqual(undone, 0)
    }

    // MARK: - Grid view, recent files, drag between panes

    @MainActor func testGridViewIsRememberedForEachPane() throws {
        let suite = "Build43Grid.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let layouts = PaneLayouts(defaults: defaults)
        XCTAssertFalse(layouts.isGrid("A"))
        layouts.setGrid(true, for: "A")
        XCTAssertTrue(layouts.isGrid("A"))
        XCTAssertFalse(layouts.isGrid("B"))
        XCTAssertTrue(PaneLayouts(defaults: defaults).isGrid("A"), "Kept after the app restarts")
        layouts.setGrid(false, for: "A")
        XCTAssertFalse(PaneLayouts(defaults: defaults).isGrid("A"))
    }

    @MainActor func testRecentFilesKeepTheNewestFifteenWithoutRepeats() throws {
        let suite = "Build43Recent.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recents = RecentFiles(defaults: defaults)
        let folder = FavoriteLocation(title: "App files", spot: PaneSpot(kind: .appFiles, path: []), bookmark: nil)
        for index in 0..<20 { recents.record(RecentFile(name: "file\(index).txt", folder: folder)) }
        XCTAssertEqual(recents.items.count, RecentFiles.limit)
        XCTAssertEqual(recents.items.first?.name, "file19.txt")
        recents.record(RecentFile(name: "file10.txt", folder: folder))
        XCTAssertEqual(recents.items.count, RecentFiles.limit)
        XCTAssertEqual(recents.items.first?.name, "file10.txt")
        XCTAssertEqual(recents.items.filter { $0.name == "file10.txt" }.count, 1)
        XCTAssertEqual(RecentFiles(defaults: defaults).items.map(\.name), recents.items.map(\.name))
        recents.clear()
        XCTAssertTrue(RecentFiles(defaults: defaults).items.isEmpty)
    }

    @MainActor func testPaneDragTokenFindsOnlyTheLatestDrag() {
        let pane = Pane(label: "Build43DragTest")
        defer { UserDefaults.standard.removeObject(forKey: "savedFolder.Build43DragTest.spot") }
        let a = Entry(id: "a.txt", name: "a.txt", isFolder: false, bytes: 1, date: nil)
        let first = PaneDrag.begin(PaneDrag.Payload(items: [a], source: pane, folder: nil, origin: .appFiles))
        XCTAssertTrue(first.hasPrefix(PaneDrag.prefix))
        XCTAssertEqual(PaneDrag.payload(for: first)?.items.map(\.id), ["a.txt"])
        XCTAssertTrue(PaneDrag.payload(for: first)?.source === pane)
        let second = PaneDrag.begin(PaneDrag.Payload(items: [], source: pane, folder: nil, origin: .appFiles))
        XCTAssertNil(PaneDrag.payload(for: first))
        XCTAssertNotNil(PaneDrag.payload(for: second))
        XCTAssertNil(PaneDrag.payload(for: "plain text from another app"))
    }

    // MARK: - Look

    // Thumbnails are larger, and a grid picture isn't the list picture stretched.
    func testThumbnailSizesAndCacheKeys() {
        XCTAssertEqual(Thumbnail.rowSide, 44)
        XCTAssertGreaterThan(Thumbnail.gridSide, Thumbnail.rowSide)
        XCTAssertNotEqual(Thumbnail.cacheKey("a", side: Thumbnail.rowSide), Thumbnail.cacheKey("a", side: Thumbnail.gridSide))
        XCTAssertEqual(Thumbnail.cacheKey("a", side: 44), Thumbnail.cacheKey("a", side: 44))
    }
}
