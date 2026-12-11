import CryptoKit
import Darwin
import ImageIO
import SceneKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import Newexplorer

final class Build35Tests: XCTestCase {
    private func makeEntry(_ name: String, isFolder: Bool = false, bytes: Int64? = nil, date: Date? = nil) -> Entry {
        Entry(id: name, name: name, isFolder: isFolder, bytes: bytes, date: date)
    }

    // MARK: - 1. Dual-pane Compare & Sync

    func testPaneCompareDiffAndSyncSelection() {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let left: [Entry] = [
            makeEntry("FolderA", isFolder: true, date: baseDate),
            makeEntry(".hidden", bytes: 10, date: baseDate),
            makeEntry("OnlyLeft.txt", bytes: 100, date: baseDate),
            makeEntry("NewerLeft.txt", bytes: 200, date: baseDate.addingTimeInterval(30)),
            makeEntry("NewerRight.txt", bytes: 200, date: baseDate),
            makeEntry("SameWithinTolerance.txt", bytes: 500, date: baseDate),
            makeEntry("DiffSize.bin", bytes: 1024, date: baseDate),
            makeEntry("Exact.pdf", bytes: 4096, date: baseDate)
        ]
        let right: [Entry] = [
            makeEntry("FolderB", isFolder: true, date: baseDate),
            makeEntry(".DS_Store", bytes: 12, date: baseDate),
            makeEntry("OnlyRight.txt", bytes: 150, date: baseDate),
            makeEntry("newerleft.txt", bytes: 180, date: baseDate),
            makeEntry("NewerRight.txt", bytes: 220, date: baseDate.addingTimeInterval(60)),
            makeEntry("SameWithinTolerance.txt", bytes: 500, date: baseDate.addingTimeInterval(1.5)),
            makeEntry("DiffSize.bin", bytes: 2048, date: baseDate.addingTimeInterval(0.5)),
            makeEntry("exact.pdf", bytes: 4096, date: baseDate)
        ]

        let diff = PaneCompare.diff(left: left, right: right)
        let byKey = Dictionary(uniqueKeysWithValues: diff.map { ($0.id, $0.status) })

        // Folders and hidden dotfiles are excluded.
        XCTAssertNil(byKey["foldera"])
        XCTAssertNil(byKey["folderb"])
        XCTAssertNil(byKey[".hidden"])
        XCTAssertNil(byKey[".ds_store"])

        XCTAssertEqual(byKey["onlyleft.txt"], .onlyLeft)
        XCTAssertEqual(byKey["onlyright.txt"], .onlyRight)
        XCTAssertEqual(byKey["newerleft.txt"], .newerLeft)
        XCTAssertEqual(byKey["newerright.txt"], .newerRight)
        XCTAssertEqual(byKey["samewithintolerance.txt"], .identical)
        XCTAssertEqual(byKey["diffsize.bin"], .differentSize)
        XCTAssertEqual(byKey["exact.pdf"], .identical)

        let toRight = Set(PaneCompare.entriesToCopyRight(diff).map(\.name))
        XCTAssertEqual(toRight, ["OnlyLeft.txt", "NewerLeft.txt", "DiffSize.bin"])

        let toLeft = Set(PaneCompare.entriesToCopyLeft(diff).map(\.name))
        XCTAssertEqual(toLeft, ["OnlyRight.txt", "NewerRight.txt", "DiffSize.bin"])
    }

    // MARK: - 2. Batch Rename

    func testBatchRenamePlanAndTwoPhaseCycleSafeExecution() async throws {
        let entries = [
            makeEntry("IMG_001.jpg"),
            makeEntry("IMG_002.jpg"),
            makeEntry("notes.txt")
        ]

        var plan = BatchRenamePlan()
        plan.find = "img_"
        plan.replace = "photo-"
        plan.caseSensitive = false
        plan.prefix = "trip_"
        plan.suffix = "_edit"
        plan.letterCase = .lower
        let first = plan.preview(for: entries, allSiblings: entries.map(\.name))
        XCTAssertFalse(first.hasConflicts)
        XCTAssertEqual(first.items.map(\.targetName), [
            "trip_photo-001_edit.jpg",
            "trip_photo-002_edit.jpg",
            "trip_notes_edit.txt"
        ])

        // Sequential numbering replacing stem.
        var seq = BatchRenamePlan()
        seq.numbering = true
        seq.numberPlacement = .replaceStem
        seq.baseName = "Part"
        seq.startNumber = 10
        seq.padDigits = 3
        seq.numberSeparator = "-"
        let seqPreview = seq.preview(for: entries, allSiblings: entries.map(\.name))
        XCTAssertFalse(seqPreview.hasConflicts)
        XCTAssertEqual(seqPreview.items.map(\.targetName), ["Part-010.jpg", "Part-011.jpg", "Part-012.txt"])

        // Conflict detection: duplicate target, existing untouched sibling, Windows-reserved name.
        var dup = BatchRenamePlan()
        dup.find = "IMG_001"
        dup.replace = "IMG_002"
        let dupPreview = dup.preview(for: [entries[0], entries[1]], allSiblings: entries.map(\.name))
        XCTAssertTrue(dupPreview.hasConflicts)
        XCTAssertNotNil(dupPreview.items[0].conflict)

        var siblingConflict = BatchRenamePlan()
        siblingConflict.find = "IMG_001"
        siblingConflict.replace = "existing"
        let sibPreview = siblingConflict.preview(for: [entries[0]], allSiblings: ["IMG_001.jpg", "existing.jpg"])
        XCTAssertTrue(sibPreview.hasConflicts)

        var winConflict = BatchRenamePlan()
        winConflict.find = "notes"
        winConflict.replace = "CON"
        let winPreview = winConflict.preview(for: [entries[2]], allSiblings: ["notes.txt"], windowsSafe: true)
        XCTAssertTrue(winPreview.hasConflicts)

        // Two-phase cycle-safe execution on disk: swap a.txt <-> b.txt and shift 1.txt -> 2.txt -> 3.txt.
        let dir = try Files.workspace()
        defer { try? Files.fm.removeItem(at: dir) }
        try Data("alpha".utf8).write(to: dir.appendingPathComponent("a.txt"))
        try Data("beta".utf8).write(to: dir.appendingPathComponent("b.txt"))
        try Data("one".utf8).write(to: dir.appendingPathComponent("1.txt"))
        try Data("two".utf8).write(to: dir.appendingPathComponent("2.txt"))

        let loc = Location.local(dir)
        let renamedCount = try await BatchRenameExecutor.execute([
            (makeEntry("a.txt"), "b.txt"),
            (makeEntry("b.txt"), "a.txt"),
            (makeEntry("1.txt"), "2.txt"),
            (makeEntry("2.txt"), "3.txt")
        ], at: loc)
        XCTAssertEqual(renamedCount, 4)
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("a.txt"), encoding: .utf8), "beta")
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("b.txt"), encoding: .utf8), "alpha")
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("2.txt"), encoding: .utf8), "one")
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("3.txt"), encoding: .utf8), "two")
        XCTAssertFalse(Files.fm.fileExists(atPath: dir.appendingPathComponent("1.txt").path))
        let names = try Files.fm.contentsOfDirectory(atPath: dir.path)
        XCTAssertFalse(names.contains { $0.hasPrefix(".NX-") })
    }

    // MARK: - 3. Browse & Selectively Unpack .7z Archives (Wrong & Right Passwords under LC_CTYPE="C")

    func testSevenZipBrowseAndSelectiveUnpackInCLocale() async throws {
        XCTAssertTrue(ArchiveTools.isBrowsable("package.7z"))
        XCTAssertTrue(ArchiveTools.isBrowsable("ARCHIVE.7Z"))

        let base = try Files.workspace()
        defer { try? Files.fm.removeItem(at: base) }
        // Real encrypted 7z fixture (password: "fox", inner file: "sample.txt", body: "NewExplorer archive fixture\n").
        let fixture = "N3q8ryccAARTzkldoAAAAAAAAAAvAAAAAAAAAMzm9TsEqWh5jO+EpvjJvdSqLusuJVytChwyispabVfvHVznVWEWWH8beUyq3hCUKZeQYiwJTSyKBqW4BtF0L/9za9UsIRNE7mncfWDiAU0DIU6C9Ky9XzMbq1iz3oBOInvzpWxlf9b/LiYSao5kNy6PsEnG4z8DKUzE9J/taRC4F2BEAzLVj11OMwqu7/MmCkndXaiK4jyRPQUYNfg2+t37wg7UFwYgAQmAgAAHCwEAASQG8QcBElMPooBbtfv3GvAGik/oDmdS2AxyCgFvkI9XAAA="
        let archiveURL = base.appendingPathComponent("sample.7z")
        try XCTUnwrap(Data(base64Encoded: fixture)).write(to: archiveURL)

        _ = setlocale(LC_CTYPE, "C")
        // Empty and wrong passwords must throw ArchivePasswordError.
        XCTAssertThrowsError(try ArchiveTools.items(in: archiveURL, password: "")) { error in
            XCTAssertTrue(error is ArchivePasswordError, "Unexpected error: \(error)")
        }
        XCTAssertThrowsError(try ArchiveTools.items(in: archiveURL, password: "wrong")) { error in
            XCTAssertTrue(error is ArchivePasswordError, "Unexpected error: \(error)")
        }

        // Correct password browses entries cleanly through Directory.list.
        _ = setlocale(LC_CTYPE, "C")
        let ref = ArchiveRef(url: archiveURL, parent: .local(base), password: "fox")
        let rows = try await Directory.list(.archive(ref, ""))
        XCTAssertEqual(rows.map(\.name), ["sample.txt"])
        XCTAssertEqual(rows.first?.isFolder, false)

        // Selective Copy -> Paste unpacks exact bytes with no leftover staging folders.
        let outDir = base.appendingPathComponent("Out")
        try Files.fm.createDirectory(at: outDir, withIntermediateDirectories: false)
        let entry = try XCTUnwrap(rows.first)
        _ = setlocale(LC_CTYPE, "C")
        try await Transfer.copy(entry, from: .archive(ref, ""), to: .local(outDir))
        XCTAssertEqual(
            try String(contentsOf: outDir.appendingPathComponent("sample.txt"), encoding: .utf8),
            "NewExplorer archive fixture\n"
        )
        XCTAssertFalse(try Files.fm.contentsOfDirectory(atPath: outDir.path).contains { $0.hasPrefix(".NX-") })
    }

    // MARK: - 4. Full-Text Content Search (Grep)

    func testFullTextContentSearchAndBinarySkipping() throws {
        let dir = try Files.workspace()
        defer { try? Files.fm.removeItem(at: dir) }
        let sub = dir.appendingPathComponent("configs")
        try Files.fm.createDirectory(at: sub, withIntermediateDirectories: true)

        let scadFile = dir.appendingPathComponent("bracket.scad")
        try Data("width = 20;\n// mount_hole diameter\ncylinder(h=10, r=3);\n".utf8).write(to: scadFile)
        let cfgFile = sub.appendingPathComponent("printer.cfg")
        try Data("[stepper_x]\nrotation_distance: 40\n# mount_hole calibration\n".utf8).write(to: cfgFile)
        let binFile = dir.appendingPathComponent("firmware.bin")
        try Data([0x00, 0x01, 0x02] + Array("mount_hole".utf8) + [0x00]).write(to: binFile)

        XCTAssertTrue(DeepSearch.supportsContentSearch(.local(dir)))
        XCTAssertFalse(DeepSearch.supportsContentSearch(.photos(nil)))

        let hit = try XCTUnwrap(DeepSearch.grepFile(scadFile, query: "MOUNT_HOLE"))
        XCTAssertEqual(hit.line, 2)
        XCTAssertTrue(hit.snippet.contains("mount_hole"))
        XCTAssertNil(DeepSearch.grepFile(binFile, query: "mount_hole"))

        // Filename-only scan misses content matches.
        let nameOnly = try DeepSearch.scan("mount_hole", below: dir, hidden: false, contentSearch: false)
        XCTAssertTrue(nameOnly.isEmpty)

        // Content search finds both text files and skips the binary file.
        let contentHits = try DeepSearch.scan("mount_hole", below: dir, hidden: false, contentSearch: true)
        XCTAssertEqual(Set(contentHits.map { $0.0.name }), ["bracket.scad", "printer.cfg"])
        let scadHit = try XCTUnwrap(contentHits.first { $0.0.name == "bracket.scad" })
        XCTAssertTrue(scadHit.0.note?.contains("Line 2") == true)
    }

    // MARK: - 5. Code Editor Search, Go to Line & Syntax Highlighting

    func testTextSearchEngineAndSyntaxHighlighting() {
        let sample = "alpha beta\nAlpha gamma\nDELTA alpha"
        XCTAssertEqual(TextSearchEngine.matches(in: sample, query: "alpha", caseSensitive: false).count, 3)
        XCTAssertEqual(TextSearchEngine.matches(in: sample, query: "alpha", caseSensitive: true).count, 2)
        XCTAssertTrue(TextSearchEngine.matches(in: sample, query: "", caseSensitive: false).isEmpty)

        XCTAssertNil(TextSearchEngine.lineRange(forLine: 0, in: sample))
        let line2 = TextSearchEngine.lineRange(forLine: 2, in: sample)
        XCTAssertNotNil(line2)
        if let line2 {
            XCTAssertEqual((sample as NSString).substring(with: line2), "Alpha gamma")
        }

        let replaced = TextSearchEngine.replaceAll(in: sample, query: "alpha", with: "OMEGA", caseSensitive: false)
        XCTAssertEqual(replaced.count, 3)
        XCTAssertEqual(replaced.text, "OMEGA beta\nOMEGA gamma\nDELTA OMEGA")

        // Language detection
        XCTAssertEqual(TextSyntaxHighlighter.language(for: "part.scad"), .scad)
        XCTAssertEqual(TextSyntaxHighlighter.language(for: "benchy.gcode"), .gcode)
        XCTAssertEqual(TextSyntaxHighlighter.language(for: "preset.json"), .json)
        XCTAssertEqual(TextSyntaxHighlighter.language(for: "printer.cfg"), .config)
        XCTAssertEqual(TextSyntaxHighlighter.language(for: "README.md"), .markdown)
        XCTAssertEqual(TextSyntaxHighlighter.language(for: "Main.swift"), .code)
        XCTAssertEqual(TextSyntaxHighlighter.language(for: "notes.txt"), .none)

        // Highlighting applies multiple distinct foreground colors for supported languages.
        let font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let samples: [(String, String)] = [
            ("part.scad", "module box() { /* cmt */ cube([10, 20, 30]); echo(\"ok\"); }"),
            ("print.gcode", "; layer 1\nG1 X10.5 Y20.0 E1.23 F1200"),
            ("data.json", "{\"name\": \"box\", \"size\": 42, \"ok\": true}"),
            ("printer.cfg", "[stepper_x]\n# comment\nsteps = 80"),
            ("App.swift", "struct Foo { let x = 42 // hi\n let s = \"ok\" }")
        ]
        for (name, code) in samples {
            let attr = TextSyntaxHighlighter.highlight(code, filename: name, font: font)
            var colors = Set<UIColor>()
            attr.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: attr.length)) { value, _, _ in
                if let c = value as? UIColor { colors.insert(c) }
            }
            XCTAssertGreaterThanOrEqual(colors.count, 3, "Expected multi-color syntax highlight for \(name)")
        }
    }

    // MARK: - 6. Non-Blocking Background Operations

    @MainActor func testBackgroundOpCenterRunsCompletesAndCancels() async {
        let center = BackgroundOpCenter()
        let baselineWake = ScreenWakeLock.shared.activeCount

        let done = expectation(description: "op completes")
        var rejectMessage: String?
        center.start(title: "Test op") {
            try await Task.sleep(nanoseconds: 30_000_000)
        } onSuccess: {
            done.fulfill()
        }
        XCTAssertTrue(center.running)
        // Starting a second op while one is running reports an error without replacing the active op.
        center.start(title: "Second op", work: {}) {
            XCTFail("Second op should not run")
        } onFailure: { msg in
            rejectMessage = msg
        }
        XCTAssertNotNil(rejectMessage)
        await fulfillment(of: [done], timeout: 3.0)
        // Yield once so defer cleans up state.
        await Task.yield()
        XCTAssertFalse(center.running)
        XCTAssertEqual(ScreenWakeLock.shared.activeCount, baselineWake)

        // Cancellation invokes onCancel and releases wake lock.
        var cancelCalled = false
        let started = expectation(description: "cancellable op started")
        center.start(title: "Slow op", onCancel: { cancelCalled = true }) {
            started.fulfill()
            try await Task.sleep(nanoseconds: 5_000_000_000)
        }
        await fulfillment(of: [started], timeout: 2.0)
        center.cancel()
        XCTAssertTrue(cancelCalled)
        for _ in 0..<40 where center.running {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(center.running)
        XCTAssertEqual(ScreenWakeLock.shared.activeCount, baselineWake)
    }

    // MARK: - 7. G-code Print Summary & 2D Layer Preview

    @MainActor func testGCodeParserMetadataLayersAndRelativeModes() throws {
        XCTAssertTrue(GCodeDocument.handles("benchy.gcode"))
        XCTAssertTrue(GCodeDocument.handles("part.NC"))
        XCTAssertFalse(GCodeDocument.handles("notes.txt"))

        let gcode = """
        ; generated by PrusaSlicer 2.8.0
        ; estimated printing time (normal mode) = 1h 23m 45s
        ; filament used [mm] = 4520.5
        ; filament used [g] = 13.4
        ; layer_height = 0.2
        M104 S215
        M140 S60
        G21
        G90
        M82
        ;LAYER_CHANGE
        G0 X0 Y0 Z0.2
        G1 X20 Y0 E1.0
        G1 X20 Y10 E2.0
        ;LAYER_CHANGE
        G0 X0 Y0 Z0.4
        G1 X20 Y0 E3.0
        G1 X20 Y10 E4.0
        """
        let parsed = GCodeDocument.parse(gcode)
        XCTAssertEqual(parsed.summary.slicer, "PrusaSlicer")
        XCTAssertEqual(parsed.summary.estimatedTime, "1h 23m 45s")
        XCTAssertEqual(parsed.summary.filamentMeters ?? 0, 4.5205, accuracy: 0.001)
        XCTAssertEqual(parsed.summary.filamentGrams ?? 0, 13.4, accuracy: 0.01)
        XCTAssertEqual(parsed.summary.layerHeight ?? 0, 0.2, accuracy: 0.001)
        XCTAssertEqual(parsed.summary.nozzleTemp, 215)
        XCTAssertEqual(parsed.summary.bedTemp, 60)
        XCTAssertEqual(parsed.layers.count, 2)
        XCTAssertEqual(parsed.layers[0].z, 0.2, accuracy: 0.001)
        XCTAssertEqual(parsed.layers[1].z, 0.4, accuracy: 0.001)
        XCTAssertEqual(parsed.summary.minX, 0, accuracy: 0.001)
        XCTAssertEqual(parsed.summary.maxX, 20, accuracy: 0.001)
        XCTAssertEqual(parsed.summary.maxY, 10, accuracy: 0.001)
        XCTAssertTrue(parsed.summary.sizeText?.contains("20.0 × 10.0") == true)

        // Relative coordinates (G91 + M83) and inches (G20 -> 25.4 mm).
        let rel = GCodeDocument.parse("""
        G20
        G91
        M83
        G1 X1 Y0 E0.5
        G1 X0 Y2 E0.5
        """)
        XCTAssertEqual(rel.layers.count, 1)
        XCTAssertEqual(rel.summary.maxX, 25.4, accuracy: 0.05)
        XCTAssertEqual(rel.summary.maxY, 50.8, accuracy: 0.05)

        // Pure CNC G-code without E axis falls back to 1 toolpath layer.
        let cnc = GCodeDocument.parse("G21\nG90\nG0 X0 Y0\nG1 X50 Y25\n")
        XCTAssertEqual(cnc.layers.count, 1)
        XCTAssertEqual(cnc.summary.maxX, 50, accuracy: 0.01)

        // GCodePreviewController loads cleanly.
        let doc = try PlainTextFile.decode(Data(gcode.utf8))
        let vc = GCodePreviewController(document: doc, model: parsed)
        vc.loadViewIfNeeded()
        XCTAssertNotNil(vc.view)
    }

    // MARK: - 8. 3D Inspector, Camera Presets & Section-Cut Plane on STL

    @MainActor func testModel3DInspectorCameraPresetsAndSectionCutOnSTL() throws {
        let dir = try Files.workspace()
        defer { try? Files.fm.removeItem(at: dir) }
        let stlURL = dir.appendingPathComponent("tri.stl")
        try Data(Self.sampleASCIISTL.utf8).write(to: stlURL)

        let loaded = try Model3DFile.load(stlURL)
        let viewer = Model3DViewController(content: loaded, folder: dir)
        viewer.loadViewIfNeeded()

        // CADInspector is now active even for STL meshes with no named parts.
        XCTAssertNotNil(viewer.inspection)

        viewer.applyCameraPreset(.top)
        viewer.applyCameraPreset(.front)
        viewer.applyCameraPreset(.iso)

        let scnView = try XCTUnwrap(viewer.view.subviews.compactMap { $0 as? SCNView }.first)
        let root = try XCTUnwrap(scnView.scene?.rootNode)

        func collectMaterials() -> [SCNMaterial] {
            var mats: [SCNMaterial] = []
            root.enumerateHierarchy { node, _ in
                if let list = node.geometry?.materials { mats.append(contentsOf: list) }
            }
            return mats
        }

        // Initially no cut is attached (build 46: lit faces keep their depth-shade step).
        let matsBefore = collectMaterials()
        XCTAssertFalse(matsBefore.isEmpty)
        XCTAssertTrue(matsBefore.allSatisfy { $0.shaderModifiers?[.fragment] == nil })

        // Enabling X section cut attaches the fragment shader modifier and sets uniforms.
        viewer.setSectionCut(.x, fraction: 0.5)
        let matsActive = collectMaterials()
        XCTAssertTrue(matsActive.allSatisfy { $0.shaderModifiers?[.fragment] != nil })
        XCTAssertEqual((matsActive.first?.value(forKey: "nxClipAxis") as? NSNumber)?.floatValue, Float(1.0))

        // Disabling section cut takes the cut back off.
        viewer.setSectionCut(.off)
        XCTAssertTrue(collectMaterials().allSatisfy { $0.shaderModifiers?[.fragment] == nil })
    }

    // MARK: - 9. OpenSCAD Customizer Presets (<model>.json)

    func testSCADPresetStoreRoundTripAndCoercion() throws {
        let dir = try Files.workspace()
        defer { try? Files.fm.removeItem(at: dir) }
        let scadURL = dir.appendingPathComponent("bracket.scad")
        let jsonURL = SCADPresetStore.presetsURL(for: scadURL)
        XCTAssertEqual(jsonURL.lastPathComponent, "bracket.json")

        let presets: [String: [String: SCADValue]] = [
            "Compact": [
                "width": .number(40),
                "rounded": .bool(true),
                "label": .string("M3"),
                "holes": .list([.number(3), .number(5)])
            ],
            "Large": [
                "width": .number(120),
                "rounded": .bool(false)
            ]
        ]
        try SCADPresetStore.save(presets, to: jsonURL)
        let loaded = try SCADPresetStore.load(from: jsonURL)
        XCTAssertEqual(loaded["Compact"]?["width"], .number(40))
        XCTAssertEqual(loaded["Compact"]?["rounded"], .bool(true))
        XCTAssertEqual(loaded["Compact"]?["label"], .string("M3"))
        XCTAssertEqual(loaded["Compact"]?["holes"], .list([.number(3), .number(5)]))
        XCTAssertEqual(loaded["Large"]?["width"], .number(120))
        XCTAssertEqual(loaded["Large"]?["rounded"], .bool(false))

        // Coercion from OpenSCAD string-encoded JSON values.
        let params = SCADDocument.parseParameters(in: """
        width = 25; // [10:5:100]
        rounded = false;
        size = [10, 20];
        """)
        let widthParam = try XCTUnwrap(params.first { $0.name == "width" })
        let boolParam = try XCTUnwrap(params.first { $0.name == "rounded" })
        let vecParam = try XCTUnwrap(params.first { $0.name == "size" })
        XCTAssertEqual(SCADPresetStore.coerce(.string("55.5"), for: widthParam), .number(55.5))
        XCTAssertEqual(SCADPresetStore.coerce(.string("true"), for: boolParam), .bool(true))
        XCTAssertEqual(SCADPresetStore.coerce(.string("[12, 34]"), for: vecParam), .list([.number(12), .number(34)]))
    }

    // MARK: - 10. DXF Layer Info & Ruler Controls

    @MainActor func testDXFLayerInfosAndUnitNames() throws {
        let dxf = """
        0
        SECTION
        2
        HEADER
        9
        $INSUNITS
        70
        4
        0
        ENDSEC
        0
        SECTION
        2
        ENTITIES
        0
        LINE
        8
        Walls
        10
        0
        20
        0
        11
        100
        21
        0
        0
        LINE
        8
        Walls
        10
        100
        20
        0
        11
        100
        21
        50
        0
        LINE
        8
        0
        10
        0
        20
        0
        11
        0
        21
        50
        0
        LINE
        8
        Dims
        10
        0
        20
        55
        11
        100
        21
        55
        0
        ENDSEC
        0
        EOF
        """
        let doc = DXFDocument(try DXFReader.tags(from: Data(dxf.utf8)))
        let drawing = DXFDrawing(doc)
        XCTAssertEqual(drawing.unitName, "mm")
        XCTAssertEqual(DXFDrawing.unitSymbol(for: 1), "in")
        XCTAssertEqual(DXFDrawing.unitSymbol(for: 0), "units")

        let layers = drawing.model.layerInfos
        XCTAssertEqual(layers.map(\.name), ["0", "DIMS", "WALLS"])
        XCTAssertEqual(layers.first { $0.name == "WALLS" }?.entityCount, 2)
        XCTAssertEqual(layers.first { $0.name == "DIMS" }?.entityCount, 1)

        let vc = DXFViewController(drawing: drawing, folder: nil)
        vc.loadViewIfNeeded()
        func findID(_ id: String, in view: UIView) -> UIView? {
            if view.accessibilityIdentifier == id { return view }
            for sub in view.subviews {
                if let found = findID(id, in: sub) { return found }
            }
            return nil
        }
        XCTAssertNotNil(findID("dxf-layers", in: vc.view))
        XCTAssertNotNil(findID("dxf-ruler", in: vc.view))
    }

    // MARK: - 11. 3D Model Thumbnails (STL & OBJ)

    func testModel3DThumbnailsForSTLAndOBJ() throws {
        XCTAssertTrue(Model3DThumbnail.handles("part.stl"))
        XCTAssertTrue(Model3DThumbnail.handles("assembly.3MF"))
        XCTAssertTrue(Model3DThumbnail.handles("mesh.obj"))
        XCTAssertTrue(Model3DThumbnail.handles("param.scad"))
        XCTAssertFalse(Model3DThumbnail.handles("notes.txt"))

        XCTAssertTrue(FileIcon.hasThumbnail("part.stl"))
        XCTAssertTrue(FileIcon.hasThumbnail("assembly.3mf"))
        XCTAssertTrue(FileIcon.hasThumbnail("mesh.obj"))
        XCTAssertTrue(FileIcon.hasThumbnail("param.scad"))

        let dir = try Files.workspace()
        defer { try? Files.fm.removeItem(at: dir) }

        let stlURL = dir.appendingPathComponent("tetra.stl")
        try Data(Self.sampleASCIISTL.utf8).write(to: stlURL)
        let stlThumb = try XCTUnwrap(Model3DThumbnail.image(stlURL, side: 72, dark: false))
        XCTAssertEqual(Int(stlThumb.size.width), 72)
        XCTAssertEqual(Int(stlThumb.size.height), 72)

        let objURL = dir.appendingPathComponent("quad.obj")
        let objText = """
        v 0 0 0
        v 10 0 0
        v 10 10 0
        v 0 10 0
        v 5 5 10
        f 1 2 3 4
        f 1 2 5
        f 2 3 5
        f 3 4 5
        f 4 1 5
        """
        try Data(objText.utf8).write(to: objURL)
        let objThumb = try XCTUnwrap(Model3DThumbnail.image(objURL, side: 72, dark: true))
        XCTAssertEqual(Int(objThumb.size.width), 72)
        XCTAssertEqual(Int(objThumb.size.height), 72)
    }

    // MARK: - 12. SFTP Key Tools, Path Helpers & Saved Servers

    @MainActor func testSFTPKeyToolsPathsAndSavedServers() throws {
        let blob = Data("test-ssh-key-blob".utf8)
        let pubLine = "ssh-ed25519 \(blob.base64EncodedString()) test@host"
        let expectedFP = "SHA256:" + Data(SHA256.hash(data: blob)).base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
        XCTAssertEqual(SFTPKeyTools.fingerprint(for: pubLine), expectedFP)
        XCTAssertEqual(SFTPKeyTools.algorithm(for: pubLine), "ssh-ed25519")

        // Auth method creation: password, ECDSA PEM key, and rejection of invalid keys.
        _ = try SFTPKeyTools.makeAuthMethod(username: "alice", auth: .password("secret"))
        let p256Pem = P256.Signing.PrivateKey().pemRepresentation
        _ = try SFTPKeyTools.makeAuthMethod(username: "alice", auth: .privateKey(pem: p256Pem, passphrase: nil))
        XCTAssertThrowsError(try SFTPKeyTools.makeAuthMethod(username: "alice", auth: .privateKey(pem: "not-a-key", passphrase: nil)))

        // Path normalization helpers.
        XCTAssertEqual(SFTPSession.normalizedPath("//home//alice/docs/"), "/home/alice/docs")
        XCTAssertEqual(SFTPSession.normalizedPath("/"), "/")
        XCTAssertTrue(SFTPSession.samePath("/home/a/", "/home/a"))
        XCTAssertTrue(SFTPSession.isInside("/home/a/b", "/home/a"))
        XCTAssertFalse(SFTPSession.isInside("/home/ab", "/home/a"))
        XCTAssertFalse(SFTPSession.isInside("/home/a", "/home/a"))

        // SavedSFTPServers persistence with isolated UserDefaults & cleanup of Keychain entry.
        let suite = "Build35SFTP.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SavedSFTPServers(defaults: defaults)
        let server = SavedSFTPServer(
            host: "test-\(UUID().uuidString.prefix(8)).local",
            port: 2222,
            user: "dev",
            authKind: .password,
            hostPublicKey: pubLine,
            fingerprint: expectedFP
        )
        defer { store.forget(server) }
        let stored = store.remember(server, secret: "pw-123")
        XCTAssertEqual(store.all.count, 1)
        XCTAssertEqual(store.all.first?.title, "dev@\(server.host):2222")

        let reloaded = SavedSFTPServers(defaults: defaults)
        XCTAssertEqual(reloaded.all.first?.id, server.id)
        // An unsigned simulator build may have no Keychain; a signed app stores the credential.
        if stored {
            if case let .password(pw)? = reloaded.auth(for: server) {
                XCTAssertEqual(pw, "pw-123")
            } else {
                XCTFail("Expected stored password auth")
            }
        }
        reloaded.forget(server)
        XCTAssertTrue(SavedSFTPServers(defaults: defaults).all.isEmpty)
        XCTAssertNil(reloaded.auth(for: server))
    }

    // MARK: - 13. Live SFTP Pane Integration (Host-Key Verification + File Ops)

    @MainActor func testSFTPSessionHostKeyVerificationAndPaneOperations() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["NX_SFTP_PORT"].flatMap(Int.init), let key = env["NX_SFTP_KEY"] else {
            throw XCTSkip("Requires the loopback SFTP fixture from Scripts/sftp_test_server.py")
        }

        // 1. Unpinned connect MUST fail with SFTPHostKeyChallenge (isMismatch == false) before sending credentials.
        do {
            _ = try await SFTPSession.connect(
                host: "127.0.0.1", port: port, user: "fixture",
                auth: .password("wrong-must-not-be-sent"), pinnedHostKey: nil
            )
            XCTFail("Unpinned SFTP connection must challenge for host key verification")
        } catch let challenge as SFTPHostKeyChallenge {
            XCTAssertFalse(challenge.isMismatch)
            XCTAssertEqual(challenge.fingerprint, SFTPKeyTools.fingerprint(for: key))
            XCTAssertEqual(challenge.algorithm, "ssh-ed25519")
        }

        // 2. Wrong pinned key MUST fail with SFTPHostKeyChallenge (isMismatch == true).
        let fakePub = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let keyBlob = Data([0, 0, 0, 11]) + Data("ssh-ed25519".utf8) + Data([0, 0, 0, 32]) + fakePub
        let wrongKey = "ssh-ed25519 " + keyBlob.base64EncodedString()
        do {
            _ = try await SFTPSession.connect(
                host: "127.0.0.1", port: port, user: "fixture",
                auth: .password("simulator-only"), pinnedHostKey: wrongKey
            )
            XCTFail("Mismatched host key must be rejected")
        } catch let challenge as SFTPHostKeyChallenge {
            XCTAssertTrue(challenge.isMismatch)
            XCTAssertEqual(challenge.fingerprint, SFTPKeyTools.fingerprint(for: key))
        }

        // 3. Matching pinned key connects cleanly and works as a full Location.sftp pane.
        let session = try await SFTPSession.connect(
            host: "127.0.0.1", port: port, user: "fixture",
            auth: .password("simulator-only"), pinnedHostKey: key, displayName: "Loopback"
        )
        let subName = "nx35-\(UUID().uuidString.prefix(8))"
        do {
            let rootLoc = Location.sftp(session, "/")
            let subLoc = rootLoc.subdirectory(subName)
            XCTAssertEqual(rootLoc.title, "Loopback")
            XCTAssertEqual(subLoc.title, subName)
            XCTAssertEqual(subLoc.parent?.navigationKey, rootLoc.navigationKey)
            XCTAssertEqual(subLoc.childRowID(inside: rootLoc), subName)
            XCTAssertTrue(SendRule.allows(subLoc, sourceFolder: nil, origin: rootLoc))
            XCTAssertFalse(SendRule.allows(rootLoc, sourceFolder: nil, origin: rootLoc))

            let localDir = try Files.workspace()
            defer { try? Files.fm.removeItem(at: localDir) }

            try await FileActions.perform(.createFolder(subName), at: rootLoc)

            let localFile = localDir.appendingPathComponent("hello.txt")
            try Data("v1-body".utf8).write(to: localFile)
            try await Transfer.copy(makeEntry("hello.txt"), from: .local(localDir), to: subLoc)

            let remoteRows = try await Directory.list(subLoc)
            XCTAssertEqual(remoteRows.map(\.name), ["hello.txt"])

            // Atomic replace upload updates remote contents cleanly.
            try Data("v2-updated".utf8).write(to: localFile)
            try await session.uploadFile(at: localFile, toPath: "/\(subName)/hello.txt", replacing: true)

            let downDir = localDir.appendingPathComponent("down")
            try Files.fm.createDirectory(at: downDir, withIntermediateDirectories: true)
            let remoteEntry = try XCTUnwrap(remoteRows.first)
            try await Transfer.copy(remoteEntry, from: subLoc, to: .local(downDir))
            XCTAssertEqual(try String(contentsOf: downDir.appendingPathComponent("hello.txt"), encoding: .utf8), "v2-updated")

            // Rename and recursive DeepSearch on SFTP.
            try await FileActions.perform(.rename(remoteEntry, "renamed.txt"), at: subLoc)
            let found = try await DeepSearch.run("renamed", in: subLoc, hidden: false)
            XCTAssertEqual(found.map(\.entry.name), ["renamed.txt"])
            try? await session.removeRecursive(atPath: "/" + subName, isFolder: true)
            await session.disconnect()
        } catch {
            try? await session.removeRecursive(atPath: "/" + subName, isFolder: true)
            await session.disconnect()
            throw error
        }
    }

    // MARK: - 14. HEIC -> JPEG Conversion & SMB Transfer Session Default

    @MainActor func testHEICToJPEGConversionAndSMBTransferSessionDefault() async throws {
        let suite = "Build35Media.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = MediaExportSettings(defaults: defaults)
        XCTAssertFalse(settings.convertHEICToJPEGForShares)
        settings.convertHEICToJPEGForShares = true
        XCTAssertTrue(MediaExportSettings.shouldConvertHEICToJPEG(defaults: defaults))

        XCTAssertTrue(PhotosAccess.isHEICName("IMG_0001.HEIC"))
        XCTAssertTrue(PhotosAccess.isHEICName("photo.heif"))
        XCTAssertFalse(PhotosAccess.isHEICName("photo.jpg"))
        XCTAssertEqual(PhotosAccess.jpegConvertedName("IMG_0001.HEIC"), "IMG_0001.JPG")
        XCTAssertEqual(PhotosAccess.jpegConvertedName("photo.heic"), "photo.jpg")
        XCTAssertNil(PhotosAccess.jpegConvertedName("photo.png"))

        // Render a tiny source image and verify ImageIO JPEG conversion output magic bytes and dimensions.
        let dir = try Files.workspace()
        defer { try? Files.fm.removeItem(at: dir) }
        let srcURL = dir.appendingPathComponent("sample.png")
        let dstURL = dir.appendingPathComponent("sample.jpg")
        let img = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 16)).image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 24, height: 16))
        }
        try XCTUnwrap(img.pngData()).write(to: srcURL)
        try PhotosAccess.convertHEICToJPEG(srcURL, to: dstURL)
        let jpegBytes = try Data(contentsOf: dstURL)
        XCTAssertGreaterThan(jpegBytes.count, 32)
        XCTAssertEqual(Array(jpegBytes.prefix(3)), [0xFF, 0xD8, 0xFF])

        // Default SMBBackend extension returns non-owned (self, false) for mock backends.
        let mock = DummySMBBackend()
        let session = try await mock.openTransferSession()
        XCTAssertTrue(session.backend === mock)
        XCTAssertFalse(session.owned)
    }

    private static let sampleASCIISTL = """
    solid tetra
      facet normal 0 0 -1
        outer loop
          vertex 0 0 0
          vertex 10 0 0
          vertex 0 10 0
        endloop
      endfacet
      facet normal 0 -1 0
        outer loop
          vertex 0 0 0
          vertex 10 0 0
          vertex 0 0 10
        endloop
      endfacet
      facet normal -1 0 0
        outer loop
          vertex 0 0 0
          vertex 0 10 0
          vertex 0 0 10
        endloop
      endfacet
      facet normal 0.577 0.577 0.577
        outer loop
          vertex 10 0 0
          vertex 0 10 0
          vertex 0 0 10
        endloop
      endfacet
    endsolid tetra
    """
}

private final class DummySMBBackend: SMBBackend, @unchecked Sendable {
    var activeEngine: SMBEngine { .pipelined }
    func connect(share: String) async throws {}
    func disconnect() async throws {}
    func listShares() async throws -> [String] { [] }
    func contentsOfDirectory(atPath path: String) async throws -> [SMBRemoteEntry] { [] }
    func fileSize(atPath path: String) async throws -> Int64? { nil }
    func createDirectory(atPath path: String) async throws {}
    func moveItem(atPath source: String, toPath destination: String) async throws {}
    func removeItem(atPath path: String) async throws {}
    func downloadItem(atPath path: String, to localURL: URL, maximumReadSize: Int?,
                      trace: (@Sendable (String) -> Void)?,
                      progress: @Sendable @escaping (_ bytes: Int64, _ total: Int64) -> Bool) async throws {}
    func uploadItem(at localURL: URL, toPath path: String,
                    trace: (@Sendable (String) -> Void)?,
                    progress: @Sendable @escaping (_ bytes: Int64) -> Bool) async throws {}
}
