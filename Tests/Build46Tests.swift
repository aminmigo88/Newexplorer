import SceneKit
import SwiftUI
import UIKit
import XCTest
import simd
@testable import Newexplorer

@MainActor final class Build46Tests: XCTestCase {
    // MARK: - Test shapes, three corners per triangle as an STL file lists them

    /// A box from `low` to `high`, 12 triangles. The triangles listed in `flipped` run the wrong way round,
    /// as some files have them.
    private static func box(_ low: SIMD3<Float>, _ high: SIMD3<Float>, flipped: Set<Int> = []) -> [Float] {
        let c: [SIMD3<Float>] = [
            [low.x, low.y, low.z], [high.x, low.y, low.z], [high.x, high.y, low.z], [low.x, high.y, low.z],
            [low.x, low.y, high.z], [high.x, low.y, high.z], [high.x, high.y, high.z], [low.x, high.y, high.z]
        ]
        let faces: [(Int, Int, Int)] = [(0, 2, 1), (0, 3, 2), (4, 5, 6), (4, 6, 7), (0, 1, 5), (0, 5, 4),
                                        (1, 2, 6), (1, 6, 5), (2, 3, 7), (2, 7, 6), (3, 0, 4), (3, 4, 7)]
        var floats: [Float] = []
        for (i, f) in faces.enumerated() {
            let order = flipped.contains(i) ? [f.0, f.2, f.1] : [f.0, f.1, f.2]
            for k in order { floats += [c[k].x, c[k].y, c[k].z] }
        }
        return floats
    }

    private static func corners(_ r: ModelOutline.Result, _ t: Int) -> (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>) {
        (r.points[Int(r.triangles[t * 3])], r.points[Int(r.triangles[t * 3 + 1])], r.points[Int(r.triangles[t * 3 + 2])])
    }

    // MARK: - 1. Shading: edge lines and outline

    func testBoxGetsALineOnEachOfItsTwelveEdgesAndNoneOnTheDiagonals() throws {
        let result = try XCTUnwrap(ModelOutline.make([.array(Self.box([0, 0, 0], [10, 10, 10]))]))
        XCTAssertEqual(result.points.count, 8, "corners shared by triangles are welded")
        XCTAssertEqual(result.triangles.count, 36)
        XCTAssertEqual(result.edges.count, 24, "12 sharp edges, two ends each; the 6 face diagonals are flat")
    }

    func testTrianglesTheWrongWayRoundAreTurnedToFaceOutward() throws {
        let result = try XCTUnwrap(ModelOutline.make([.array(Self.box([0, 0, 0], [10, 10, 10], flipped: [1, 4, 9]))]))
        let middle = SIMD3<Float>(5, 5, 5)
        for t in 0..<(result.triangles.count / 3) {
            let (a, b, c) = Self.corners(result, t)
            let normal = simd_cross(b - a, c - a)
            XCTAssertGreaterThan(simd_dot(normal, (a + b + c) / 3 - middle), 0, "triangle \(t) faces outward")
        }
        XCTAssertEqual(result.edges.count, 24, "a flipped triangle doesn't make a false edge")
    }

    func testOutlineNormalsAreUnitLengthAndPointOutward() throws {
        // Listed inside out: every triangle the wrong way round.
        let result = try XCTUnwrap(ModelOutline.make([.array(Self.box([0, 0, 0], [2, 4, 6], flipped: Set(0..<12)))]))
        let middle = SIMD3<Float>(1, 2, 3)
        XCTAssertEqual(result.normals.count, result.points.count)
        for (point, normal) in zip(result.points, result.normals) {
            XCTAssertEqual(simd_length(normal), 1, accuracy: 1e-4)
            XCTAssertGreaterThan(simd_dot(normal, point - middle), 0)
        }
    }

    func testStackedDiscAndPlateEachKeepTheirOwnEdges() throws {
        // A thin disc-like block sitting on a bigger plate, as two separate bodies in one part:
        // the small one's top edges get lines, so it stands apart from the plate seen from the top.
        let plate = Self.box([0, 0, 0], [40, 40, 2])
        let disc = Self.box([10, 10, 2], [30, 30, 3])
        let result = try XCTUnwrap(ModelOutline.make([.array(plate), .array(disc)]))
        XCTAssertEqual(result.edges.count, 48, "12 edges for each body")
        let topRing = stride(from: 0, to: result.edges.count, by: 2).filter { i in
            let a = result.points[Int(result.edges[i])], b = result.points[Int(result.edges[i + 1])]
            return a.z == 3 && b.z == 3
        }
        XCTAssertEqual(topRing.count, 4, "the small block's top outline is drawn")
    }

    func testSeamBetweenTwoListsOfTheSameFlatFaceGetsNoLine() throws {
        // One flat square split over two lists, as a part's faces can come in separate pieces.
        let left: [Float] = [0, 0, 0, 1, 0, 0, 1, 1, 0]
        let right: [Float] = [0, 0, 0, 1, 1, 0, 0, 1, 0]
        let result = try XCTUnwrap(ModelOutline.make([.array(left), .array(right)]))
        XCTAssertEqual(result.edges.count, 8, "only the four open sides of the square")
    }

    func testEmptyOrBrokenInputGivesNoLines() {
        XCTAssertNil(ModelOutline.make([]))
        XCTAssertNil(ModelOutline.make([.array([0, 0, 0, 0, 0, 0, 0, 0, 0])]), "a triangle with no area")
        XCTAssertNil(ModelOutline.make([.array([.nan, 0, 0, 1, 0, 0, 0, 1, 0])]))
    }

    func testOutlineSettingsStayInRange() {
        XCTAssertEqual(ModelOutline.sharpDegrees, 30)
        XCTAssertGreaterThan(ModelOutline.outlineWidth, 0)
        XCTAssertLessThan(ModelOutline.outlineWidth, 0.01)
        XCTAssertGreaterThan(Model3DViewController.depthShade, 0)
        XCTAssertLessThan(Model3DViewController.depthShade, 0.5)
        XCTAssertNotEqual(Model3DViewController.outlineMask & 1, 1, "taps that pick or measure skip the outline")
    }

    func testViewerHasNoCornerShadowsAndShadesByDepth() throws {
        let dir = try Files.workspace()
        defer { try? Files.fm.removeItem(at: dir) }
        let url = dir.appendingPathComponent("box.stl")
        var text = "solid box\n"
        let floats = Self.box([0, 0, 0], [10, 10, 10])
        for t in 0..<12 {
            text += "facet normal 0 0 0\nouter loop\n"
            for k in 0..<3 {
                let i = t * 9 + k * 3
                text += "vertex \(floats[i]) \(floats[i + 1]) \(floats[i + 2])\n"
            }
            text += "endloop\nendfacet\n"
        }
        text += "endsolid box\n"
        try Data(text.utf8).write(to: url)
        let viewer = Model3DViewController(content: try Model3DFile.load(url), folder: dir)
        viewer.loadViewIfNeeded()
        let view = try XCTUnwrap(viewer.view.subviews.compactMap { $0 as? SCNView }.first)
        let lens = try XCTUnwrap(view.pointOfView?.camera)
        XCTAssertEqual(lens.screenSpaceAmbientOcclusionIntensity, 0, "no patchy corner shadows")
        var lit: [SCNMaterial] = []
        view.scene?.rootNode.enumerateHierarchy { node, _ in
            if let material = node.geometry?.firstMaterial, material.lightingModel == .blinn { lit.append(material) }
        }
        XCTAssertFalse(lit.isEmpty)
        for material in lit {
            XCTAssertNotNil(material.shaderModifiers?[.surface], "depth shade")
            XCTAssertGreaterThan((material.value(forKey: "nxShadeRadius") as? NSNumber)?.floatValue ?? 0, 0)
        }
    }

    // MARK: - 2 and 3. Tabs and the two-pane layout move as one

    func testTabsSitSideBySideWithTheActiveOneOnScreen() {
        let size = CGSize(width: 400, height: 800)
        XCTAssertEqual(ExplorerView.paneFrame(index: 2, active: 2, tabMode: true, size: size), CGRect(x: 0, y: 0, width: 400, height: 800))
        XCTAssertEqual(ExplorerView.paneFrame(index: 1, active: 2, tabMode: true, size: size).minX, -440)
        XCTAssertEqual(ExplorerView.paneFrame(index: 3, active: 2, tabMode: true, size: size).minX, 440)
    }

    func testTwoPanesShareTheScreenOneAboveTheOtherWhenTall() {
        let size = CGSize(width: 400, height: 808)
        XCTAssertEqual(ExplorerView.paneFrame(index: 0, active: 0, tabMode: false, size: size), CGRect(x: 0, y: 0, width: 400, height: 400))
        XCTAssertEqual(ExplorerView.paneFrame(index: 1, active: 0, tabMode: false, size: size), CGRect(x: 0, y: 408, width: 400, height: 400))
        XCTAssertGreaterThanOrEqual(ExplorerView.paneFrame(index: 2, active: 0, tabMode: false, size: size).minX, 400,
                                    "extra tabs wait off to the right")
    }

    func testTwoPanesSitSideBySideWhenWide() {
        let size = CGSize(width: 1008, height: 700)
        XCTAssertEqual(ExplorerView.paneFrame(index: 0, active: 0, tabMode: false, size: size), CGRect(x: 0, y: 0, width: 500, height: 700))
        XCTAssertEqual(ExplorerView.paneFrame(index: 1, active: 0, tabMode: false, size: size), CGRect(x: 508, y: 0, width: 500, height: 700))
    }

    func testSwitchingKeepsThePanesInOneLayoutSoTheyMove() {
        // Pane A is on screen in both layouts, so switching moves and resizes it rather than swapping views.
        let size = CGSize(width: 400, height: 808)
        let asTab = ExplorerView.paneFrame(index: 0, active: 0, tabMode: true, size: size)
        let asPane = ExplorerView.paneFrame(index: 0, active: 0, tabMode: false, size: size)
        XCTAssertEqual(asTab.origin, asPane.origin)
        XCTAssertNotEqual(asTab.size, asPane.size)
    }

    // MARK: - 4. Globe and tool bar

    func testGlobeIsHalfAgainAsBigAndInFromTheEdge() {
        XCTAssertEqual(Model3DViewController.globeSize, 108, "1.5 times the old 72 points")
        XCTAssertGreaterThanOrEqual(Model3DViewController.globeInset, 12)
        XCTAssertGreaterThanOrEqual(CADInspector.aboveToolbar, (Model3DViewController.globeSize - 44) / 2,
                                    "panels above the tool bar clear the globe")
    }
}
