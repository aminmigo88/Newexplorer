import Citadel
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
        for (name, fixture) in [("sample.7z", "N3q8ryccAARTzkldoAAAAAAAAAAvAAAAAAAAAMzm9TsEqWh5jO+EpvjJvdSqLusuJVytChwyispabVfvHVznVWEWWH8beUyq3hCUKZeQYiwJTSyKBqW4BtF0L/9za9UsIRNE7mncfWDiAU0DIU6C9Ky9XzMbq1iz3oBOInvzpWxlf9b/LiYSao5kNy6PsEnG4z8DKUzE9J/taRC4F2BEAzLVj11OMwqu7/MmCkndXaiK4jyRPQUYNfg2+t37wg7UFwYgAQmAgAAHCwEAASQG8QcBElMPooBbtfv3GvAGik/oDmdS2AxyCgFvkI9XAAA="), ("sample.zip", "UEsDBAoACQAAAFtofV1NiZv6KAAAABwAAAAKABwAc2FtcGxlLnR4dFVUCQADbRQMa20UDGt1eAsAAQToAwAABOgDAACgEmYG0TF/ETwg3+jg6z68l8CCK+gprzhbn18QSv9W97X8CutvU8K8UEsHCE2Jm/ooAAAAHAAAAFBLAQIeAwoACQAAAFtofV1NiZv6KAAAABwAAAAKABgAAAAAAAEAAACkgQAAAABzYW1wbGUudHh0VVQFAANtFAxrdXgLAAEE6AMAAAToAwAAUEsFBgAAAAABAAEAUAAAAHwAAAAAAA==")] {
            let input = directory.appendingPathComponent(name)
            try XCTUnwrap(Data(base64Encoded: fixture)).write(to: input)
            XCTAssertThrowsError(try ArchiveTools.extract(input, password: "wrong"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: input.path + " - extracted"))
            let output = try ArchiveTools.extract(input, password: "fox")
            XCTAssertEqual(try String(contentsOf: output.appendingPathComponent("sample.txt"), encoding: .utf8), "NewExplorer archive fixture\n")
        }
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

    @MainActor func testTransferQueueCopiesInOrderAndRemovesPendingJob() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let output = folder.appendingPathComponent("output")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let center = TransferCenter()
        var copied: [String] = []
        let complete = expectation(description: "Both transfers finished")
        complete.expectedFulfillmentCount = 2
        for name in ["first", "removed", "last"] {
            let url = folder.appendingPathComponent(name)
            try Data(name.utf8).write(to: url)
            center.start([Incoming.entry(for: url)], from: .selectedFiles([FolderGrant(url)]), to: .folder(FolderGrant(output), output), move: false) { report in
                XCTAssertEqual(report.done, 1)
                copied.append(name)
                complete.fulfill()
            }
        }
        XCTAssertEqual(center.waiting.count, 2)
        center.removeWaiting(try XCTUnwrap(center.waiting.first).id)
        await fulfillment(of: [complete], timeout: 10)
        XCTAssertEqual(copied, ["first", "last"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.appendingPathComponent("removed").path))
    }
}
