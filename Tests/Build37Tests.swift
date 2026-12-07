import CryptoKit
import Foundation
import XCTest
@testable import Newexplorer

final class Build37Tests: XCTestCase {
    private func sha256Hex(of url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func writeRandomFile(at url: URL, bytes: Int) throws -> String {
        var data = Data(count: bytes)
        data.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var state: UInt64 = 0x9E37_79B9_7F4A_7C15 ^ UInt64(bytes)
            for i in 0..<bytes {
                state ^= state << 13
                state ^= state >> 7
                state ^= state << 17
                ptr[i] = UInt8(truncatingIfNeeded: state)
            }
        }
        try data.write(to: url, options: .atomic)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - 1. URL Normalization & Path Helpers

    func testWebDAVURLNormalizationAndPathHelpers() throws {
        let bare = try WebDAVSession.canonicalBaseURL("192.168.1.50:8088/")
        XCTAssertEqual(bare.string, "http://192.168.1.50:8088")
        XCTAssertEqual(bare.url.scheme, "http")
        XCTAssertEqual(bare.url.port, 8088)

        let httpsSub = try WebDAVSession.canonicalBaseURL("  HTTPS://nas.local/remote.php/dav/files/amine/// ")
        XCTAssertEqual(httpsSub.string, "https://nas.local/remote.php/dav/files/amine")
        XCTAssertEqual(httpsSub.url.scheme, "https")

        XCTAssertThrowsError(try WebDAVSession.canonicalBaseURL("ftp://192.168.1.50/share"))
        XCTAssertThrowsError(try WebDAVSession.canonicalBaseURL("   "))

        XCTAssertEqual(WebDAVSession.normalizePath(""), "/")
        XCTAssertEqual(WebDAVSession.normalizePath("///Projects//Sub/"), "/Projects/Sub")
        XCTAssertTrue(WebDAVSession.samePath("/Projects/Sub/", "/Projects/Sub"))
        XCTAssertTrue(WebDAVSession.isInside("/Projects/Sub/a.txt", "/Projects"))
        XCTAssertFalse(WebDAVSession.isInside("/Projects2/a.txt", "/Projects"))
        XCTAssertFalse(WebDAVSession.isInside("/Projects", "/Projects"))
    }

    // MARK: - 2. RFC 4918 WebDAV XML Multistatus Parser

    func testWebDAVXMLParserMultistatusEdgeCases() throws {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
          <D:response>
            <D:href>/dav/files/amine/Docs/</D:href>
            <D:propstat>
              <D:prop>
                <D:resourcetype><D:collection/></D:resourcetype>
                <D:displayname>Docs</D:displayname>
              </D:prop>
              <D:status>HTTP/1.1 200 OK</D:status>
            </D:propstat>
          </D:response>
          <D:response>
            <D:href>/dav/files/amine/Docs/Sub%20Folder/</D:href>
            <D:propstat>
              <D:prop>
                <D:resourcetype><D:collection/></D:resourcetype>
                <D:getlastmodified>Mon, 07 Dec 2026 10:15:30 GMT</D:getlastmodified>
              </D:prop>
              <D:status>HTTP/1.1 200 OK</D:status>
            </D:propstat>
            <D:propstat>
              <D:prop>
                <D:getcontentlength>999999</D:getcontentlength>
              </D:prop>
              <D:status>HTTP/1.1 404 Not Found</D:status>
            </D:propstat>
          </D:response>
          <d:response xmlns:d="DAV:">
            <d:href>/dav/files/amine/Docs/caf%C3%A9%20r%C3%A9sum%C3%A9.pdf</d:href>
            <d:propstat>
              <d:prop>
                <d:getcontentlength>4096</d:getcontentlength>
                <d:getlastmodified>2026-12-07T12:30:00Z</d:getlastmodified>
                <d:resourcetype/>
              </d:prop>
              <d:status>HTTP/1.1 200 OK</d:status>
            </d:propstat>
          </d:response>
          <D:response>
            <D:href>/dav/files/amine/Docs/.NX-put-temp</D:href>
            <D:propstat>
              <D:prop>
                <D:getcontentlength>12</D:getcontentlength>
                <D:resourcetype/>
              </D:prop>
              <D:status>HTTP/1.1 200 OK</D:status>
            </D:propstat>
          </D:response>
        </D:multistatus>
        """

        let entries = try WebDAVXMLParser.parse(
            data: Data(xml.utf8),
            requestedPath: "/Docs",
            basePath: "/dav/files/amine"
        )
        XCTAssertEqual(entries.count, 2)

        let byName = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0) })
        let sub = try XCTUnwrap(byName["Sub Folder"])
        XCTAssertTrue(sub.isFolder)
        XCTAssertNil(sub.bytes)
        XCTAssertNotNil(sub.date)

        let pdf = try XCTUnwrap(byName["café résumé.pdf"])
        XCTAssertFalse(pdf.isFolder)
        XCTAssertEqual(pdf.bytes, 4096)
        XCTAssertNotNil(pdf.date)
        XCTAssertNil(byName[".NX-put-temp"])
    }

    // MARK: - 3. Settings & Speed Report Formatting

    @MainActor func testWebDAVSettingsAndSpeedReportFormatting() throws {
        let suite = "Build37Settings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = WebDAVSettings(defaults: defaults)
        XCTAssertEqual(settings.mode, .auto)
        settings.mode = .standard
        XCTAssertEqual(WebDAVSettings.currentMode(defaults: defaults), .standard)
        let reloaded = WebDAVSettings(defaults: defaults)
        XCTAssertEqual(reloaded.mode, .standard)

        let caps = WebDAVCapabilities(
            isCompanion: true,
            companionVersion: "0.20.37",
            maxStreams: 4,
            chunkSize: 4 * 1024 * 1024,
            supportsFastList: true,
            supportsRangeDownload: true,
            supportsChunkedUpload: true,
            supportsSearch: true,
            supportsMeasure: true,
            supportsSHA256: true
        )
        let bench = WebDAVBenchmarkResult(
            bytes: 32 * 1024 * 1024,
            uploadSeconds: 0.4,
            downloadSeconds: 0.25,
            mode: .auto,
            usedCompanionFast: true,
            diagnostics: "Upload: engine=webdav-companion (4 streams, 8 chunks)\nDownload: engine=webdav-companion (4 streams, 8 chunks)"
        )
        let report = WebDAVSpeedSheet.formattedReport(
            serverName: "WinPC",
            folder: "/Shared",
            sizeMiB: 32,
            capabilities: caps,
            result: bench,
            lanResult: "Send 95 MB/s · Receive 110 MB/s",
            version: "0.20.37"
        )
        XCTAssertTrue(report.contains("Newexplorer v0.20.37 WebDAV Speed Report"))
        XCTAssertTrue(report.contains("Fast Companion (parallel)"))
        XCTAssertTrue(report.contains("SHA-256 verified"))
        XCTAssertTrue(report.contains("Send 95 MB/s"))
    }

    // MARK: - 4. Saved WebDAV Server Store Persistence & Matching

    @MainActor func testSavedWebDAVServersPersistenceAndMatching() throws {
        let suite = "Build37SavedWebDAV.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SavedWebDAVServers(defaults: defaults)
        let server = SavedWebDAVServer(
            urlString: "http://192.168.1.99:8088",
            authKind: .token,
            username: "",
            displayName: "Desktop Companion",
            pinnedCertSHA256: nil,
            isCompanion: true
        )
        defer { store.forget(server) }

        let stored = store.remember(server, auth: .token("secret-token-37"))
        XCTAssertEqual(store.all.count, 1)
        XCTAssertEqual(store.all.first?.title, "Desktop Companion")

        let reloaded = SavedWebDAVServers(defaults: defaults)
        XCTAssertEqual(reloaded.all.first?.id, server.id)
        if stored {
            XCTAssertEqual(reloaded.auth(for: server), .token("secret-token-37"))
        }

        let anon = SavedWebDAVServer(
            urlString: "http://192.168.1.100:8088",
            authKind: .none,
            username: "",
            displayName: "Open DAV",
            pinnedCertSHA256: nil,
            isCompanion: false
        )
        defer { store.forget(anon) }
        reloaded.remember(anon, auth: WebDAVAuth.none)
        XCTAssertEqual(reloaded.auth(for: anon), WebDAVAuth.none)

        reloaded.forget(server)
        reloaded.forget(anon)
        XCTAssertTrue(SavedWebDAVServers(defaults: defaults).all.isEmpty)
    }

    // MARK: - 5. Live Loopback Companion & Standard WebDAV End-to-End Integration

    @MainActor func testWebDAVLiveCompanionFastAndStandardModeEndToEnd() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["NX_WEBDAV_PORT"].flatMap(Int.init),
              let token = env["NX_WEBDAV_TOKEN"], !token.isEmpty else {
            throw XCTSkip("Requires the loopback newexplorer-companion fixture (NX_WEBDAV_PORT / NX_WEBDAV_TOKEN)")
        }

        let baseURL = "http://127.0.0.1:\(port)"
        let savedMode = WebDAVSettings.shared.mode
        defer { WebDAVSettings.shared.mode = savedMode }

        // 1. Wrong token MUST be rejected with HTTP 401.
        do {
            _ = try await WebDAVSession.connect(url: baseURL, auth: .token("WRONG-TOKEN"))
            XCTFail("Expected wrong token to fail authentication")
        } catch {
            XCTAssertTrue(error.localizedDescription.localizedCaseInsensitiveContains("auth")
                          || error.localizedDescription.localizedCaseInsensitiveContains("401"))
        }

        // 2. Connect with valid token & verify automatic Companion capability detection.
        let session = try await WebDAVSession.connect(url: baseURL, auth: .token(token), displayName: "Loopback Companion")
        defer { session.disconnect() }

        XCTAssertTrue(session.capabilities.isCompanion)
        XCTAssertEqual(session.capabilities.maxStreams, 4)
        XCTAssertTrue(session.capabilities.supportsFastList)
        XCTAssertTrue(session.capabilities.supportsRangeDownload)
        XCTAssertTrue(session.capabilities.supportsChunkedUpload)
        XCTAssertTrue(session.capabilities.supportsSearch)
        XCTAssertTrue(session.capabilities.supportsMeasure)
        XCTAssertTrue(session.capabilities.supportsSHA256)

        // 3. Location model, breadcrumbs, navigation keys, SendRule.
        let rootLoc = Location.webdav(session, "/")
        let runFolderName = "Run-\(UUID().uuidString.prefix(8))"
        let subLoc = rootLoc.subdirectory(runFolderName)
        XCTAssertEqual(rootLoc.title, "Loopback Companion")
        XCTAssertEqual(subLoc.title, runFolderName)
        XCTAssertEqual(subLoc.symbol, "bolt.horizontal.circle")
        XCTAssertEqual(subLoc.parent?.navigationKey, rootLoc.navigationKey)
        XCTAssertEqual(subLoc.childRowID(inside: rootLoc), runFolderName)
        XCTAssertEqual(subLoc.crumbs.map(\.title), ["Loopback Companion", runFolderName])
        XCTAssertFalse(SendRule.allows(subLoc, sourceFolder: nil, origin: subLoc))
        XCTAssertTrue(SendRule.allows(rootLoc, sourceFolder: nil, origin: subLoc))

        // 4. Create isolated test folder and empty file.
        try await FileActions.perform(.createFolder(runFolderName), at: rootLoc)

        var testError: Error?
        do {
            try await FileActions.perform(.createFile("notes.txt"), at: subLoc)

            // Verify Fast Companion listing and Standard WebDAV PROPFIND listing match.
            let fastEntries = try await session.entries("/\(runFolderName)", mode: .auto)
            let stdEntries = try await session.entries("/\(runFolderName)", mode: .standard)
            XCTAssertEqual(fastEntries.map(\.name), ["notes.txt"])
            XCTAssertEqual(stdEntries.map(\.name), ["notes.txt"])

            // 5. Local scratch folder for Transfer.run round-trips.
            let localDir = FileManager.default.temporaryDirectory.appendingPathComponent("NXBuild37-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: localDir) }
            let localLoc = Location.folder(FolderGrant(localDir), localDir)

            // 6. Fast Companion mode: 5 MiB random file round-trip (4-stream parallel upload + 4-stream parallel pwrite download).
            WebDAVSettings.shared.mode = .auto
            let bigName = "parallel-5m.bin"
            let bigLocal = localDir.appendingPathComponent(bigName)
            let bigExpectedHash = try writeRandomFile(at: bigLocal, bytes: 5 * 1024 * 1024)
            let bigEntry = Entry(id: bigName, name: bigName, isFolder: false, bytes: 5 * 1024 * 1024, date: nil)

            try await Transfer.run(bigEntry, from: localLoc, to: subLoc, move: false, hooks: TransferHooks())

            // Server-computed SHA-256 via Companion /_nx/v1/stat?sha256=1 MUST match local SHA-256!
            let remoteHash = try await session.remoteSHA256(atPath: "/\(runFolderName)/\(bigName)")
            XCTAssertEqual(remoteHash, bigExpectedHash)

            // Download back into a separate local subfolder via Transfer.run (4-stream parallel Range + pwrite).
            let dlDir = localDir.appendingPathComponent("Downloads")
            try FileManager.default.createDirectory(at: dlDir, withIntermediateDirectories: true)
            let dlLoc = Location.folder(FolderGrant(dlDir), dlDir)
            try await Transfer.run(bigEntry, from: subLoc, to: dlLoc, move: false, hooks: TransferHooks())
            let dlHash = try sha256Hex(of: dlDir.appendingPathComponent(bigName))
            XCTAssertEqual(dlHash, bigExpectedHash)

            // 7. Standard WebDAV mode (1-stream staged PUT+MOVE & URLSessionDataDelegate streaming GET).
            WebDAVSettings.shared.mode = .standard
            let stdName = "standard-300k.bin"
            let stdLocal = localDir.appendingPathComponent(stdName)
            let stdExpectedHash = try writeRandomFile(at: stdLocal, bytes: 300 * 1024)
            let stdEntry = Entry(id: stdName, name: stdName, isFolder: false, bytes: 300 * 1024, date: nil)

            try await Transfer.run(stdEntry, from: localLoc, to: subLoc, move: false, hooks: TransferHooks())
            let stdRemoteHash = try await session.remoteSHA256(atPath: "/\(runFolderName)/\(stdName)")
            XCTAssertEqual(stdRemoteHash, stdExpectedHash)

            try await Transfer.run(stdEntry, from: subLoc, to: dlLoc, move: false, hooks: TransferHooks())
            let stdDlHash = try sha256Hex(of: dlDir.appendingPathComponent(stdName))
            XCTAssertEqual(stdDlHash, stdExpectedHash)

            // 8. Overwrite protection: replacing: false MUST fail and preserve existing file untouched.
            let overwriteLocal = localDir.appendingPathComponent("overwrite.bin")
            _ = try writeRandomFile(at: overwriteLocal, bytes: 64 * 1024)
            do {
                try await session.uploadFile(at: overwriteLocal, toPath: "/\(runFolderName)/\(stdName)", replacing: false, mode: .standard)
                XCTFail("Expected overwrite=false upload to fail")
            } catch {
                // Expected conflict / precondition failure.
            }
            let preservedHash = try await session.remoteSHA256(atPath: "/\(runFolderName)/\(stdName)")
            XCTAssertEqual(preservedHash, stdExpectedHash)

            // 9. Cancelled upload MUST preserve existing destination file untouched and leave no .NX- temp files.
            let cancelledMeter = TransferMeter()
            cancelledMeter.cancel()
            do {
                try await session.uploadFile(at: bigLocal, toPath: "/\(runFolderName)/\(bigName)", replacing: true, meter: cancelledMeter, mode: .auto)
                XCTFail("Expected cancelled upload to throw")
            } catch is CancellationError {
                // Expected
            }
            let stillIntactHash = try await session.remoteSHA256(atPath: "/\(runFolderName)/\(bigName)")
            XCTAssertEqual(stillIntactHash, bigExpectedHash)

            // 10. Case-only rename + same-server instant MOVE + DeepSearch + Measure.
            WebDAVSettings.shared.mode = .auto
            let notesEntry = Entry(id: "notes.txt", name: "notes.txt", isFolder: false, bytes: 0, date: nil)
            try await FileActions.perform(.rename(notesEntry, "NOTES.txt"), at: subLoc)
            let afterCaseRename = try await session.entries("/\(runFolderName)", mode: .auto)
            XCTAssertTrue(afterCaseRename.contains { $0.name == "NOTES.txt" })

            try await FileActions.perform(.createFolder("MovedHere"), at: subLoc)
            let movedFolderLoc = subLoc.subdirectory("MovedHere")
            let upperNotes = Entry(id: "NOTES.txt", name: "NOTES.txt", isFolder: false, bytes: 0, date: nil)
            try await Transfer.run(upperNotes, from: subLoc, to: movedFolderLoc, move: true, hooks: TransferHooks())
            let movedEntries = try await session.entries("/\(runFolderName)/MovedHere", mode: .auto)
            XCTAssertEqual(movedEntries.map(\.name), ["NOTES.txt"])

            // Server-side search via DeepSearch.run
            let searchHits = try await DeepSearch.run("notes", in: subLoc, hidden: false)
            XCTAssertEqual(searchHits.map(\.entry.name), ["NOTES.txt"])

            // Measure in Companion fast mode and Standard WebDAV fallback mode
            let fastMeasure = try await session.measure(atPath: "/\(runFolderName)")
            WebDAVSettings.shared.mode = .standard
            let stdMeasure = try await session.measure(atPath: "/\(runFolderName)")
            XCTAssertEqual(fastMeasure.files, 3)
            XCTAssertEqual(fastMeasure.folders, 1)
            XCTAssertEqual(fastMeasure.bytes, Int64(5 * 1024 * 1024 + 300 * 1024))
            XCTAssertEqual(stdMeasure.files, fastMeasure.files)
            XCTAssertEqual(stdMeasure.folders, fastMeasure.folders)
            XCTAssertEqual(stdMeasure.bytes, fastMeasure.bytes)

            // 11. Bidirectional Benchmark in BOTH Fast Companion and Standard WebDAV modes (5 MiB exercises parallel paths).
            let fastBench = try await session.benchmark(path: "/\(runFolderName)", bytes: 5 * 1024 * 1024, meter: TransferMeter(), mode: .auto) { _ in }
            XCTAssertTrue(fastBench.usedCompanionFast)
            XCTAssertGreaterThan(fastBench.uploadRate, 0)
            XCTAssertGreaterThan(fastBench.downloadRate, 0)
            XCTAssertTrue(fastBench.diagnostics.contains("webdav-companion"))

            let stdBench = try await session.benchmark(path: "/\(runFolderName)", bytes: 1 * 1024 * 1024, meter: TransferMeter(), mode: .standard) { _ in }
            XCTAssertFalse(stdBench.usedCompanionFast)
            XCTAssertGreaterThan(stdBench.uploadRate, 0)
            XCTAssertGreaterThan(stdBench.downloadRate, 0)
            XCTAssertTrue(stdBench.diagnostics.contains("webdav-standard"))

            // Confirm zero leftover .NX-bench- files after both benchmarks.
            let finalEntries = try await session.entries("/\(runFolderName)", mode: .auto)
            XCTAssertFalse(finalEntries.contains { $0.name.hasPrefix(".NX-") })
        } catch {
            testError = error
        }

        // Clean up remote test folder while session is still active (never via detached defer Task).
        let folderEntry = Entry(id: runFolderName, name: runFolderName, isFolder: true, bytes: nil, date: nil)
        _ = try? await FileActions.perform(.delete([folderEntry]), at: rootLoc)
        if let testError {
            throw testError
        }
    }
}
