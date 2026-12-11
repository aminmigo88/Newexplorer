import SceneKit
import UIKit
import XCTest
import simd
@testable import Newexplorer

@MainActor final class Build47Tests: XCTestCase {
    // MARK: - Test shapes, listed as an STL file lists them: three new points per triangle

    private struct Soup {
        var points: [SIMD3<Float>] = []
        var triangles: [SIMD3<Int32>] = []
        mutating func add(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>) {
            let base = Int32(points.count)
            points += [a, b, c]
            triangles.append(SIMD3(base, base + 1, base + 2))
        }
        mutating func quad(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, _ d: SIMD3<Float>) {
            add(a, b, c)
            add(a, c, d)
        }
        mutating func box(_ l: SIMD3<Float>, _ h: SIMD3<Float>) {
            let c: [SIMD3<Float>] = [[l.x, l.y, l.z], [h.x, l.y, l.z], [h.x, h.y, l.z], [l.x, h.y, l.z],
                                     [l.x, l.y, h.z], [h.x, l.y, h.z], [h.x, h.y, h.z], [l.x, h.y, h.z]]
            for f in [(0, 2, 1), (0, 3, 2), (4, 5, 6), (4, 6, 7), (0, 1, 5), (0, 5, 4),
                      (1, 2, 6), (1, 6, 5), (2, 3, 7), (2, 7, 6), (3, 0, 4), (3, 4, 7)] {
                add(c[f.0], c[f.1], c[f.2])
            }
        }
        var mesh: MeshMeasure.Mesh { MeshMeasure.Mesh(positions: points, triangles: triangles) }
    }

    /// A 40 × 40 × 2 mm plate with a disc on top: radius 8 mm, 2 mm high, centred at x 20, y 20,
    /// with 30 sides as OpenSCAD makes it. The disc's flat top is a fan of triangles.
    private static func discOnPlate() -> MeshMeasure.Mesh {
        var soup = Soup()
        soup.box([0, 0, 0], [40, 40, 2])
        let sides = 30
        func rim(_ i: Int, _ z: Float) -> SIMD3<Float> {
            let a = Float(i) / Float(sides) * 2 * .pi
            return [20 + 8 * cos(a), 20 + 8 * sin(a), z]
        }
        for i in 0..<sides {
            soup.quad(rim(i, 2), rim(i + 1, 2), rim(i + 1, 4), rim(i, 4))
            soup.add([20, 20, 4], rim(i, 4), rim(i + 1, 4))
        }
        return soup.mesh
    }

    // MARK: - 1. Globe drag turns freely

    func testGlobeDragKeepsTurningOverTheTop() {
        var position = SIMD3<Float>(0, 0, 10)
        var orientation = simd_quatf(angle: 0, axis: [0, 1, 0])
        // Ten drags upward of π/10 each: the camera goes over the top and down the far side, with no stop.
        for _ in 0..<10 {
            let moved = AxisGlobeView.trackball(position: position, orientation: orientation, target: .zero, yaw: 0, pitch: .pi / 10)
            position = moved.position
            orientation = moved.orientation
        }
        XCTAssertEqual(position.x, 0, accuracy: 1e-3)
        XCTAssertEqual(position.y, 0, accuracy: 1e-3)
        XCTAssertEqual(position.z, -10, accuracy: 1e-3)
        let forward = orientation.act(SIMD3<Float>(0, 0, -1))
        XCTAssertEqual(simd_dot(forward, simd_normalize(-position)), 1, accuracy: 1e-3, "still looks at the model")
    }

    func testGlobeDragGoesUpFirstAndSidewaysAroundTheCamerasUp() {
        let start = simd_quatf(angle: 0, axis: [0, 1, 0])
        let up = AxisGlobeView.trackball(position: [0, 0, 10], orientation: start, target: .zero, yaw: 0, pitch: .pi / 2)
        XCTAssertEqual(up.position.y, 10, accuracy: 1e-3)
        let side = AxisGlobeView.trackball(position: [0, 0, 10], orientation: start, target: .zero, yaw: .pi / 2, pitch: 0)
        XCTAssertEqual(side.position.x, -10, accuracy: 1e-3, "the same way as the old drag")
        XCTAssertEqual(simd_length(side.position), 10, accuracy: 1e-3)
    }

    // MARK: - 2. Thinner lines

    func testOutlineIsHalfAsThickAndEdgesLighter() {
        XCTAssertEqual(ModelOutline.outlineWidth, 0.0006, accuracy: 1e-7)
        XCTAssertGreaterThan(Model3DViewController.edgeGrey, 0.3)
        XCTAssertLessThan(Model3DViewController.edgeGrey, 0.6)
    }

    // MARK: - 3. Nothing cut off

    func testTypeBadgeSitsInsideThePicturesRoundedCorner() {
        for side in [CGFloat(40), 64, 86, 120] {
            let radius = (side * 0.22).rounded()
            let inset = PreviewTypeBadge.inset(side: side)
            // The badge's own corner (radius 4) is its outermost point along the diagonal.
            let reach = inset + 4 * (1 - 1 / CGFloat(2).squareRoot())
            let fromCornerCentre = (radius - reach) * CGFloat(2).squareRoot()
            XCTAssertLessThanOrEqual(fromCornerCentre, radius * 0.95, "side \(side)")
            XCTAssertLessThan(inset, side / 4)
        }
    }

    func testPanelsClearTheGlobeLinedUpWithTheToolbarBottom() {
        // The globe's bottom lines up with the tool bar's (44 points high), so it reaches this far above it.
        XCTAssertGreaterThanOrEqual(CADInspector.aboveToolbar, Model3DViewController.globeSize - 44 + 8)
    }

    // MARK: - 4. Circle and Edge on round edges

    func testCircleFromTheFlatTopBesideTheRim() throws {
        let mesh = Self.discOnPlate()
        let tap = SIMD3<Float>(27.6, 20, 4)
        let start = try XCTUnwrap(mesh.tappedTriangle(rawIndex: nil, at: tap))
        XCTAssertNil(mesh.circle(around: start), "the flat top on its own isn't round")
        let circle = try XCTUnwrap(mesh.circle(near: tap, from: start, reach: 1))
        XCTAssertEqual(circle.diameter, 16, accuracy: 0.05)
        XCTAssertEqual(circle.center.x, 20, accuracy: 0.01)
        XCTAssertEqual(circle.center.y, 20, accuracy: 0.01)
        XCTAssertEqual(circle.center.z, 4, accuracy: 0.01)
    }

    func testCircleOnTheWallStillWorks() throws {
        let mesh = Self.discOnPlate()
        let tap = SIMD3<Float>(20 + 8 * cos(0.05), 20 + 8 * sin(0.05), 3)
        let start = try XCTUnwrap(mesh.tappedTriangle(rawIndex: nil, at: tap))
        let circle = try XCTUnwrap(mesh.circle(near: tap, from: start, reach: 1))
        XCTAssertEqual(circle.diameter, 16, accuracy: 0.1)
    }

    func testEdgeModePicksTheWholeRimWithItsDiameter() throws {
        let mesh = Self.discOnPlate()
        let tap = SIMD3<Float>(27.8, 20.2, 4)
        let start = try XCTUnwrap(mesh.tappedTriangle(rawIndex: nil, at: tap))
        guard case let .round(rim)? = mesh.pickEdge(near: tap, from: start, reach: 1) else {
            return XCTFail("the rim is a round edge")
        }
        XCTAssertTrue(rim.closed)
        XCTAssertEqual(rim.points.count, 30)
        XCTAssertEqual(rim.circle.diameter, 16, accuracy: 0.05)
        XCTAssertTrue(MeshMeasure.roundEdgeText(rim).hasPrefix("Diameter 16.0"))
    }

    func testEdgeModeStillPicksAStraightEdgeEndToEnd() throws {
        let mesh = Self.discOnPlate()
        let tap = SIMD3<Float>(10, 0.3, 2)
        let start = try XCTUnwrap(mesh.tappedTriangle(rawIndex: nil, at: tap))
        guard case let .straight(edge)? = mesh.pickEdge(near: tap, from: start, reach: 1) else {
            return XCTFail("the plate's front edge is straight")
        }
        XCTAssertEqual(simd_distance(edge.start, edge.end), 40, accuracy: 0.01)
        XCTAssertEqual(edge.start.y, 0, accuracy: 0.01)
        XCTAssertEqual(edge.start.z, 2, accuracy: 0.01)
    }

    func testEdgeSnapsFromAFingertipAway() throws {
        // A flat sheet of small triangles, 20 × 20 mm in 0.5 mm squares: its open sides are its edges.
        var soup = Soup()
        let step: Float = 0.5
        for i in 0..<40 {
            for j in 0..<40 {
                let x = Float(i) * step, y = Float(j) * step
                soup.quad([x, y, 0], [x + step, y, 0], [x + step, y + step, 0], [x, y + step, 0])
            }
        }
        let mesh = soup.mesh
        let tap = SIMD3<Float>(10.1, 3.1, 0)
        let start = try XCTUnwrap(mesh.tappedTriangle(rawIndex: nil, at: tap))
        XCTAssertNil(mesh.pickEdge(near: tap, from: start, reach: 0.5), "3 mm is too far with a small reach")
        guard case let .straight(edge)? = mesh.pickEdge(near: tap, from: start, reach: 4) else {
            return XCTFail("snaps to the edge 3 mm away")
        }
        XCTAssertEqual(edge.start.y, 0, accuracy: 0.01)
        XCTAssertEqual(edge.end.y, 0, accuracy: 0.01)
        XCTAssertEqual(simd_distance(edge.start, edge.end), 20, accuracy: 0.01)
        XCTAssertGreaterThan(CADInspector.snapMarkers, 1)
    }

    func testSquareCornersAreNotTakenForACircle() {
        let square: [SIMD3<Float>] = [[0, 0, 0], [5, 0, 0], [10, 0, 0], [10, 5, 0], [10, 10, 0], [5, 10, 0], [0, 10, 0]]
        XCTAssertNil(MeshMeasure.roundEdge(square, closed: false))
        XCTAssertTrue(MeshMeasure.isStraight([[0, 0, 0], [1, 0, 0], [2, 0, 0]]))
        XCTAssertFalse(MeshMeasure.isStraight([[0, 0, 0], [1, 1, 0], [2, 0, 0]]))
    }
}
