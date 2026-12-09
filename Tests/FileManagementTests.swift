import Citadel
import Darwin
import XCTest
@testable import Newexplorer

final class FileManagementTests: XCTestCase {
    func testSFTPLoopbackRoundTripAndCollision() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["NX_SFTP_PORT"].flatMap(Int.init), let key = env["NX_SFTP_KEY"] else {
            throw XCTSkip("Requires the loopback SFTP fixture from Scripts/sftp_test_server.py")
        }
        let client = try await SFTPFiles.connect(host: "127.0.0.1", port: port, user: "fixture", password: "simulator-only", publicKey: key)
        do {
            let sftp = try await client.openSFTP()
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let source = dir.appendingPathComponent(UUID().uuidString + ".bin")
            let bytes = Data((0..<75001).map { UInt8(truncatingIfNeeded: $0) })
            try bytes.write(to: source)
            try await SFTPFiles.upload(source, to: sftp, directory: "/")
            try Data("replacement".utf8).write(to: source)
            do {
                try await SFTPFiles.upload(source, to: sftp, directory: "/")
                XCTFail("An existing remote file was overwritten")
            } catch {}
            let files = try await sftp.listDirectory(atPath: "/").flatMap(\.components)
            XCTAssertTrue(files.contains { $0.filename == source.lastPathComponent })
            let name = try await SFTPFiles.download(sftp, name: source.lastPathComponent, path: "/" + source.lastPathComponent, into: dir)
            XCTAssertNotEqual(name, source.lastPathComponent)
            XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(name)), bytes)
        } catch { try? await client.close(); throw error }
        try await client.close()
    }

    func testEncryptedArchivesVerifyPasswordBeforePublishing() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cases = [
            ("sample.7z", "sample.txt", "N3q8ryccAARTzkldoAAAAAAAAAAvAAAAAAAAAMzm9TsEqWh5jO+EpvjJvdSqLusuJVytChwyispabVfvHVznVWEWWH8beUyq3hCUKZeQYiwJTSyKBqW4BtF0L/9za9UsIRNE7mncfWDiAU0DIU6C9Ky9XzMbq1iz3oBOInvzpWxlf9b/LiYSao5kNy6PsEnG4z8DKUzE9J/taRC4F2BEAzLVj11OMwqu7/MmCkndXaiK4jyRPQUYNfg2+t37wg7UFwYgAQmAgAAHCwEAASQG8QcBElMPooBbtfv3GvAGik/oDmdS2AxyCgFvkI9XAAA="),
            ("sample.zip", "sample.txt", "UEsDBAoACQAAAFtofV1NiZv6KAAAABwAAAAKABwAc2FtcGxlLnR4dFVUCQADbRQMa20UDGt1eAsAAQToAwAABOgDAACgEmYG0TF/ETwg3+jg6z68l8CCK+gprzhbn18QSv9W97X8CutvU8K8UEsHCE2Jm/ooAAAAHAAAAFBLAQIeAwoACQAAAFtofV1NiZv6KAAAABwAAAAKABgAAAAAAAEAAACkgQAAAABzYW1wbGUudHh0VVQFAANtFAxrdXgLAAEE6AMAAAToAwAAUEsFBgAAAAABAAEAUAAAAHwAAAAAAA=="),
            ("unicode.zip", "café™.txt", "UEsDBAoACQgAADKYfV1NiZv6KAAAABwAAAAMABwAY2Fmw6nihKIudHh0VVQJAAOQdgxrkHYMa3V4CwABBOkDAAAE6QMAAKbdgyzYC7485km2Hq2UdtOwWKIVqL8CASBvcdRAsNCYXo43fI8/TZpQSwcITYmb+igAAAAcAAAAUEsBAh4DCgAJCAAAMph9XU2Jm/ooAAAAHAAAAAwAGAAAAAAAAQAAAKSBAAAAAGNhZsOp4oSiLnR4dFVUBQADkHYMa3V4CwABBOkDAAAE6QMAAFBLBQYAAAAAAQABAFIAAAB+AAAAAAA=")
        ]
        for (name, inner, fixture) in cases {
            let input = directory.appendingPathComponent(name)
            try XCTUnwrap(Data(base64Encoded: fixture)).write(to: input)
            _ = setlocale(LC_CTYPE, "C")
            XCTAssertThrowsError(try ArchiveTools.extract(input, password: "wrong"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: input.path + " - extracted"))
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasPrefix(".NX-") })
            _ = setlocale(LC_CTYPE, "C")
            let output = try ArchiveTools.extract(input, password: "fox")
            XCTAssertEqual(try String(contentsOf: output.appendingPathComponent(inner), encoding: .utf8), "NewExplorer archive fixture\n")
        }
    }

    func testRARWithUnicodePathsBrowsesUnpacksAndExtractsInCLocale() async throws {
        let base = try Files.workspace()
        defer { try? Files.fm.removeItem(at: base) }
        let fixture = "UmFyIRoHAQDFGjMyAwEAAFhXpJlRAgIQBBAgRqrvzgAARFN1cGVyIE1hcmlvIE1ha2Vy4oSiIDIvU3VwZXIgTWFyaW8gTWFrZXLihKIgMiBbMDEwMDlCOTAwMDZEQzAwMF0ubnNwTlNQLVJPTS1GSVhUVVJFCnuvpwk5AgINBA0g8RrTqQAALFN1cGVyIE1hcmlvIE1ha2Vy4oSiIDIvUmVhZG1lIOKAlCBSb21zaW0udHh0Um9tc2ltIG5vdGVzChmyOjUDBQAA"
        let rar = base.appendingPathComponent("SuperMarioMaker2-BASE-NSP-Romsim.com.rar")
        try XCTUnwrap(Data(base64Encoded: fixture)).write(to: rar)

        // Simulate iOS SpringBoard's default ASCII "C" locale when tapping a RAR archive to browse it.
        _ = setlocale(LC_CTYPE, "C")
        let ref = ArchiveRef(url: rar, parent: .local(base))
        let top = try await Directory.list(.archive(ref, ""))
        XCTAssertEqual(top.map(\.name), ["Super Mario Maker™ 2"])
        XCTAssertEqual(top.first?.isFolder, true)

        let innerFolder = "Super Mario Maker™ 2"
        let nspName = "Super Mario Maker™ 2 [01009B90006DC000].nsp"
        let readmeName = "Readme — Romsim.txt"
        let inside = try await Directory.list(.archive(ref, innerFolder))
        XCTAssertEqual(Set(inside.map(\.name)), [nspName, readmeName])

        // Selective Copy -> Paste unpacks the chosen non-ASCII entry in a single pass.
        _ = setlocale(LC_CTYPE, "C")
        let unpackedDir = base.appendingPathComponent("Unpacked")
        try Files.fm.createDirectory(at: unpackedDir, withIntermediateDirectories: false)
        let nspEntry = try XCTUnwrap(inside.first { $0.name == nspName })
        try await Transfer.copy(nspEntry, from: .archive(ref, innerFolder), to: .local(unpackedDir))
        XCTAssertEqual(try Data(contentsOf: unpackedDir.appendingPathComponent(nspName)), Data("NSP-ROM-FIXTURE\n".utf8))

        // Extract here streams the full RAR archive and leaves no staging folder behind.
        _ = setlocale(LC_CTYPE, "C")
        let extracted = try ArchiveTools.extract(rar)
        XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent(innerFolder).appendingPathComponent(nspName)),
                       Data("NSP-ROM-FIXTURE\n".utf8))
        XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent(innerFolder).appendingPathComponent(readmeName)),
                       Data("Romsim notes\n".utf8))
        XCTAssertFalse(try Files.fm.contentsOfDirectory(atPath: base.path).contains { $0.hasPrefix(".NX-") })
    }

    @MainActor func testFavoritesPersistAcrossPanesAndCanBeRemoved() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let favorites = FavoriteLocations(defaults: defaults)
        let pane = Pane(label: suite)
        try favorites.add(from: pane)
        try favorites.add(from: pane)
        XCTAssertEqual(favorites.items.count, 1)
        let reloaded = FavoriteLocations(defaults: defaults)
        let entry = try XCTUnwrap(reloaded.items.first)
        XCTAssertEqual(entry.spot.kind, .appFiles)
        reloaded.remove(entry)
        XCTAssertTrue(FavoriteLocations(defaults: defaults).items.isEmpty)
    }

    @MainActor func testAdditionalTabsRestoreAndCloseIndependently() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let tabs = ExtraTabs(defaults: defaults)
        let first = tabs.add()
        let second = tabs.add()
        tabs.remove(first.index)
        XCTAssertEqual(ExtraTabs(defaults: defaults).entries.map(\.index), [second.index])
    }

    // Every queued job reports exactly once (Build 42 contract): a removed job at once, as cancelled and
    // without copying; the others in queue order, after copying. The test waits for all three reports
    // before it returns, so no callback or queued copy outlives it and lands in a later test.
    @MainActor func testTransferQueueCopiesInOrderAndRemovesPendingJob() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let output = folder.appendingPathComponent("output")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let center = TransferCenter()
        let names = ["first", "removed", "last"]
        var reports: [(name: String, report: TransferCenter.Report)] = []
        var reported: [String: XCTestExpectation] = [:]
        for name in names {
            let url = folder.appendingPathComponent(name)
            try Data(name.utf8).write(to: url)
            let done = expectation(description: "\(name) reported")
            reported[name] = done
            center.start([Incoming.entry(for: url)], from: .selectedFiles([FolderGrant(url)]), to: .folder(FolderGrant(output), output), move: false) { report in
                reports.append((name, report))
                done.fulfill()
            }
        }
        XCTAssertTrue(center.running)
        XCTAssertEqual(center.waiting.count, 2)
        center.removeWaiting(try XCTUnwrap(center.waiting.first).id)
        XCTAssertEqual(center.waiting.count, 1)
        XCTAssertEqual(reports.map { $0.name }, ["removed"], "A removed job reports immediately, before any copy finishes")
        let order = ["removed", "first", "last"].compactMap { reported[$0] }
        XCTAssertEqual(order.count, 3)
        await fulfillment(of: order, timeout: 10, enforceOrder: true)
        XCTAssertEqual(reports.map { $0.name }, ["removed", "first", "last"])
        let removed = try XCTUnwrap(reports.first(where: { $0.name == "removed" })?.report)
        XCTAssertTrue(removed.cancelled)
        XCTAssertEqual(removed.done, 0)
        XCTAssertEqual(removed.finished, 0)
        XCTAssertNil(removed.failure)
        for name in ["first", "last"] {
            let report = try XCTUnwrap(reports.first(where: { $0.name == name })?.report)
            XCTAssertEqual(report.done, 1, name)
            XCTAssertEqual(report.finished, 1, name)
            XCTAssertFalse(report.cancelled, name)
            XCTAssertFalse(report.stopped, name)
            XCTAssertNil(report.failure, name)
            XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent(name)), Data(name.utf8))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.appendingPathComponent("removed").path))
        XCTAssertFalse(center.running)
        XCTAssertTrue(center.waiting.isEmpty)
    }
}
