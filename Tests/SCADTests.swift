import XCTest
@testable import Newexplorer

final class SCADTests: XCTestCase {
    func testGroupedCoordinatesInPolygon() throws {
        let source = """
        radius = 3;
        linear_extrude(height = 2)
            polygon(points = [[0, 0], [(radius + 1) * 2, (radius - 1) * 3], [0, 6]]);
        """
        let result = try SCADDocument.evaluate(source: source, folder: nil)
        XCTAssertGreaterThan(result.model.triangleCount, 0)
        let bounds = result.model.extent
        XCTAssertEqual(bounds.high.x - bounds.low.x, 8, accuracy: 0.01)
        XCTAssertEqual(bounds.high.y - bounds.low.y, 6, accuracy: 0.01)
        XCTAssertEqual(bounds.high.z - bounds.low.z, 2, accuracy: 0.01)
    }

    func testCoordinateHeavyLoopProducesExpectedGeometry() throws {
        let source = """
        function sample(i) = sin(i)*cos(i) + sin(i+1)*cos(i+1) + sin(i+2)*cos(i+2);
        samples = [for (row=[0:9], col=[0:999]) sample(row*1000+col)];
        cube([len(samples)/1000, 2, 3]);
        """
        let model = try SCADDocument.evaluate(source: source, folder: nil).model
        XCTAssertGreaterThan(model.triangleCount, 0)
        XCTAssertEqual(model.extent.high.x - model.extent.low.x, 10, accuracy: 0.01)
    }

    func testLargeLoopStillStopsAndCancelledPreviewThrows() throws {
        let source = "for (i=[0:999], j=[0:999]) if (false) cube(1); cube(1);"
        XCTAssertThrowsError(try SCADDocument.evaluate(source: source, folder: nil)) { error in
            XCTAssertTrue(error.localizedDescription.contains("step limit"))
        }
        let token = try CADCancellation()
        token.cancel()
        XCTAssertThrowsError(try SCADDocument.evaluate(source: "cube(1);", folder: nil, cancellation: token)) { error in
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testSCADRoutingAndIcons() {
        XCTAssertTrue(SCADDocument.handles("enclosure.scad"))
        XCTAssertTrue(SCADDocument.handles("MOUNT.SCAD"))
        XCTAssertFalse(SCADDocument.handles("enclosure.step"))
        XCTAssertFalse(PlainTextFile.handles("enclosure.scad"))
        XCTAssertTrue(PlainTextFile.canEdit("enclosure.scad"))
        XCTAssertTrue(PlainTextFile.isMonospaced("enclosure.scad"))
        XCTAssertEqual(FileIcon.symbol(for: "enclosure.scad", isFolder: false), "cube.transparent")
    }

    func testParametricSCADBooleansExtrusionsHullAndCustomizer() throws {
        let source = """
        /* [Dimensions] */
        // Plate outer width
        width = 40; // [20:2:100]
        depth = 20; // [10:60]
        hole_style = "hex"; // [round, hex]
        with_ring = true;

        /* [Hidden] */
        secret_clearance = 0.2;
        $fn = 48;

        inner_span = width - 16;

        function half(x) = x / 2;

        module mirror_x() {
            children();
            mirror([1, 0, 0]) children();
        }

        module mounting_plate() {
            color("steelblue")
            difference() {
                linear_extrude(height = 6)
                    offset(r = 3)
                        square([width - 6, depth - 6], center = true);
                translate([0, 0, -1])
                    cylinder(h = 9, d = 8);
                mirror_x()
                    translate([half(inner_span), 0, 3])
                        cylinder(h = 4, r = 3, $fn = hole_style == "hex" ? 6 : 32);
            }
        }

        module top_ring() {
            if (with_ring) {
                color("#ee5522")
                translate([0, 0, 8])
                    rotate_extrude(angle = 360)
                        translate([6, 0])
                            circle(r = 1.5);
            }
        }

        module side_lug() {
            xs = [for (i = [0:1]) i * 4];
            color([0.2, 0.7, 0.4])
            translate([0, depth / 2 + 4, 0])
                hull() {
                    for (x = xs)
                        translate([x, 0, 0]) cylinder(h = 4, r = 2);
                }
        }

        mounting_plate();
        top_ring();
        side_lug();
        """

        let params = SCADDocument.parseParameters(in: source)
        XCTAssertEqual(params.map(\.name), ["width", "depth", "hole_style", "with_ring"])
        XCTAssertEqual(params[0].group, "Dimensions")
        XCTAssertEqual(params[0].caption, "Plate outer width")
        XCTAssertEqual(params[0].control, .slider(min: 20, step: 2, max: 100))
        if case let .options(opts) = params[2].control {
            XCTAssertEqual(opts.map(\.label), ["round", "hex"])
        } else {
            XCTFail("Expected options control for hole_style")
        }
        XCTAssertEqual(params[3].control, .toggle)

        let defaultRender = try SCADDocument.evaluate(source: source, folder: nil)
        XCTAssertGreaterThan(defaultRender.model.triangleCount, 50)
        let ext0 = defaultRender.model.extent
        XCTAssertEqual(ext0.high.x - ext0.low.x, 40.0, accuracy: 0.25)

        // Override width -> 64 and disable with_ring; dependent inner_span must recompute automatically.
        let overrides: [String: SCADValue] = [
            "width": .number(64),
            "with_ring": .bool(false)
        ]
        let customRender = try SCADDocument.evaluate(source: source, folder: nil, overrides: overrides)
        let ext1 = customRender.model.extent
        XCTAssertEqual(ext1.high.x - ext1.low.x, 64.0, accuracy: 0.25)
        XCTAssertEqual(ext1.high.z - ext1.low.z, 6.0, accuracy: 0.1)

        let rewritten = SCADDocument.rewriteSource(source, parameters: params, overrides: overrides)
        XCTAssertTrue(rewritten.contains("width = 64; // [20:2:100]"))
        XCTAssertTrue(rewritten.contains("with_ring = false;"))
        XCTAssertTrue(rewritten.contains("module mounting_plate()"))
    }

    func testCustomizerSaveUpdatesGeometryAndPreservesExternalEdits() throws {
        let dir = try Files.workspace()
        defer { try? Files.fm.removeItem(at: dir) }
        let url = dir.appendingPathComponent("part.scad")
        try Data("width = 10; // [1:1:50]\ncube([width, 2, 3]);\n".utf8).write(to: url)
        let original = try PlainTextFile.load(url)
        func rewritten(_ doc: PlainTextDocument, width: Double) -> String {
            SCADDocument.rewriteSource(doc.text, parameters: SCADDocument.parseParameters(in: doc.text),
                                       overrides: ["width": .number(width)])
        }
        let updated = try PlainTextFile.save(rewritten(original, width: 20), to: url, document: original)
        let reopened = try SCADDocument.evaluate(url: url)
        XCTAssertEqual(reopened.model.extent.high.x - reopened.model.extent.low.x, 20, accuracy: 0.01)
        let external = Data("sphere(5);".utf8)
        try external.write(to: url)
        XCTAssertThrowsError(try PlainTextFile.save(rewritten(updated, width: 30), to: url, document: updated))
        XCTAssertEqual(try Data(contentsOf: url), external)
    }

    func testSCADExportsSTEPSTPAndBinarySTLBesideSourceWithoutOverwriting() throws {
        let dir = try Files.workspace()
        defer { try? Files.fm.removeItem(at: dir) }

        let scadURL = dir.appendingPathComponent("badge.scad")
        let code = """
        module base_body() {
            color("#3377cc")
            difference() {
                cube([30, 18, 4], center = true);
                cylinder(h = 10, r = 2.5, center = true);
            }
        }
        module raised_text() {
            color("#ee6622")
            translate([0, 0, 2])
                linear_extrude(height = 1.5)
                    text("M3", size = 6, halign = "center", valign = "center");
        }
        base_body();
        raised_text();
        """
        try Data(code.utf8).write(to: scadURL)

        let stepURL = try SCADDocument.exportBeside(sourceURL: scadURL, keep: nil, format: .step)
        let stpURL = try SCADDocument.exportBeside(sourceURL: scadURL, keep: nil, format: .stp)
        let stlURL = try SCADDocument.exportBeside(sourceURL: scadURL, keep: nil, format: .stl)
        let stepSecondURL = try SCADDocument.exportBeside(sourceURL: scadURL, keep: nil, format: .step)

        XCTAssertEqual(stepURL.lastPathComponent, "badge.step")
        XCTAssertEqual(stpURL.lastPathComponent, "badge.stp")
        XCTAssertEqual(stlURL.lastPathComponent, "badge.stl")
        XCTAssertEqual(stepSecondURL.lastPathComponent, "badge 2.step")

        // Round-trip both .step and .stp through CADReader to verify valid ISO-10303-21 B-Rep geometry and colors.
        for cadURL in [stepURL, stpURL] {
            let imported = try CADReader.read(cadURL)
            XCTAssertGreaterThan(imported.triangleCount, 20)
            let ext = imported.extent
            XCTAssertEqual(ext.high.x - ext.low.x, 30.0, accuracy: 0.1)
            XCTAssertEqual(ext.high.y - ext.low.y, 18.0, accuracy: 0.1)
            XCTAssertEqual(ext.high.z - ext.low.z, 5.5, accuracy: 0.15)
            XCTAssertTrue(imported.surfaces.contains { $0.ink == .rgb(0x33, 0x77, 0xCC) })
            XCTAssertTrue(imported.surfaces.contains { $0.ink == .rgb(0xEE, 0x66, 0x22) })
        }

        // Round-trip binary .stl through STLReader.
        let stlFloats = try STLReader.read(try Data(contentsOf: stlURL))
        XCTAssertGreaterThan(stlFloats.count / 9, 20)
    }

    func testSCADIncludeUseAndBlocksParentTraversal() throws {
        let outer = try Files.workspace()
        defer { try? Files.fm.removeItem(at: outer) }
        let secret = outer.appendingPathComponent("secret.scad")
        try Data("cube(50);".utf8).write(to: secret)

        let project = outer.appendingPathComponent("Project")
        try Files.fm.createDirectory(at: project, withIntermediateDirectories: true)

        try Data("box_w = 24;\n".utf8).write(to: project.appendingPathComponent("dims.scad"))
        try Data("""
        function thick() = 5;
        module helper_box(w) { cube([w, 10, thick()], center = true); }
        // Top-level geometry in a `use`d library must not render on its own:
        cube([900, 900, 900], center = true);
        """.utf8).write(to: project.appendingPathComponent("lib.scad"))

        let main = project.appendingPathComponent("main.scad")
        try Data("""
        include <dims.scad>
        use <lib.scad>
        helper_box(box_w);
        """.utf8).write(to: main)

        let out = try SCADDocument.evaluate(url: main)
        let ext = out.model.extent
        XCTAssertEqual(ext.high.x - ext.low.x, 24.0, accuracy: 0.05)
        XCTAssertEqual(ext.high.y - ext.low.y, 10.0, accuracy: 0.05)
        XCTAssertEqual(ext.high.z - ext.low.z, 5.0, accuracy: 0.05)

        // Path traversal outside the containing folder must be blocked.
        let escaping = """
        include <../secret.scad>
        cube(1);
        """
        XCTAssertThrowsError(try SCADDocument.evaluate(source: escaping, folder: project))
    }

    @MainActor func testSCADViewControllerLoads3DAndCodeModes() throws {
        let dir = try Files.workspace()
        defer { try? Files.fm.removeItem(at: dir) }
        let url = dir.appendingPathComponent("bracket.scad")
        let source = """
        width = 25; // [10:50]
        cube([width, 12, 6], center = true);
        """
        try Data(source.utf8).write(to: url)
        let doc = try PlainTextFile.load(url)
        let out = try SCADDocument.evaluate(source: doc.text, folder: dir)
        var modified = false
        let payload = SCADPagePayload(
            fileURL: url,
            sourceFolder: dir,
            editableTarget: (url, nil),
            document: doc,
            parameters: out.parameters,
            initialOutput: out,
            initialError: nil,
            onRecordModified: { modified = true }
        )
        let vc = SCADViewController(payload: payload)
        vc.loadViewIfNeeded()
        XCTAssertEqual(vc.children.count, 1)
        XCTAssertTrue(vc.children.first is Model3DViewController)
        _ = modified
    }

    func testComplexMultiHoleEnclosureEvaluatesFastViaManifoldAndExportsSTEPAndSTL() throws {
        let dir = try Files.workspace()
        defer { try? Files.fm.removeItem(at: dir) }

        let scadURL = dir.appendingPathComponent("enclosure.scad")
        let source = """
        width = 72; // [40:120]
        depth = 48; // [30:90]
        wall = 2.4;

        module scalloped_base() {
            union() {
                square([width - 8, depth - 8], center = true);
                for (sx = [-1, 1], sy = [-1, 1])
                    translate([sx * (width / 2 - 6), sy * (depth / 2 - 6)])
                        circle(r = 6, $fn = 32);
            }
        }

        module vent_grid() {
            for (ix = [0:5], iy = [0:5])
                translate([-20 + ix * 8, -15 + iy * 6, -1])
                    cylinder(h = 6, r = 1.6, $fn = 24);
            for (sx = [-1, 1], sy = [-1, 1])
                translate([sx * (width / 2 - 6), sy * (depth / 2 - 6), 0.6])
                    cylinder(h = 3, r = 2.8, $fn = 6);
        }

        module corner_standoffs() {
            color("#44aa66")
            for (sx = [-1, 1], sy = [-1, 1])
                hull() {
                    translate([sx * (width / 2 - 12), sy * (depth / 2 - 10), 2.5])
                        cylinder(h = 8, r = 2.0, $fn = 20);
                    translate([sx * (width / 2 - 9), sy * (depth / 2 - 8), 2.5])
                        cylinder(h = 8, r = 2.0, $fn = 20);
                }
        }

        color("#3377cc")
        difference() {
            linear_extrude(height = 14)
                offset(r = 2.0)
                    scalloped_base();
            translate([0, 0, 2.5])
                linear_extrude(height = 13)
                    offset(r = -wall)
                        offset(r = 2.0)
                            scalloped_base();
            vent_grid();
        }
        corner_standoffs();
        """
        try Data(source.utf8).write(to: scadURL)

        let t0 = CFAbsoluteTimeGetCurrent()
        let output = try SCADDocument.evaluate(url: scadURL)
        let evalSeconds = CFAbsoluteTimeGetCurrent() - t0
        XCTAssertLessThan(evalSeconds, 3.0, "Manifold 3D preview evaluation should finish in well under 3s (took \(evalSeconds)s)")
        XCTAssertGreaterThan(output.model.triangleCount, 500)
        let ext = output.model.extent
        XCTAssertEqual(ext.high.x - ext.low.x, 76.0, accuracy: 0.4)
        XCTAssertEqual(ext.high.y - ext.low.y, 52.0, accuracy: 0.4)
        XCTAssertEqual(ext.high.z - ext.low.z, 14.0, accuracy: 0.1)

        // Verify instant STL export from Manifold output AND on-demand B-Rep STEP/STP export preserve geometry & colors.
        let stlURL = try SCADDocument.exportBeside(sourceURL: scadURL, keep: nil, output: output, format: .stl)
        let stlFloats = try STLReader.read(try Data(contentsOf: stlURL))
        XCTAssertEqual(stlFloats.count / 9, output.model.triangleCount)

        let stepURL = try SCADDocument.exportBeside(sourceURL: scadURL, keep: nil, output: output, format: .step)
        let roundTrip = try CADReader.read(stepURL)
        XCTAssertGreaterThan(roundTrip.triangleCount, 500)
        XCTAssertEqual(roundTrip.extent.high.x - roundTrip.extent.low.x, 76.0, accuracy: 0.5)
        XCTAssertEqual(roundTrip.extent.high.z - roundTrip.extent.low.z, 14.0, accuracy: 0.15)
        XCTAssertTrue(roundTrip.surfaces.contains { $0.ink == .rgb(0x33, 0x77, 0xCC) })
        XCTAssertTrue(roundTrip.surfaces.contains { $0.ink == .rgb(0x44, 0xAA, 0x66) })
    }
}
