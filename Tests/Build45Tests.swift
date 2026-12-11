import SceneKit
import UIKit
import XCTest
import simd
@testable import Newexplorer

@MainActor final class Build45Tests: XCTestCase {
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
        var mesh: MeshMeasure.Mesh { MeshMeasure.Mesh(positions: points, triangles: triangles) }
    }

    /// A round boss (radius 5 mm, 1 to 10 mm high) on a flat plate, joined to the plate by a 1 mm fillet.
    /// Each side of the boss is one long, thin triangle pair running its full height.
    private static func filletedBoss(segments: Int = 48) -> MeshMeasure.Mesh {
        var soup = Soup()
        let steps = 4
        for i in 0..<segments {
            let a0 = Float(i) / Float(segments) * 2 * .pi
            let a1 = Float(i + 1) / Float(segments) * 2 * .pi
            func ring(_ radius: Float, _ angle: Float, _ z: Float) -> SIMD3<Float> { [radius * cos(angle), radius * sin(angle), z] }
            soup.quad(ring(5, a0, 1), ring(5, a1, 1), ring(5, a1, 10), ring(5, a0, 10))
            soup.add([0, 0, 10], ring(5, a0, 10), ring(5, a1, 10))
            for k in 0..<steps {
                let t0 = Float(k) / Float(steps) * .pi / 2
                let t1 = Float(k + 1) / Float(steps) * .pi / 2
                let r0 = 6 - cos(t0), z0 = 1 - sin(t0)
                let r1 = 6 - cos(t1), z1 = 1 - sin(t1)
                soup.quad(ring(r1, a0, z1), ring(r1, a1, z1), ring(r0, a1, z0), ring(r0, a0, z0))
            }
            soup.quad(ring(10, a0, 0), ring(10, a1, 0), ring(6, a1, 0), ring(6, a0, 0))
        }
        return soup.mesh
    }

    /// A 10 mm cube, each face split into a 4 × 4 grid of squares.
    private static func cube(size: Float = 10, cells: Int = 4) -> MeshMeasure.Mesh {
        var soup = Soup()
        let step = size / Float(cells)
        // Each face: a corner and two directions along it.
        let faces: [(SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)] = [
            ([0, 0, 0], [1, 0, 0], [0, 1, 0]), ([0, 0, size], [1, 0, 0], [0, 1, 0]),
            ([0, 0, 0], [1, 0, 0], [0, 0, 1]), ([0, size, 0], [1, 0, 0], [0, 0, 1]),
            ([0, 0, 0], [0, 1, 0], [0, 0, 1]), ([size, 0, 0], [0, 1, 0], [0, 0, 1])
        ]
        for (origin, u, v) in faces {
            for i in 0..<cells {
                for j in 0..<cells {
                    let p = origin + u * (Float(i) * step) + v * (Float(j) * step)
                    soup.quad(p, p + u * step, p + u * step + v * step, p + v * step)
                }
            }
        }
        return soup.mesh
    }

    // MARK: - Circle

    // Tapping high on the wall: the nearest triangle by its middle would be the top cap, so the old search
    // picked the wrong triangle on long STL strips. Measured to the triangle itself, it is the wall.
    func testCircleFindsTheWallUnderTheTapOnLongThinTriangles() throws {
        let mesh = Self.filletedBoss()
        let start = try XCTUnwrap(mesh.triangle(nearest: [5, 0.05, 9.9]))
        XCTAssertLessThan(abs(mesh.normals[start].z), 0.01, "The tapped triangle is on the wall, not the top")
        let circle = try XCTUnwrap(mesh.circle(around: start))
        XCTAssertEqual(circle.diameter, 10, accuracy: 0.05)
    }

    // A fillet into the plate no longer spoils the fit: only the round wall itself is used.
    func testCircleIgnoresTheFilletAndThePlate() throws {
        let mesh = Self.filletedBoss()
        let start = try XCTUnwrap(mesh.triangle(nearest: [5, 0, 5]))
        let circle = try XCTUnwrap(mesh.circle(around: start))
        XCTAssertEqual(circle.radius, 5, accuracy: 0.05)
        XCTAssertEqual(abs(circle.axis.z), 1, accuracy: 0.001)
        XCTAssertEqual(circle.center.z, 5.5, accuracy: 0.05)
    }

    // SceneKit's tapped triangle is used when it really is under the tap, counted across the geometry's parts.
    func testTappedTriangleUsesSceneKitsFaceIndex() throws {
        let mesh = Self.filletedBoss()
        let starts = [0, 10]
        let raw = try XCTUnwrap(MeshMeasure.rawTriangleIndex(starts: starts, geometryIndex: 1, faceIndex: 0))
        XCTAssertEqual(raw, 10)
        XCTAssertNil(MeshMeasure.rawTriangleIndex(starts: starts, geometryIndex: 2, faceIndex: 0))
        // Triangle 0 is the first wall triangle; a tap on it keeps it.
        let onWall = mesh.tappedTriangle(rawIndex: 0, at: [5 * cos(0.01), 5 * sin(0.01), 1.05])
        XCTAssertEqual(onWall, 0)
        // A tap far from the reported triangle falls back to the nearest one.
        let elsewhere = try XCTUnwrap(mesh.tappedTriangle(rawIndex: 0, at: [0, 0, 10]))
        XCTAssertNotEqual(elsewhere, 0)
    }

    // MARK: - Face

    // The whole flat face is found, with one normal for it.
    func testFlatFaceCoversTheWholeFace() throws {
        let mesh = Self.cube()
        let start = try XCTUnwrap(mesh.triangle(nearest: [5, 5, 10]))
        let face = try XCTUnwrap(mesh.flatFace(from: start))
        XCTAssertEqual(face.triangles.count, 32)
        XCTAssertEqual(abs(face.normal.z), 1, accuracy: 0.0001)
    }

    // Faces less than 1° apart are parallel and give the gap; more than that gives the angle.
    func testFacesWithinOneDegreeAreParallel() {
        let tilt = Float(0.5) * .pi / 180
        let bottom = MeasuredFace(point: [0, 0, 0], normal: [0, 0, -1])
        let nearly = MeasuredFace(point: [0, 0, 4], normal: [sin(tilt), 0, cos(tilt)])
        XCTAssertTrue(MeshMeasure.faceText(bottom, nearly).hasPrefix("Gap between faces 4.000 mm"))
        let wide = Float(3) * .pi / 180
        let leaning = MeasuredFace(point: [0, 0, 4], normal: [sin(wide), 0, cos(wide)])
        XCTAssertTrue(MeshMeasure.faceText(bottom, leaning).hasPrefix("Angle between faces 177.0°"))
    }

    // MARK: - Edge

    // A tap near an edge snaps to it and follows it from corner to corner across the grid.
    func testEdgeSnapsToTheNearestSharpEdgeAndFollowsIt() throws {
        let mesh = Self.cube()
        let start = try XCTUnwrap(mesh.triangle(nearest: [5.2, 0, 9.8]))
        let edge = try XCTUnwrap(mesh.edge(near: [5.2, 0, 9.8], from: start))
        let ends = [edge.start, edge.end].sorted { $0.x < $1.x }
        XCTAssertEqual(ends[0], SIMD3<Float>(0, 0, 10))
        XCTAssertEqual(ends[1], SIMD3<Float>(10, 0, 10))
        // The lines inside a flat face aren't edges.
        XCTAssertFalse(mesh.isSharp(mesh.triangles[start].x, mesh.triangles[start].y) && mesh.isSharp(mesh.triangles[start].y, mesh.triangles[start].z) && mesh.isSharp(mesh.triangles[start].z, mesh.triangles[start].x))
    }

    func testParallelEdgesGiveTheDistanceBetweenThem() {
        let a = MeasuredEdge(start: [0, 0, 0], end: [10, 0, 0])
        let b = MeasuredEdge(start: [2, 5, 3], end: [8, 5, 3])
        XCTAssertEqual(MeshMeasure.edgeText(a, b), "Distance between edges 5.831 mm · parallel\nΔX 0.00 · ΔY 5.00 · ΔZ 3.00 mm")
    }

    func testOtherEdgesGiveTheClosestDistanceAndAngle() {
        let a = MeasuredEdge(start: [0, 0, 0], end: [10, 0, 0])
        let b = MeasuredEdge(start: [5, 4, -5], end: [5, 4, 5])
        XCTAssertEqual(MeshMeasure.edgeText(a, b), "Closest distance 4.000 mm · angle 90.0°\nΔX 0.00 · ΔY 4.00 · ΔZ 0.00 mm")
        // Segments that don't reach each other are measured end to end.
        let c = MeasuredEdge(start: [20, 3, 0], end: [20, 3, 10])
        let link = MeshMeasure.edgeLink(a, c)
        XCTAssertEqual(link.from, SIMD3<Float>(10, 0, 0))
        XCTAssertEqual(link.to, SIMD3<Float>(20, 3, 0))
    }

    func testEdgeIsTheFourthMeasureMode() {
        XCTAssertEqual(MeasureMode.edge.title, "Edge")
        XCTAssertEqual(MeasureMode.edge.hint, "Touch an edge of the model")
    }

    // MARK: - Globe and shading

    // Dragging the globe moves the camera around the model at the same distance, and stops short of
    // straight above so the view never flips.
    func testGlobeDragOrbitsAtTheSameDistance() {
        let moved = AxisGlobeView.orbit(offset: [0, 0, 10], yaw: 0.5, pitch: 0)
        XCTAssertEqual(simd_length(moved), 10, accuracy: 0.0001)
        XCTAssertEqual(moved.x, 10 * sin(-0.5), accuracy: 0.0001)
        XCTAssertEqual(moved.y, 0, accuracy: 0.0001)
        let over = AxisGlobeView.orbit(offset: [0, 0, 10], yaw: 0, pitch: 5)
        XCTAssertEqual(asin(over.y / 10), 1.55, accuracy: 0.001)
        XCTAssertEqual(simd_length(over), 10, accuracy: 0.0001)
    }

    // Faces turned different ways get different brightness, which the old headlight couldn't do for
    // faces at the same angle to the camera.
    func testLightsShadeFacesTurnedDifferentWaysDifferently() {
        let left = Model3DViewController.brightness(normal: [-1, 0, 1])
        let right = Model3DViewController.brightness(normal: [1, 0, 1])
        let up = Model3DViewController.brightness(normal: [0, 1, 1])
        let down = Model3DViewController.brightness(normal: [0, -1, 1])
        XCTAssertGreaterThan(abs(left - right), 0.1)
        XCTAssertGreaterThan(abs(up - down), 0.1)
        XCTAssertGreaterThan(Model3DViewController.brightness(normal: [0, 0, 1]), Model3DViewController.brightness(normal: [0, 0, -1]))
    }

    // MARK: - Tabs

    // Tabs sit in order: earlier tabs to the left, later ones to the right, so changing tab slides the right way.
    func testTabsSitToTheLeftAndRightOfTheActiveTab() {
        XCTAssertEqual(ExplorerView.tabOffset(index: 1, active: 1, width: 400), 0)
        XCTAssertEqual(ExplorerView.tabOffset(index: 0, active: 1, width: 400), -400)
        XCTAssertEqual(ExplorerView.tabOffset(index: 3, active: 1, width: 400), 400)
    }
}
