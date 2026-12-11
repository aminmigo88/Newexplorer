import SceneKit
import UIKit
import XCTest
import simd
@testable import Newexplorer

/// Build 48: Edge and Circle on a real file. The 3D view draws surfaces with no index list, and the measuring
/// tool used to read no triangles from them, so every tap failed. These tests read Amine's hole gauge (made in
/// OpenSCAD: a 62 × 27 mm plate with five holes, 6.1 to 6.5 mm) through the same steps the app uses.
@MainActor final class Build48Tests: XCTestCase {
    private func holeGauge() throws -> (node: SCNNode, root: SCNNode, model: Model3D) {
        let url = try XCTUnwrap(Bundle(for: Build48Tests.self).url(forResource: "HoleGauge", withExtension: "stl"))
        guard case let .mesh(model) = try Model3DFile.load(url) else {
            XCTFail("An STL file opens as a mesh.")
            throw ExplorerError("not a mesh")
        }
        XCTAssertEqual(model.surfaces.count, 1)
        let surface = try XCTUnwrap(model.surfaces.first)
        let node = Model3DViewController.surfaceNode(surface.positions, SCNMaterial())
        let root = SCNNode()
        root.addChildNode(node)
        return (node, root, model)
    }

    private func gaugeMesh() throws -> MeshMeasure.Mesh {
        let gauge = try holeGauge()
        let raw = try XCTUnwrap(MeshMeasure.raw(of: gauge.node, in: gauge.root))
        return MeshMeasure.Mesh(positions: raw.positions, triangles: raw.triangles)
    }

    private let holes: [(x: Float, radius: Float)] = [(7, 3.05), (19, 3.1), (31, 3.15), (43, 3.2), (55, 3.25)]

    // The surface the 3D view draws has no index list; its triangles are read in order.
    func testTrianglesAreReadFromTheViewsOwnSurface() throws {
        let gauge = try holeGauge()
        let element = try XCTUnwrap(gauge.node.geometry?.elements.first)
        print("Build48: drawn element bytesPerIndex \(element.bytesPerIndex), index bytes \(element.data.count), triangles \(element.primitiveCount)")
        let raw = try XCTUnwrap(MeshMeasure.raw(of: gauge.node, in: gauge.root), "The measuring tool must find the drawn triangles")
        XCTAssertEqual(raw.triangles.count, gauge.model.triangleCount)
        XCTAssertEqual(raw.triangles.first, SIMD3<Int32>(0, 1, 2))
        XCTAssertEqual(raw.starts, [0])
        let mesh = MeshMeasure.Mesh(positions: raw.positions, triangles: raw.triangles)
        XCTAssertEqual(mesh.triangles.count, 4140)
        XCTAssertFalse(mesh.sharpEdges.isEmpty)
    }

    // An index list that is there is still read as before.
    func testIndexedSurfaceStillReadsItsIndices() throws {
        let vertices: [SCNVector3] = [SCNVector3(0, 0, 0), SCNVector3(1, 0, 0), SCNVector3(0, 1, 0), SCNVector3(1, 1, 0)]
        let geometry = SCNGeometry(sources: [SCNGeometrySource(vertices: vertices)],
                                   elements: [SCNGeometryElement(indices: [UInt16(1), 3, 2], primitiveType: .triangles)])
        let root = SCNNode()
        let part = SCNNode(geometry: geometry)
        root.addChildNode(part)
        let raw = try XCTUnwrap(MeshMeasure.raw(of: part, in: root))
        XCTAssertEqual(raw.triangles, [SIMD3<Int32>(1, 3, 2)])
    }

    // Circle on the first hole: tapping its wall, its rim and the flat top beside it all give 6.10 mm.
    func testCircleOnTheHoleGaugeFromWallRimAndTop() throws {
        let mesh = try gaugeMesh()
        let taps: [SIMD3<Float>] = [[10.05, 8, 2.5], [10.05, 8, 5], [10.5, 8, 5], [7, 11.6, 5]]
        for tap in taps {
            let start = try XCTUnwrap(mesh.triangle(nearest: tap))
            let circle = try XCTUnwrap(mesh.circle(near: tap, from: start, reach: 1), "No circle from a tap at \(tap)")
            XCTAssertEqual(circle.diameter, 6.1, accuracy: 0.02, "tap at \(tap)")
            XCTAssertEqual(circle.center.x, 7, accuracy: 0.02)
            XCTAssertEqual(circle.center.y, 8, accuracy: 0.02)
        }
    }

    // Edge on each hole's top and bottom rim: the whole rim lights up, with the hole's size.
    func testEdgeOnEveryHoleRim() throws {
        let mesh = try gaugeMesh()
        for hole in holes {
            for z: Float in [5, 0] {
                let tap = SIMD3<Float>(hole.x + hole.radius + 0.3, 8, z)
                let start = try XCTUnwrap(mesh.triangle(nearest: tap))
                guard case let .round(rim)? = mesh.pickEdge(near: tap, from: start, reach: 1) else {
                    return XCTFail("The rim of the \(hole.radius * 2) mm hole at z \(z) should be round")
                }
                XCTAssertTrue(rim.closed)
                XCTAssertEqual(rim.points.count, 64)
                XCTAssertEqual(rim.circle.diameter, hole.radius * 2, accuracy: 0.02)
                XCTAssertEqual(rim.circle.center.z, z, accuracy: 0.01)
            }
        }
    }

    // Looking straight down with 10 points to the millimetre, a finger 3.5 points outside the first hole's rim
    // picks that rim, and following it gives the 6.1 mm circle.
    func testFingerOnScreenPicksTheNearestEdgeLine() throws {
        let mesh = try gaugeMesh()
        // x 0…62 → -1…1, y 0…27 → -1…1, on a 620 × 270 point view.
        let clip = simd_float4x4(rows: [SIMD4<Float>(1 / 31, 0, 0, -1),
                                        SIMD4<Float>(0, 1 / 13.5, 0, -1),
                                        SIMD4<Float>(0, 0, 0, 0),
                                        SIMD4<Float>(0, 0, 0, 1)])
        let viewport = SIMD2<Float>(620, 270)
        let spot = try XCTUnwrap(MeshMeasure.screenPoint([10.05, 8, 5], clip: clip, viewport: viewport))
        XCTAssertEqual(spot.point.x, 100.5, accuracy: 0.01)
        XCTAssertEqual(spot.point.y, 190, accuracy: 0.01)
        let near = MeshMeasure.screenEdges(mesh, clip: clip, viewport: viewport, touch: [104, 190])
        let first = try XCTUnwrap(near.first)
        XCTAssertEqual(first.distance, 3.5, accuracy: 0.05)
        XCTAssertLessThanOrEqual(first.distance, CADInspector.fingerReach)
        XCTAssertEqual(first.point.x, 10.05, accuracy: 0.02)
        XCTAssertEqual(near.map(\.distance), near.map(\.distance).sorted())
        guard case let .round(rim)? = mesh.pickEdge(first.u, first.v) else { return XCTFail("The picked rim should be round") }
        XCTAssertEqual(rim.circle.diameter, 6.1, accuracy: 0.02)
        // Behind the camera nothing is placed on screen.
        let behind = simd_float4x4(rows: [SIMD4<Float>(1, 0, 0, 0), SIMD4<Float>(0, 1, 0, 0),
                                          SIMD4<Float>(0, 0, 1, 0), SIMD4<Float>(0, 0, -1, 0)])
        XCTAssertNil(MeshMeasure.screenPoint([0, 0, 2], clip: behind, viewport: viewport))
    }

    // The spot picked on an edge is found along the edge itself, even when one end is nearer the camera.
    func testPickedSpotAccountsForPerspective() throws {
        // One open triangle: all three sides are sharp (open) edges.
        let soup: [SIMD3<Float>] = [[0, 0, 1], [0, 0, 3], [5, 5, 2]]
        let tris: [SIMD3<Int32>] = [SIMD3(0, 1, 2)]
        let mesh = MeshMeasure.Mesh(positions: soup, triangles: tris)
        // A camera looking down -z from the origin: w is the distance in front, x and y divided by it.
        let clip = simd_float4x4(rows: [SIMD4<Float>(1, 0, 0, 0), SIMD4<Float>(0, 1, 0, 0),
                                        SIMD4<Float>(0, 0, 0, 0), SIMD4<Float>(0, 0, 1, 0)])
        // The side from (0,0,1) to (0,0,3) lands on one screen spot; take the side from (0,0,1) to (5,5,2) instead.
        let viewport = SIMD2<Float>(200, 200)
        let a = try XCTUnwrap(MeshMeasure.screenPoint([0, 0, 1], clip: clip, viewport: viewport))
        let b = try XCTUnwrap(MeshMeasure.screenPoint([5, 5, 2], clip: clip, viewport: viewport))
        let middle = (a.point + b.point) / 2
        let near = MeshMeasure.screenEdges(mesh, clip: clip, viewport: viewport, touch: middle)
        let pick = try XCTUnwrap(near.first { ($0.u == 0 && $0.v == 2) || ($0.u == 2 && $0.v == 0) })
        // Halfway across the screen is a third of the way along the edge, as the far end is twice as far.
        let expected = SIMD3<Float>(5.0 / 3, 5.0 / 3, 4.0 / 3)
        XCTAssertEqual(simd_distance(pick.point, expected), 0, accuracy: 0.01)
        let back = try XCTUnwrap(MeshMeasure.screenPoint(pick.point, clip: clip, viewport: viewport))
        XCTAssertEqual(simd_distance(back.point, middle), 0, accuracy: 0.01)
    }

    // The app's camera matrix places a point where SceneKit itself draws it.
    func testClipMatrixMatchesSceneKit() throws {
        let view = SCNView(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        let scene = SCNScene()
        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.fieldOfView = 45
        camera.simdPosition = [20, 15, 60]
        camera.simdLook(at: [0, 0, 0])
        scene.rootNode.addChildNode(camera)
        let root = SCNNode()
        root.simdPosition = [-31, -13.5, -9]
        root.eulerAngles = SCNVector3(-Float.pi / 2, 0, 0)
        scene.rootNode.addChildNode(root)
        view.scene = scene
        view.pointOfView = camera
        let projection = simd_float4x4(try XCTUnwrap(camera.camera).projectionTransform(withViewportSize: view.bounds.size))
        let clip: simd_float4x4 = projection * camera.simdWorldTransform.inverse * root.simdWorldTransform
        let point = SIMD3<Float>(10.05, 8, 5)
        let mine = try XCTUnwrap(MeshMeasure.screenPoint(point, clip: clip, viewport: [390, 700]))
        let world = root.simdConvertPosition(point, to: nil)
        let theirs = view.projectPoint(SCNVector3(world.x, world.y, world.z))
        if theirs.x == 0 && theirs.y == 0 { throw XCTSkip("SceneKit can't place points without a window here") }
        XCTAssertEqual(mine.point.x, Float(theirs.x), accuracy: 1)
        XCTAssertEqual(mine.point.y, Float(theirs.y), accuracy: 1)
    }

    func testMissTextSaysHowFarTheNearestEdgeWas() {
        XCTAssertEqual(MeshMeasure.missText(mode: .edge, nearestMillimetres: 3.456),
                       "No edge under your finger\nThe nearest edge is 3.46 mm from where you touched")
        XCTAssertEqual(MeshMeasure.missText(mode: .circle, nearestMillimetres: nil),
                       "No round edge under your finger\nTouch the model on or right next to an edge")
        XCTAssertEqual(CADInspector.fingerReach, 22)
        XCTAssertEqual(MeasureMode.edge.hint, "Touch an edge of the model")
        XCTAssertEqual(MeasureMode.circle.hint, "Touch a round edge or the wall of a hole")
    }
}
