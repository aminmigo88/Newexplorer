import XCTest
@testable import Newexplorer

// Regression tests for the Build 32 (v0.17.32) audit fixes across transfers, files, search,
// favorites, saved shares, archives, text editor, OpenSCAD, and DXF.
final class Build32RegressionTests: XCTestCase {
    // MARK: - Transfer Rate, Meter, Recovery & LAN Benchmark

    func testTransferRateStallRecoveryHasNoBurstSpike() throws {
        var rate = TransferRate()
        rate.reset(bytes: 0, now: 10)
        rate.observe(bytes: 1_000_000, now: 11)
        rate.observe(bytes: 1_000_000, now: 14)
        XCTAssertTrue(rate.stalled)
        // A 500 KB burst breaks the stall at t=15; it must anchor the new window instead of spiking t=16.
        rate.observe(bytes: 1_500_000, now: 15)
        XCTAssertNil(rate.bytesPerSecond)
        rate.observe(bytes: 2_500_000, now: 16)
        XCTAssertEqual(try XCTUnwrap(rate.bytesPerSecond), 1_000_000, accuracy: 1)
    }

    func testTransferMeterSeparatesTransferredBytesFromMetadataMoves() {
        let meter = TransferMeter()
        meter.add(5_000_000, transferred: false)
        XCTAssertEqual(meter.done, 5_000_000)
        XCTAssertEqual(meter.transferredBytes, 0)
        meter.add(1_250_000)
        XCTAssertEqual(meter.done, 6_250_000)
        XCTAssertEqual(meter.transferredBytes, 1_250_000)
    }

    func testBenchmarkStagePreservesOriginalRunErrorWhenCleanupFails() async throws {
        final class FailingCleanupDirectory: RecoveryDirectory {
            private let lock = NSLock()
            private var stored: Set<String> = []
            var failRemove = false

            func names() async throws -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return Array(stored)
            }
            func rename(_ from: String, to: String) async throws {
                lock.lock()
                defer { lock.unlock() }
                stored.remove(from)
                stored.insert(to)
            }
            func remove(_ name: String) async throws {
                lock.lock()
                let shouldFail = failRemove
                if !shouldFail { stored.remove(name) }
                lock.unlock()
                if shouldFail { throw POSIXError(.ENOTCONN) }
            }
            func add(_ name: String) {
                lock.lock()
                stored.insert(name)
                lock.unlock()
            }
        }

        let journalDir = try Files.workspace()
        defer { try? Files.fm.removeItem(at: journalDir) }
        let recovery = ShareRecovery(directory: journalDir)
        let remote = FailingCleanupDirectory()
        let server = try Share(host: "test-host", share: "Share", user: "tester", password: "secret")
        let folder = ShareFolder(server, "/")

        do {
            _ = try await recovery.withBenchmarkStage(in: folder, remote: remote) { stage -> Int in
                remote.add(stage)
                remote.failRemove = true
                throw ExplorerError("SHA-256 verification failed.")
            }
            XCTFail("Expected benchmark stage to throw")
        } catch {
            let text = error.localizedDescription
            XCTAssertTrue(text.contains("SHA-256 verification failed"), "Original run error lost: \(text)")
            XCTAssertTrue(text.contains("Cleanup is pending"), "Cleanup status missing: \(text)")
        }
    }

    func testLANBenchmarkFailsFastOnClosedLoopbackPort() async {
        let start = ProcessInfo.processInfo.systemUptime
        do {
            _ = try await LANBenchmark.measure(host: "127.0.0.1", mib: 16, port: 1, connectTimeout: 1.5)
            XCTFail("Expected closed loopback port to fail")
        } catch {
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            XCTAssertLessThan(elapsed, 4.0, "LANBenchmark should fail fast instead of waiting 300s (took \(elapsed)s)")
        }
    }

    // MARK: - Files, Protected Workspaces, Symlinks, DeepSearch, Favorites & Shares

    func testProtectedWorkspaceSurvivesClearTemporaryFiles() async throws {
        let protectedDir = try Files.workspace()
        let disposableDir = try Files.workspace()
        Files.protectWorkspace(protectedDir)
        defer {
            Files.releaseWorkspace(protectedDir)
            try? Files.fm.removeItem(at: protectedDir)
            try? Files.fm.removeItem(at: disposableDir)
        }

        try await FileActions.clearTemporaryFiles()
        XCTAssertTrue(Files.fm.fileExists(atPath: protectedDir.path), "Protected workspace must not be deleted")
        XCTAssertFalse(Files.fm.fileExists(atPath: disposableDir.path), "Unprotected workspace should be cleared")

        Files.releaseWorkspace(protectedDir)
        try await FileActions.clearTemporaryFiles()
        XCTAssertFalse(Files.fm.fileExists(atPath: protectedDir.path), "Released workspace should now be cleared")
    }

    func testArchiveRefCleansUpTemporaryWorkspaceOnDeinit() throws {
        let tempDir = try Files.workspace()
        let zipURL = tempDir.appendingPathComponent("sample.zip")
        try Data().write(to: zipURL)
        var ref: ArchiveRef? = ArchiveRef(url: zipURL, parent: .appFiles, temporaryWorkspace: tempDir)
        XCTAssertTrue(Files.isProtectedWorkspace(tempDir))
        _ = ref
        ref = nil
        XCTAssertFalse(Files.isProtectedWorkspace(tempDir))
        XCTAssertFalse(Files.fm.fileExists(atPath: tempDir.path))
    }

    func testPaneSpotAndScanReportNormalizeSymlinkPrefixes() throws {
        let base = try Files.workspace()
        defer { try? Files.fm.removeItem(at: base) }
        let realRoot = base.appendingPathComponent("RealRoot")
        let nested = realRoot.appendingPathComponent("Sub/Leaf")
        try Files.fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("same-bytes".utf8).write(to: realRoot.appendingPathComponent("a.bin"))
        try Data("same-bytes".utf8).write(to: nested.appendingPathComponent("b.bin"))
        let aliasRoot = base.appendingPathComponent("AliasRoot")
        try Files.fm.createSymbolicLink(at: aliasRoot, withDestinationURL: realRoot)

        // PaneSpot must handle mixed symlinked and canonical URLs without off-by-one components.
        XCTAssertEqual(PaneSpot.path(from: aliasRoot, to: nested), ["Sub", "Leaf"])
        XCTAssertEqual(PaneSpot.path(from: realRoot, to: aliasRoot.appendingPathComponent("Sub/Leaf")), ["Sub", "Leaf"])

        // ScanReport via symlinked root must resolve relative paths and detect duplicates cleanly.
        let root = ScanRoot(label: "Alias", url: aliasRoot)
        let report = try ScanReport.scan([root])
        XCTAssertEqual(report.groups.count, 1)
        let paths = Set(report.groups[0])
        XCTAssertEqual(paths, ["Alias/a.bin", "Alias/Sub/Leaf/b.bin"])
    }

    func testCopyTreeSkipsSymlinksAndStagingArtifacts() throws {
        let base = try Files.workspace()
        defer { try? Files.fm.removeItem(at: base) }
        let src = base.appendingPathComponent("src")
        let dst = base.appendingPathComponent("dst")
        try Files.fm.createDirectory(at: src, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: src.appendingPathComponent("good.txt"))
        try Data("temp".utf8).write(to: src.appendingPathComponent(".NX-staging.tmp"))
        try Files.fm.createSymbolicLink(at: src.appendingPathComponent("loop"), withDestinationURL: src)

        try Files.copyTree(src, to: dst)
        XCTAssertTrue(Files.fm.fileExists(atPath: dst.appendingPathComponent("good.txt").path))
        XCTAssertFalse(Files.fm.fileExists(atPath: dst.appendingPathComponent(".NX-staging.tmp").path))
        XCTAssertFalse(Files.fm.fileExists(atPath: dst.appendingPathComponent("loop").path))
    }

    func testPlainTextSavePreservesPOSIXPermissions() throws {
        let base = try Files.workspace()
        defer { try? Files.fm.removeItem(at: base) }
        let script = base.appendingPathComponent("run.sh")
        try Data("#!/bin/sh\necho hi\n".utf8).write(to: script)
        try Files.fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let doc = try PlainTextFile.load(script)
        _ = try PlainTextFile.save("#!/bin/sh\necho updated\n", to: script, document: doc)
        let attrs = try Files.fm.attributesOfItem(atPath: script.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms.map { $0 & 0o777 }, 0o755)
    }

    private func makeTar(_ entries: [(String, Data)]) -> Data {
        var out = Data()
        for (name, body) in entries {
            var header = Data(count: 512)
            func put(_ text: String, at offset: Int) {
                let bytes = Array(text.utf8)
                header.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
            }
            put(name, at: 0)
            put("0000644\0", at: 100)
            put("0000000\0", at: 108)
            put("0000000\0", at: 116)
            put(String(format: "%011o\0", body.count), at: 124)
            put("00000000000\0", at: 136)
            put("        ", at: 148)
            header[156] = UInt8(ascii: "0")
            put("ustar\0", at: 257)
            put("00", at: 263)
            let sum = header.reduce(0) { $0 + Int($1) }
            put(String(format: "%06o\0 ", sum), at: 148)
            out.append(header)
            out.append(body)
            let pad = (512 - (body.count % 512)) % 512
            if pad > 0 { out.append(Data(count: pad)) }
        }
        out.append(Data(count: 1024))
        return out
    }

    func testArchiveUnpackThrowsFriendlyErrorOnCaseCollision() throws {
        let base = try Files.workspace()
        defer { try? Files.fm.removeItem(at: base) }
        let tarURL = base.appendingPathComponent("collide.tar")
        try makeTar([("dir/Readme.txt", Data("A".utf8)), ("dir/readme.txt", Data("B".utf8))]).write(to: tarURL)

        let ref = ArchiveRef(url: tarURL, parent: .local(base))
        let top = ArchiveTools.children(of: "", in: try ref.items())
        let dirEntry = try XCTUnwrap(top.first(where: { $0.name == "dir" && $0.isFolder }))
        let outDir = base.appendingPathComponent("out")
        try Files.fm.createDirectory(at: outDir, withIntermediateDirectories: true)

        XCTAssertThrowsError(try ArchiveTools.unpack(dirEntry, from: ref, into: outDir)) { error in
            XCTAssertTrue(error is ExplorerError, "Expected ExplorerError, got \(error)")
            XCTAssertTrue(error.localizedDescription.contains("conflicting"))
        }
    }

    @MainActor func testSavedSharesDeduplicateCaseInsensitively() {
        let a = SavedShare(host: "Workstation.Local", share: "Docs", user: "Amine")
        let b = SavedShare(host: "workstation.local", share: "DOCS", user: "amine")
        XCTAssertEqual(a.id, b.id)
        defer {
            SavedShares.shared.forget(a)
            SavedShares.shared.forget(b)
        }
        _ = SavedShares.shared.remember(a, password: "p1")
        _ = SavedShares.shared.remember(b, password: "p2")
        let matches = SavedShares.shared.all.filter { $0.id == a.id }
        XCTAssertEqual(matches.count, 1)
    }

    @MainActor func testFavoriteLocationsDeduplicateFolderByCanonicalPath() throws {
        let base = try Files.workspace()
        defer { try? Files.fm.removeItem(at: base) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let favorites = FavoriteLocations(defaults: defaults)
        let pane = Pane(label: suite)
        let grant = FolderGrant(base)
        pane.location = .folder(grant, base)

        try favorites.add(from: pane)
        // A second add generates fresh bookmark bytes; canonical pathKey must prevent duplicate entries.
        try favorites.add(from: pane)
        XCTAssertEqual(favorites.items.count, 1)
    }

    @MainActor func testDeleteTargetsOnlyIncludesVisibleFilteredRows() {
        let pane = Pane(label: "FilteredDelete-" + UUID().uuidString)
        let a = Entry(id: "alpha.txt", name: "alpha.txt", isFolder: false, bytes: 1, date: nil)
        let b = Entry(id: "beta.txt", name: "beta.txt", isFolder: false, bytes: 1, date: nil)
        pane.rows = [a, b]
        pane.marked = ["alpha.txt", "beta.txt"]
        pane.query = "alpha"

        let targets = pane.deleteTargets(forContextRow: nil)
        XCTAssertEqual(targets.map(\.id), ["alpha.txt"], "Hidden filtered rows must not be deleted by Delete selected")
    }

    // MARK: - OpenSCAD Evaluator, Memory Leak, Customizer & Geometry

    func testSCADEvaluatorReleasesAllEnvironmentsAfterEvaluation() throws {
        let before = SCADDocument.liveEnvCountForTesting
        let source = """
        function double(x) = x * 2;
        function fact(n) = n <= 1 ? 1 : n * fact(n - 1);
        module stack(n) {
            function step(i) = i * 3;
            for (i = [0:n]) translate([step(i), 0, 0]) children();
        }
        stack(2) cube([double(1), fact(3), 2]);
        """
        _ = try SCADDocument.evaluate(source: source, folder: nil)
        XCTAssertEqual(SCADDocument.liveEnvCountForTesting, before, "SCADEnv ↔ closure retain cycle leaked environments")
    }

    func testSCADDifferenceGroupsForLoopAndBlockAsFirstChild() throws {
        let loopSource = """
        difference() {
            for (x = [0, 12]) translate([x, 0, 0]) cube([10, 10, 4]);
            translate([2, 2, -1]) cube([2, 2, 6]);
        }
        """
        let loopOut = try SCADDocument.evaluate(source: loopSource, folder: nil)
        XCTAssertEqual(loopOut.model.extent.high.x - loopOut.model.extent.low.x, 22.0, accuracy: 0.1,
                       "Both cubes from for() must be kept as the base of difference()")

        let blockSource = """
        difference() {
            {
                cube([10, 10, 4]);
                translate([12, 0, 0]) cube([10, 10, 4]);
            }
            translate([2, 2, -1]) cube([2, 2, 6]);
        }
        """
        let blockOut = try SCADDocument.evaluate(source: blockSource, folder: nil)
        XCTAssertEqual(blockOut.model.extent.high.x - blockOut.model.extent.low.x, 22.0, accuracy: 0.1,
                       "Both cubes inside { ... } must be kept as the base of difference()")
    }

    func testSCADChildrenPropagatesDynamicDollarVariables() throws {
        let source = """
        module with_size() {
            $custom_w = 18;
            children();
        }
        with_size() cube([$custom_w, 4, 2]);
        """
        let out = try SCADDocument.evaluate(source: source, folder: nil)
        XCTAssertEqual(out.model.extent.high.x - out.model.extent.low.x, 18.0, accuracy: 0.05)
    }

    func testSCADPowerPrecedenceAndPositionalCylinderAndExtrude() throws {
        // -2^2 must be -4 (so 10 + -2^2 == 6), and 2^-1 == 0.5 (so 4 * 2^-1 == 2).
        let powSource = "cube([10 + -2^2, 4 * 2^-1, (-2)^2]);"
        let powOut = try SCADDocument.evaluate(source: powSource, folder: nil)
        XCTAssertEqual(powOut.model.extent.high.x - powOut.model.extent.low.x, 6.0, accuracy: 0.05)
        XCTAssertEqual(powOut.model.extent.high.y - powOut.model.extent.low.y, 2.0, accuracy: 0.05)
        XCTAssertEqual(powOut.model.extent.high.z - powOut.model.extent.low.z, 4.0, accuracy: 0.05)

        // cylinder(10, 5, true) must be a centered r=5 cylinder (Z from -5 to +5, X span 10).
        let cylOut = try SCADDocument.evaluate(source: "cylinder(10, 5, true, $fn = 32);", folder: nil)
        XCTAssertEqual(cylOut.model.extent.low.z, -5.0, accuracy: 0.05)
        XCTAssertEqual(cylOut.model.extent.high.z, 5.0, accuracy: 0.05)
        XCTAssertEqual(cylOut.model.extent.high.x - cylOut.model.extent.low.x, 10.0, accuracy: 0.15)

        // 2D translate with non-zero Z must stay extrudable as 2D.
        let z2DOut = try SCADDocument.evaluate(source: "linear_extrude(4, true) translate([3, 0, 9]) square([6, 6]);", folder: nil)
        XCTAssertEqual(z2DOut.model.extent.low.z, -2.0, accuracy: 0.05)
        XCTAssertEqual(z2DOut.model.extent.high.z, 2.0, accuracy: 0.05)
        XCTAssertEqual(z2DOut.model.extent.low.x, 3.0, accuracy: 0.05)
    }

    func testSCADCustomizerSkipsComputedAssignmentsRejectsInfAndDeduplicates() {
        let source = """
        width = 20; // [10:50]
        half_w = width / 2;
        height = 30; // [5:100]
        bad_slider = 10; // [0:inf]
        width = 40; // [10:80]
        cube([width, half_w, height]);
        """
        let params = SCADDocument.parseParameters(in: source)
        XCTAssertEqual(params.map(\.name), ["width", "height", "bad_slider"])
        XCTAssertEqual(params[0].defaultValue, .number(40))
        XCTAssertEqual(params[0].control, .slider(min: 10, step: 1, max: 80))
        XCTAssertEqual(params[2].control, .number, "Non-finite slider bounds must fall back to numeric input")
    }

    func testSCADSTLExportEvaluatesWithPreviewFalseAndRespectsCancellationToken() throws {
        let dir = try Files.workspace()
        defer { try? Files.fm.removeItem(at: dir) }
        let source = "cube([$preview ? 10 : 25, 4, 4]);"
        let previewOut = try SCADDocument.evaluate(source: source, folder: dir)
        XCTAssertEqual(previewOut.model.extent.high.x - previewOut.model.extent.low.x, 10.0, accuracy: 0.05)

        let stlURL = dir.appendingPathComponent("preview_check.stl")
        try SCADDocument.export(previewOut, format: .stl, to: stlURL)
        let floats = try STLReader.read(try Data(contentsOf: stlURL))
        var maxX: Float = -.greatestFiniteMagnitude
        var minX: Float = .greatestFiniteMagnitude
        var i = 0
        while i < floats.count {
            minX = min(minX, floats[i])
            maxX = max(maxX, floats[i])
            i += 3
        }
        XCTAssertEqual(Double(maxX - minX), 25.0, accuracy: 0.05, "Exported STL must evaluate with $preview = false")

        let cancel = try CADCancellation()
        cancel.cancel()
        let cancelledURL = dir.appendingPathComponent("cancelled.stl")
        XCTAssertThrowsError(try SCADDocument.writeBinarySTL(previewOut.model, to: cancelledURL, cancellation: cancel)) { error in
            XCTAssertTrue(error is CancellationError)
        }
    }

    // MARK: - DXF Normal & CR-Only Line Endings

    func testDXFNormalChecksTag230AndReaderParsesCROnlyLines() throws {
        let entity = DXFEntity(type: "CIRCLE", tags: [DXFTag(code: 230, value: .number(-1))])
        XCTAssertEqual(entity.normal().z, -1, accuracy: 1e-6)

        let crDXF = [
            "0", "SECTION",
            "2", "ENTITIES",
            "0", "LINE",
            "10", "0", "20", "0", "11", "10", "21", "5",
            "0", "ENDSEC",
            "0", "EOF"
        ].joined(separator: "\r") + "\r"
        let tags = try DXFReader.tags(from: Data(crDXF.utf8))
        let doc = DXFDocument(tags)
        XCTAssertEqual(doc.model.count, 1)
        XCTAssertEqual(doc.model[0].type, "LINE")
        XCTAssertEqual(doc.model[0].double(11), 10, accuracy: 1e-6)
        XCTAssertEqual(doc.model[0].double(21), 5, accuracy: 1e-6)
    }
}
