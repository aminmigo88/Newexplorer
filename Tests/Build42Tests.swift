import SwiftUI
import UIKit
import XCTest
@testable import Newexplorer

final class Build42Tests: XCTestCase {
    // MARK: - Transfer queue: every job reports exactly once

    // When iOS stops the background work, queued copies report at once (in queue order) and never start,
    // the running copy reports after it stops, and temporary-source cleanup waits until the queue is empty.
    @MainActor func testSystemStopReportsEachQueuedCopyOnceThenRunsIdleCleanup() async throws {
        let base = try Files.workspace()
        defer { try? Files.fm.removeItem(at: base) }
        let target = base.appendingPathComponent("Target")
        try Files.fm.createDirectory(at: target, withIntermediateDirectories: false)
        let center = TransferCenter()
        var reports: [(name: String, report: TransferCenter.Report)] = []
        var reported: [String: XCTestExpectation] = [:]
        for name in ["a.txt", "b.txt", "c.txt"] {
            try Data(name.utf8).write(to: base.appendingPathComponent(name))
            let done = expectation(description: name + " reported")
            reported[name] = done
            center.start([Entry(id: name, name: name, isFolder: false, bytes: Int64(name.utf8.count), date: nil)],
                         from: .local(base), to: .local(target), move: false) { report in
                reports.append((name, report))
                done.fulfill()
            }
        }
        var idleRuns = 0
        center.whenIdle { idleRuns += 1 }
        XCTAssertEqual(idleRuns, 0, "Cleanup waits while a copy is running or queued")
        XCTAssertEqual(center.waiting.count, 2)

        center.cancel(origin: .system)
        XCTAssertTrue(center.waiting.isEmpty)
        XCTAssertEqual(reports.map { $0.name }, ["b.txt", "c.txt"], "Queued copies report at once, in queue order")
        XCTAssertEqual(idleRuns, 0)

        let order = ["b.txt", "c.txt", "a.txt"].compactMap { reported[$0] }
        XCTAssertEqual(order.count, 3)
        await fulfillment(of: order, timeout: 20, enforceOrder: true)
        XCTAssertEqual(reports.map { $0.name }, ["b.txt", "c.txt", "a.txt"])
        for (name, report) in reports {
            XCTAssertTrue(report.cancelled, name)
            XCTAssertFalse(report.stopped, name)
            XCTAssertEqual(report.done, 0, name)
            XCTAssertNil(report.failure, name)
        }
        XCTAssertEqual(idleRuns, 1, "Cleanup runs once, after the queue has drained")
        XCTAssertFalse(center.running)
        XCTAssertEqual(try Files.fm.contentsOfDirectory(atPath: target.path), [])
    }

    // MARK: - Viewer: swipe in from the left edge to go back

    @MainActor func testViewerLeftEdgeSwipeGoesBackAndLeavesPagingToOtherSwipes() throws {
        var closed = 0
        let pagerView = PagerView(count: 3, index: .constant(1),
                                  page: { PageController(index: $0, cancelWhenHidden: false) { .failure("") } },
                                  close: { closed += 1 })
        let coordinator = pagerView.makeCoordinator()
        let pager = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal)
        pager.setViewControllers([coordinator.make(1, in: pager)], direction: .forward, animated: false)
        coordinator.addBackSwipe(to: pager)

        let swipes = (pager.view.gestureRecognizers ?? []).compactMap { $0 as? UIScreenEdgePanGestureRecognizer }
        XCTAssertEqual(swipes.count, 1)
        let swipe = try XCTUnwrap(swipes.first)
        XCTAssertEqual(swipe.edges, .left)
        XCTAssertTrue(swipe.delegate === coordinator)

        // The pager's own page swipe and the gestures of a page wait for the edge swipe; gestures elsewhere don't.
        let scroll = try XCTUnwrap(pager.view.subviews.compactMap { $0 as? UIScrollView }.first)
        XCTAssertTrue(coordinator.gestureRecognizer(swipe, shouldBeRequiredToFailBy: scroll.panGestureRecognizer))
        let content = UIView()
        scroll.addSubview(content)
        let contentPan = UIPanGestureRecognizer(target: nil, action: nil)
        content.addGestureRecognizer(contentPan)
        XCTAssertTrue(coordinator.gestureRecognizer(swipe, shouldBeRequiredToFailBy: contentPan))
        let outsidePan = UIPanGestureRecognizer(target: nil, action: nil)
        UIView().addGestureRecognizer(outsidePan)
        XCTAssertFalse(coordinator.gestureRecognizer(swipe, shouldBeRequiredToFailBy: outsidePan))
        XCTAssertFalse(coordinator.gestureRecognizer(scroll.panGestureRecognizer, shouldBeRequiredToFailBy: swipe))

        // Short, slow or backwards drags keep the file open; a long drag or a quick flick goes back, once each.
        coordinator.finishBackSwipe(distance: 20, speed: 900, width: 402)
        coordinator.finishBackSwipe(distance: 80, speed: 100, width: 402)
        coordinator.finishBackSwipe(distance: -200, speed: -900, width: 402)
        XCTAssertEqual(closed, 0)
        coordinator.finishBackSwipe(distance: 130, speed: 0, width: 402)
        XCTAssertEqual(closed, 1)
        coordinator.finishBackSwipe(distance: 40, speed: 700, width: 402)
        XCTAssertEqual(closed, 2)
        // On a narrow screen a third of the width is enough.
        XCTAssertTrue(PagerView.Coordinator.closesOnBackSwipe(distance: 110, speed: 0, width: 320))
        XCTAssertFalse(PagerView.Coordinator.closesOnBackSwipe(distance: 100, speed: 0, width: 320))
        XCTAssertFalse(PagerView.Coordinator.closesOnBackSwipe(distance: 200, speed: 0, width: 0))
    }
}
