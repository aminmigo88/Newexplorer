import SceneKit
import UIKit
import XCTest
import simd
@testable import Newexplorer

final class Build44Tests: XCTestCase {
    // MARK: - Measure modes

    // A closed cylinder (radius 5 mm, 10 mm tall), as an STL file lists it: three new points per triangle.
    private static func cylinder(radius: Float = 5, height: Float = 10, segments: Int = 48) -> MeshMeasure.Mesh {
        var points: [SIMD3<Float>] = []
        var triangles: [SIMD3<Int32>] = []
        func add(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>) {
            let base = Int32(points.count)
            points += [a, b, c]
            triangles.append(SIMD3(base, base + 1, base + 2))
        }
        for i in 0..<segments {
            let a0 = Float(i) / Float(segments) * 2 * .pi, a1 = Float(i + 1) / Float(segments) * 2 * .pi
            let p0 = SIMD3<Float>(radius * cos(a0), radius * sin(a0), 0), p1 = SIMD3<Float>(radius * cos(a1), radius * sin(a1), 0)
            let q0 = p0 + [0, 0, height], q1 = p1 + [0, 0, height]
            add(p0, p1, q1); add(p0, q1, q0)
            add([0, 0, 0], p1, p0)
            add([0, 0, height], q0, q1)
        }
        return MeshMeasure.Mesh(positions: points, triangles: triangles)
    }

    // Tapping the wall of a round hole or boss gives its diameter; the welded STL points are shared.
    func testCircleModeFindsCylinderDiameter() throws {
        let mesh = Self.cylinder()
        let wall = try XCTUnwrap(mesh.triangle(nearest: [5, 0, 5]))
        let circle = try XCTUnwrap(mesh.circle(around: wall))
        XCTAssertEqual(circle.diameter, 10, accuracy: 0.1)
        XCTAssertEqual(abs(circle.axis.z), 1, accuracy: 0.001)
        XCTAssertEqual(circle.center.x, 0, accuracy: 0.05)
        XCTAssertEqual(circle.center.y, 0, accuracy: 0.05)
        XCTAssertEqual(circle.center.z, 5, accuracy: 0.05)
        XCTAssertTrue(MeshMeasure.circleText(circle).hasPrefix("Diameter 10.0"))
    }

    // A flat face isn't round, so circle mode says so instead of making up a diameter.
    func testCircleModeRejectsFlatFace() throws {
        let mesh = Self.cylinder()
        let cap = try XCTUnwrap(mesh.triangle(nearest: [1, 0.2, 10]))
        XCTAssertNil(mesh.circle(around: cap))
    }

    func testFaceModeGivesGapForParallelFacesAndAngleOtherwise() {
        let bottom = MeasuredFace(point: [3, 3, 0], normal: [0, 0, -1])
        let top = MeasuredFace(point: [1, 2, 7.5], normal: [0, 0, 1])
        XCTAssertEqual(MeshMeasure.faceText(bottom, top), "Gap between faces 7.500 mm\nParallel faces")
        let side = MeasuredFace(point: [5, 0, 2], normal: [1, 0, 0])
        XCTAssertTrue(MeshMeasure.faceText(top, side).hasPrefix("Angle between faces 90.0°"))
    }

    func testPointAndCentreDistanceTextsShowAxisDeltas() {
        XCTAssertEqual(MeshMeasure.pointText([0, 0, 0], [3, -4, 0]), "Distance 5.000 mm\nΔX 3.00 · ΔY 4.00 · ΔZ 0.00 mm")
        let a = MeasuredCircle(center: [0, 0, 0], axis: [0, 0, 1], radius: 2)
        let b = MeasuredCircle(center: [10, 0, 0], axis: [0, 0, 1], radius: 1.5)
        XCTAssertEqual(MeshMeasure.twoCirclesText(a, b), "Centre distance 10.000 mm · Ø 4.00 / 3.00\nΔX 10.00 · ΔY 0.00 · ΔZ 0.00 mm")
        XCTAssertEqual(MeasureMode.allCases.map(\.title), ["Point", "Face", "Circle", "Edge"])
    }

    // The tapped part's own triangles are read in model millimetres, with the part's move applied.
    func testRawGeometryIsReadInRootSpace() throws {
        let vertices: [SCNVector3] = [SCNVector3(0, 0, 0), SCNVector3(1, 0, 0), SCNVector3(0, 1, 0)]
        let geometry = SCNGeometry(sources: [SCNGeometrySource(vertices: vertices)],
                                   elements: [SCNGeometryElement(indices: [UInt16(0), 1, 2], primitiveType: .triangles)])
        let root = SCNNode()
        let part = SCNNode(geometry: geometry)
        part.simdPosition = [10, 0, 0]
        root.addChildNode(part)
        let raw = try XCTUnwrap(MeshMeasure.raw(of: part, in: root))
        XCTAssertEqual(raw.triangles, [SIMD3<Int32>(0, 1, 2)])
        XCTAssertEqual(raw.positions[1], SIMD3<Float>(11, 0, 0))
    }

    // MARK: - XYZ globe

    func testGlobeAxisDirectionsAndCameraPlacement() throws {
        XCTAssertEqual(AxisGlobeView.direction(named: "-Z"), SIMD3<Float>(0, 0, -1))
        XCTAssertEqual(AxisGlobeView.direction(named: "+X"), SIMD3<Float>(1, 0, 0))
        XCTAssertNil(AxisGlobeView.direction(named: "W"))
        let side = AxisGlobeView.placement(direction: [2, 0, 0], distance: 4)
        XCTAssertEqual(side.position, SIMD3<Float>(4, 0, 0))
        XCTAssertEqual(side.up, SIMD3<Float>(0, 1, 0))
        // Looking straight down, the screen's up can't be +Y.
        let down = AxisGlobeView.placement(direction: [0, 1, 0], distance: 4)
        XCTAssertEqual(down.position, SIMD3<Float>(0, 4, 0))
        XCTAssertEqual(down.up, SIMD3<Float>(0, 0, -1))
    }

    // The 3D viewer shows the globe and the bottom tool bar, and tapping an axis turns the view.
    @MainActor func testModelViewerHasGlobeAndInspectBar() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let stl = dir.appendingPathComponent("tri.stl")
        try Data("""
        solid t
        facet normal 0 0 1
        outer loop
        vertex 0 0 0
        vertex 10 0 0
        vertex 0 10 0
        endloop
        endfacet
        endsolid t
        """.utf8).write(to: stl)
        let viewer = Model3DViewController(content: try Model3DFile.load(stl), folder: dir)
        viewer.loadViewIfNeeded()
        let globe = try XCTUnwrap(viewer.globe)
        XCTAssertTrue(globe.isDescendant(of: viewer.view))
        let toolbar = try XCTUnwrap(viewer.inspection?.toolbar)
        XCTAssertEqual(toolbar.accessibilityIdentifier, "cad-inspect")
        func find(_ id: String, in view: UIView) -> UIView? {
            if view.accessibilityIdentifier == id { return view }
            for sub in view.subviews { if let hit = find(id, in: sub) { return hit } }
            return nil
        }
        XCTAssertNotNil(find("cad-measure", in: toolbar))
        XCTAssertNotNil(find("cad-views", in: toolbar))
        viewer.look(fromWorldDirection: [0, 0, 1])
    }

    // MARK: - Pull down to close

    func testPullDownStartsOnlyDownwardsAndAtTheTop() {
        let down = CGPoint(x: 20, y: 600), sideways = CGPoint(x: 600, y: 100), up = CGPoint(x: 0, y: -600)
        // A video closes from anywhere.
        XCTAssertTrue(PageController.beginsPull(kind: .still, velocity: down, scrollAtTop: nil, startY: 500, topBand: 200))
        XCTAssertFalse(PageController.beginsPull(kind: .still, velocity: sideways, scrollAtTop: nil, startY: 500, topBand: 200))
        XCTAssertFalse(PageController.beginsPull(kind: .still, velocity: up, scrollAtTop: nil, startY: 500, topBand: 200))
        // Text scrolls first; only a pull at the top closes.
        XCTAssertFalse(PageController.beginsPull(kind: .scrolling, velocity: down, scrollAtTop: false, startY: 50, topBand: 200))
        XCTAssertTrue(PageController.beginsPull(kind: .scrolling, velocity: down, scrollAtTop: true, startY: 500, topBand: 200))
        // A Quick Look document whose scrolling can't be read closes when pulled from near the top.
        XCTAssertTrue(PageController.beginsPull(kind: .document, velocity: down, scrollAtTop: nil, startY: 150, topBand: 200))
        XCTAssertFalse(PageController.beginsPull(kind: .document, velocity: down, scrollAtTop: nil, startY: 500, topBand: 200))
        // 3D models, drawings and photos don't use this pull (photos have their own).
        XCTAssertFalse(PageController.beginsPull(kind: .none, velocity: down, scrollAtTop: true, startY: 50, topBand: 200))
    }

    // MARK: - iOS 18

    func testAppNeedsIOS18ForTheZoomTransition() {
        let minimum = Bundle(for: PageController.self).object(forInfoDictionaryKey: "MinimumOSVersion") as? String
        XCTAssertEqual(minimum, "18.0")
    }
}
