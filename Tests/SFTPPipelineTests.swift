import Citadel
import XCTest
@testable import Newexplorer

// Fix 2 (build 49): SFTP copies keep several requests in flight instead of one at a time.
final class SFTPPipelineTests: XCTestCase {
    private actor Remote {
        var bytes: Data
        var inFlight = 0
        var most = 0
        var requests = 0
        init(_ bytes: Data = Data()) { self.bytes = bytes }
        // Answers at most `cap` bytes, as some servers do, after a short random wait.
        func read(_ offset: UInt64, _ length: UInt32, cap: Int) async -> Data {
            requests += 1
            inFlight += 1
            most = max(most, inFlight)
            defer { inFlight -= 1 }
            try? await Task.sleep(nanoseconds: UInt64.random(in: 0...2_000_000))
            let start = Int(min(offset, UInt64(bytes.count)))
            let end = min(bytes.count, start + min(Int(length), cap))
            return bytes.subdata(in: start..<end)
        }
        func write(_ data: Data, at offset: UInt64) async {
            inFlight += 1
            most = max(most, inFlight)
            try? await Task.sleep(nanoseconds: UInt64.random(in: 0...2_000_000))
            let end = Int(offset) + data.count
            if bytes.count < end { bytes.append(Data(count: end - bytes.count)) }
            bytes.replaceSubrange(Int(offset)..<end, with: data)
            inFlight -= 1
        }
    }

    private func sample(_ count: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }) }

    func testReadKeepsOrderAndFillsShortAnswers() async throws {
        let source = sample(300_001)
        let remote = Remote(source)
        var out = Data()
        let total = try await SFTPPipeline.read(window: 4, pieceSize: 65_536, fetch: { offset, length in
            await remote.read(offset, length, cap: 10_000)
        }, deliver: { out.append($0) })
        XCTAssertEqual(total, UInt64(source.count))
        XCTAssertEqual(out, source)
        let most = await remote.most
        XCTAssertGreaterThan(most, 1, "Reads should overlap")
    }

    func testReadFullAnswersAndExactMultiple() async throws {
        let source = sample(65_536 * 3)
        let remote = Remote(source)
        var pieces = 0
        var out = Data()
        try await SFTPPipeline.read(window: 8, pieceSize: 65_536, fetch: { offset, length in
            await remote.read(offset, length, cap: .max)
        }, deliver: { out.append($0); pieces += 1 })
        XCTAssertEqual(out, source)
        XCTAssertEqual(pieces, 3)
    }

    func testReadEmptyFile() async throws {
        let remote = Remote()
        var delivered = false
        let total = try await SFTPPipeline.read(fetch: { offset, length in
            await remote.read(offset, length, cap: .max)
        }, deliver: { _ in delivered = true })
        XCTAssertEqual(total, 0)
        XCTAssertFalse(delivered)
    }

    func testReadStopsOnError() async {
        struct Broken: Error {}
        var delivered = 0
        do {
            try await SFTPPipeline.read(window: 3, pieceSize: 10, fetch: { offset, _ in
                if offset >= 30 { throw Broken() }
                return Data(count: 10)
            }, deliver: { _ in delivered += 1 })
            XCTFail("The error should reach the caller")
        } catch {
            XCTAssertTrue(error is Broken)
            XCTAssertEqual(delivered, 3)
        }
    }

    func testWritePutsEveryPieceAtItsOffset() async throws {
        let source = sample(100_001)
        let remote = Remote()
        var cursor = 0
        var confirmed = 0
        let total = try await SFTPPipeline.write(window: 6, pieceSize: 32_000, source: { count in
            guard cursor < source.count else { return nil }
            let end = min(source.count, cursor + count)
            defer { cursor = end }
            return source.subdata(in: cursor..<end)
        }, send: { data, offset in
            await remote.write(data, at: offset)
        }, sent: { confirmed += $0 })
        XCTAssertEqual(total, UInt64(source.count))
        XCTAssertEqual(confirmed, source.count)
        let written = await remote.bytes
        XCTAssertEqual(written, source)
        let most = await remote.most
        XCTAssertGreaterThan(most, 1, "Writes should overlap")
    }

    func testWriteStopsOnError() async {
        struct Broken: Error {}
        var asked = 0
        do {
            try await SFTPPipeline.write(window: 2, pieceSize: 4, source: { _ in
                asked += 1
                return asked > 100 ? nil : Data(count: 4)
            }, send: { _, offset in
                if offset == 8 { throw Broken() }
            })
            XCTFail("The error should reach the caller")
        } catch {
            XCTAssertTrue(error is Broken)
            XCTAssertLessThan(asked, 10, "No more pieces should be read after a failed write")
        }
    }

    // Round trip of a file bigger than one window through the real SFTP fixture server.
    func testLoopbackLargeFileRoundTrip() async throws {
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
            let bytes = sample(1_234_567)
            try bytes.write(to: source)
            try await SFTPFiles.upload(source, to: sftp, directory: "/")
            let back = dir.appendingPathComponent("back")
            try FileManager.default.createDirectory(at: back, withIntermediateDirectories: true)
            let name = try await SFTPFiles.download(sftp, name: source.lastPathComponent, path: "/" + source.lastPathComponent, into: back)
            XCTAssertEqual(try Data(contentsOf: back.appendingPathComponent(name)), bytes)
        } catch { try? await client.close(); throw error }
        try await client.close()
    }
}
