import SceneKit
import UIKit
import XCTest
import simd
@testable import Newexplorer

/// Build 49: a measurement stays on the model until a tap off it; a held finger picks the edge it shows when it
/// lifts; the measure bar shares a picture with the result written on it; and edge picking projects each
/// vertex once and still gives the same edges as before.
@MainActor final class MeasurePicksTests: XCTestCase {
    private func makeInspector() throws -> (viewer: Model3DViewController, inspector: CADInspector, model: Model3D) {
        let fixture = try XCTUnwrap(Bundle(for: MeasurePicksTests.self).url(forResource: "ColoredAssembly", withExtension: "step"))
        let model = try CADReader.read(fixture)
        let viewer = Model3DViewController(content: .mesh(model), folder: nil)
        viewer.loadViewIfNeeded()
        return (viewer, try XCTUnwrap(viewer.inspection), model)
    }

    // Two points stay marked after the result, until a tap off the model; then the hint comes back.
    func testPointMeasurementStaysUntilATapOffTheModel() throws {
        let (_, inspector, model) = try makeInspector()
        let names = model.parts.map(\.name)
        let red = try XCTUnwrap(inspector.node(for: names.firstIndex(of: "Red")))
        let blue = try XCTUnwrap(inspector.node(for: names.firstIndex(of: "Blue")))
        func top(_ node: SCNNode, x: Float) throws -> SCNHitTestResult {
            try XCTUnwrap(node.hitTestWithSegment(from: SCNVector3(x, 30, 12), to: SCNVector3(x, 30, -12),
                                                  options: [SCNHitTestOption.backFaceCulling.rawValue: false]).first)
        }
        inspector.toggleMeasurement()
        XCTAssertNil(inspector.shownMarks)
        inspector.handle(try top(red, x: 0))
        XCTAssertEqual(inspector.shownMarks, 1, "The first point is marked")
        inspector.handle(try top(blue, x: 20))
        XCTAssertEqual(inspector.shownMarks, 3, "Both points and the line between them stay")
        XCTAssertTrue(inspector.statusText?.contains("20.000 mm") == true, inspector.statusText ?? "")
        inspector.clearOnMiss()
        XCTAssertNil(inspector.shownMarks)
        XCTAssertEqual(inspector.statusText, MeasureMode.point.hint)
    }

    // Circle mode after switching modes: the first ring is shown, the second keeps both and the line between
    // centres, and a third circle starts again.
    func testBothCirclesStayOnScreenAfterSwitchingModes() throws {
        let (_, inspector, _) = try makeInspector()
        inspector.toggleMeasurement()
        inspector.setMode(.face)
        inspector.setMode(.circle)
        XCTAssertNil(inspector.shownMarks)
        let a = MeasuredCircle(center: [0, 0, 0], axis: [0, 0, 1], radius: 3)
        let b = MeasuredCircle(center: [12, 0, 0], axis: [0, 0, 1], radius: 3)
        inspector.showCircle(a, size: 0.2)
        XCTAssertEqual(inspector.shownMarks, 2, "Ring and centre dot are on screen")
        inspector.showCircle(b, size: 0.2)
        XCTAssertEqual(inspector.shownMarks, 5, "Both rings, both centres and the line stay")
        XCTAssertTrue(inspector.statusText?.hasPrefix("Centre distance 12.000 mm") == true, inspector.statusText ?? "")
        inspector.showCircle(a, size: 0.2)
        XCTAssertEqual(inspector.shownMarks, 2, "A new circle starts a new measurement")
        inspector.clearOnMiss()
        XCTAssertNil(inspector.shownMarks)
        XCTAssertEqual(inspector.statusText, MeasureMode.circle.hint)
    }

    // A finger held long enough picks when it lifts; the tap that follows at the same spot is not a second pick.
    func testHeldFingerPicksOnceWhenItLifts() {
        XCTAssertFalse(PickDebounce.liftPicks(held: 0.2), "A quick tap is left to the tap gesture")
        XCTAssertTrue(PickDebounce.liftPicks(held: 0.5))
        var picks = PickDebounce()
        XCTAssertTrue(picks.accept(at: CGPoint(x: 100, y: 100), time: 10))
        XCTAssertFalse(picks.accept(at: CGPoint(x: 104, y: 98), time: 10.35), "The tap after the lift is the same pick")
        XCTAssertTrue(picks.accept(at: CGPoint(x: 200, y: 100), time: 10.5), "Another spot is a new pick")
        XCTAssertTrue(picks.accept(at: CGPoint(x: 200, y: 100), time: 11.2), "The same spot later is a new pick")
    }

    func testMeasureBarHasAShareButton() throws {
        let (viewer, _, _) = try makeInspector()
        func find(_ id: String, in view: UIView) -> UIView? {
            if view.accessibilityIdentifier == id { return view }
            for sub in view.subviews { if let hit = find(id, in: sub) { return hit } }
            return nil
        }
        XCTAssertNotNil(find("cad-measure-share", in: viewer.view))
    }

    // The shared picture is the view's own size, with the result in a dark box along the bottom.
    func testMeasurementPictureWritesTheResultAlongTheBottom() throws {
        let size = CGSize(width: 300, height: 200)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let base = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        let picture = CADInspector.measurementPicture(base, text: "Centre distance 12.000 mm")
        XCTAssertEqual(picture.size, size)
        let plain = CADInspector.measurementPicture(base, text: "  ")
        func pixel(_ image: UIImage, _ x: Int, _ y: Int) throws -> (r: UInt8, g: UInt8, b: UInt8) {
            let cg = try XCTUnwrap(image.cgImage)
            var bytes = [UInt8](repeating: 0, count: 4)
            let context = try XCTUnwrap(CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                                  space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            let scale = CGFloat(cg.width) / image.size.width
            context.draw(cg, in: CGRect(x: -CGFloat(x) * scale, y: -CGFloat(cg.height) + CGFloat(y + 1) * scale,
                                        width: CGFloat(cg.width), height: CGFloat(cg.height)))
            return (bytes[0], bytes[1], bytes[2])
        }
        let top = try pixel(picture, 20, 20)
        XCTAssertGreaterThan(top.r, 200, "The view is kept above the box")
        let box = try pixel(picture, 40, 176)
        XCTAssertLessThan(box.r, 120, "The result sits in a dark box along the bottom")
        XCTAssertGreaterThan(try pixel(plain, 40, 176).r, 200, "No text, no box")
    }

    // Fix 11: edge picking projects each sharp vertex once and skips far edges early; it must give the same
    // edges, distances and spots as measuring every edge in full.
    func testScreenEdgesMatchMeasuringEveryEdgeInFull() throws {
        let url = try XCTUnwrap(Bundle(for: MeasurePicksTests.self).url(forResource: "HoleGauge", withExtension: "stl"))
        guard case let .mesh(model) = try Model3DFile.load(url), let surface = model.surfaces.first else {
            return XCTFail("An STL file opens as a mesh.")
        }
        let node = Model3DViewController.surfaceNode(surface.positions, SCNMaterial())
        let root = SCNNode()
        root.addChildNode(node)
        let raw = try XCTUnwrap(MeshMeasure.raw(of: node, in: root))
        let mesh = MeshMeasure.Mesh(positions: raw.positions, triangles: raw.triangles)
        XCTAssertGreaterThan(mesh.sharpEdges.count, 100)
        XCTAssertEqual(mesh.sharpEnds.count, mesh.sharpEdges.count)
        // A camera 80 mm above the gauge's middle, tilted a little, with perspective.
        let eye = SIMD3<Float>(31, -20, 80), centre = SIMD3<Float>(31, 13.5, 0)
        let forward = simd_normalize(centre - eye)
        let right = simd_normalize(simd_cross(forward, [0, 0, 1]))
        let up = simd_cross(right, forward)
        let focal: Float = 1.6
        func row(_ v: SIMD3<Float>, _ scale: Float) -> SIMD4<Float> {
            SIMD4(v.x * scale, v.y * scale, v.z * scale, -simd_dot(v, eye) * scale)
        }
        let clip = simd_float4x4(rows: [row(right, focal), row(up, focal * 390 / 844),
                                        SIMD4<Float>(0, 0, 0, 0), row(forward, 1)])
        let viewport = SIMD2<Float>(390, 844)
        func reference(_ touch: SIMD2<Float>, limit: Int) -> [ScreenEdge] {
            var all: [ScreenEdge] = []
            for key in mesh.sharpEdges {
                let a = mesh.positions[Int(key.x)], b = mesh.positions[Int(key.y)]
                guard let pa = MeshMeasure.screenPoint(a, clip: clip, viewport: viewport),
                      let pb = MeshMeasure.screenPoint(b, clip: clip, viewport: viewport) else { continue }
                let span = pb.point - pa.point
                let lengthSquared = simd_length_squared(span)
                var t: Float = 0
                if lengthSquared > 0 { t = min(1, max(0, simd_dot(touch - pa.point, span) / lengthSquared)) }
                let distance = simd_distance(touch, pa.point + span * t)
                let weight = t * pa.depth + (1 - t) * pb.depth
                let s = weight > 0 ? t * pa.depth / weight : t
                all.append(ScreenEdge(u: key.x, v: key.y, distance: distance, point: a + (b - a) * s))
            }
            all.sort { $0.distance < $1.distance }
            return Array(all.prefix(limit))
        }
        var checked = 0
        for x in stride(from: Float(0), through: 390, by: 26) {
            for y in stride(from: Float(150), through: 700, by: 50) {
                for limit in [1, 12] {
                    let touch = SIMD2(x, y)
                    let fast = MeshMeasure.screenEdges(mesh, clip: clip, viewport: viewport, touch: touch, limit: limit)
                    let slow = reference(touch, limit: limit)
                    XCTAssertEqual(fast.count, slow.count, "touch \(touch)")
                    for (f, s) in zip(fast, slow) {
                        XCTAssertEqual(f.distance, s.distance, accuracy: 1e-3, "touch \(touch)")
                    }
                    // Edges at the same distance may come in either order; every edge clearly inside the list matches.
                    if let last = slow.last?.distance {
                        let key: (ScreenEdge) -> [Int32] = { [min($0.u, $0.v), max($0.u, $0.v)] }
                        XCTAssertEqual(Set(fast.filter { $0.distance < last - 1e-3 }.map(key)),
                                       Set(slow.filter { $0.distance < last - 1e-3 }.map(key)), "touch \(touch)")
                        if let f = fast.first, let s = slow.first, abs(f.distance - s.distance) < 1e-6, key(f) == key(s) {
                            XCTAssertLessThan(simd_distance(f.point, s.point), 1e-3)
                        }
                    }
                    checked += 1
                }
            }
        }
        XCTAssertGreaterThan(checked, 200)
    }
}
