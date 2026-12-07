import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import Newexplorer

final class Build38Tests: XCTestCase {
    private func makeRandomData(bytes: Int, seed: UInt64 = 0xD1B5_4A32_D192_ED03) -> Data {
        var data = Data(count: bytes)
        data.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var state = seed ^ UInt64(bytes)
            for i in 0..<bytes {
                state ^= state << 13
                state ^= state >> 7
                state ^= state << 17
                ptr[i] = UInt8(truncatingIfNeeded: state)
            }
        }
        return data
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func sha256Hex(of url: URL) throws -> String {
        sha256Hex(try Data(contentsOf: url))
    }

    // MARK: - 1. USB Settings & 6-Digit PIN Generation

    @MainActor func testUSBSettingsPersistenceAndPinGeneration() throws {
        let suite = "Build38USBSettings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = USBSettings(defaults: defaults)
        XCTAssertTrue(settings.sharePhotos)
        XCTAssertTrue(settings.shareAppFiles)
        XCTAssertTrue(settings.shareOnMyIPhone)
        XCTAssertTrue(settings.shareICloudDrive)

        settings.sharePhotos = false
        settings.shareICloudDrive = false
        let policy = USBSettings.currentPolicy(defaults: defaults)
        XCTAssertFalse(policy.sharePhotos)
        XCTAssertTrue(policy.shareAppFiles)
        XCTAssertTrue(policy.shareOnMyIPhone)
        XCTAssertFalse(policy.shareICloudDrive)

        let pins = Set((0..<12).map { _ in USBBridgeService.generateSixDigitPin() })
        for p in pins {
            XCTAssertEqual(p.count, 6)
            XCTAssertTrue(p.allSatisfy(\.isNumber))
        }
        XCTAssertGreaterThan(pins.count, 1)
    }

    // MARK: - 2. Direction 1: Loopback iPhone USB HTTP + Files + Streaming + WebDAV

    @MainActor func testUSBServerDirection1PINSecurityStreamingFilesAndWebDAV() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("NXUSBDir1-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let bridge = USBBridgeService.shared
        bridge.stop()
        bridge.registerPaneProvider {
            [USBPaneFolderSnapshot(id: "pane_a", title: "Pane A · Scratch", url: scratch, grant: FolderGrant(scratch))]
        }
        try bridge.start(iphonePort: 0, reversePort: 0)
        defer {
            bridge.stop()
            bridge.registerPaneProvider { [] }
        }

        let port = bridge.iphonePort
        let pin = bridge.pairingPin
        XCTAssertGreaterThan(port, 0)
        XCTAssertEqual(pin.count, 6)

        let cfg = URLSessionConfiguration.ephemeral
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let client = URLSession(configuration: cfg)
        defer { client.invalidateAndCancel() }

        func url(_ pathAndQuery: String) -> URL {
            URL(string: "http://127.0.0.1:\(port)\(pathAndQuery)")!
        }

        // 1. Unauthenticated /_nx_usb/ping succeeds without leaking user data.
        let (pingData, pingResp) = try await client.data(from: url("/_nx_usb/ping"))
        let pingHTTP = try XCTUnwrap(pingResp as? HTTPURLResponse)
        XCTAssertEqual(pingHTTP.statusCode, 200)
        let pingObj = try XCTUnwrap(JSONSerialization.jsonObject(with: pingData) as? [String: Any])
        XCTAssertEqual(pingObj["app"] as? String, "NewExplorer")
        XCTAssertEqual(pingObj["requires_pin"] as? Bool, true)

        // 2. Missing or wrong PIN rejected with 401.
        let (_, noPinResp) = try await client.data(from: url("/_nx_usb/roots"))
        XCTAssertEqual((noPinResp as? HTTPURLResponse)?.statusCode, 401)

        var badReq = URLRequest(url: url("/_nx_usb/roots"))
        badReq.setValue("000000", forHTTPHeaderField: "X-NX-Pin")
        let (_, badResp) = try await client.data(for: badReq)
        if pin != "000000" {
            XCTAssertEqual((badResp as? HTTPURLResponse)?.statusCode, 401)
        }

        // 3. Valid PIN lists roots including registered pane_a folder.
        var rootsReq = URLRequest(url: url("/_nx_usb/roots"))
        rootsReq.setValue(pin, forHTTPHeaderField: "X-NX-Pin")
        let (rootsData, rootsResp) = try await client.data(for: rootsReq)
        XCTAssertEqual((rootsResp as? HTTPURLResponse)?.statusCode, 200)
        let rootsJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: rootsData) as? [String: Any])
        let rootsArr = try XCTUnwrap(rootsJSON["roots"] as? [[String: Any]])
        XCTAssertTrue(rootsArr.contains { ($0["id"] as? String) == "pane_a" })

        // 4. Create subfolder via POST /_nx_usb/files/mkdir.
        var mkdirReq = URLRequest(url: url("/_nx_usb/files/mkdir?root=pane_a&path=/FromPC"))
        mkdirReq.httpMethod = "POST"
        mkdirReq.setValue(pin, forHTTPHeaderField: "X-NX-Pin")
        let (_, mkdirResp) = try await client.data(for: mkdirReq)
        XCTAssertEqual((mkdirResp as? HTTPURLResponse)?.statusCode, 201)

        // 5. Upload 2 MiB random file via streaming PUT and verify disk SHA-256.
        let payload = makeRandomData(bytes: 2 * 1024 * 1024)
        let expectedHash = sha256Hex(payload)
        var putReq = URLRequest(url: url("/_nx_usb/files/upload?root=pane_a&path=/FromPC/big.bin&overwrite=1"))
        putReq.httpMethod = "PUT"
        putReq.setValue(pin, forHTTPHeaderField: "X-NX-Pin")
        putReq.httpBody = payload
        let (_, putResp) = try await client.data(for: putReq)
        XCTAssertEqual((putResp as? HTTPURLResponse)?.statusCode, 201)
        let onDiskHash = try sha256Hex(of: scratch.appendingPathComponent("FromPC/big.bin"))
        XCTAssertEqual(onDiskHash, expectedHash)

        // 6. Full download & Range 206 Partial Content download match exact bytes.
        var dlReq = URLRequest(url: url("/_nx_usb/files/download?root=pane_a&path=/FromPC/big.bin"))
        dlReq.setValue(pin, forHTTPHeaderField: "X-NX-Pin")
        let (dlData, dlResp) = try await client.data(for: dlReq)
        XCTAssertEqual((dlResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(sha256Hex(dlData), expectedHash)

        var rangeReq = URLRequest(url: url("/_nx_usb/files/download?root=pane_a&path=/FromPC/big.bin"))
        rangeReq.setValue(pin, forHTTPHeaderField: "X-NX-Pin")
        rangeReq.setValue("bytes=1024-4095", forHTTPHeaderField: "Range")
        let (rangeData, rangeResp) = try await client.data(for: rangeReq)
        XCTAssertEqual((rangeResp as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(rangeData, payload.subdata(in: 1024..<4096))

        // 7. Overwrite=0 MUST fail with 412 AND preserve existing 2 MiB file bytes untouched!
        var conflictReq = URLRequest(url: url("/_nx_usb/files/upload?root=pane_a&path=/FromPC/big.bin&overwrite=0"))
        conflictReq.httpMethod = "PUT"
        conflictReq.setValue(pin, forHTTPHeaderField: "X-NX-Pin")
        conflictReq.httpBody = Data("clobber".utf8)
        let (_, conflictResp) = try await client.data(for: conflictReq)
        XCTAssertEqual((conflictResp as? HTTPURLResponse)?.statusCode, 412)
        let preservedHash = try sha256Hex(of: scratch.appendingPathComponent("FromPC/big.bin"))
        XCTAssertEqual(preservedHash, expectedHash)

        // 8. Search & case-only rename (`big.bin` -> `BIG.bin`).
        var searchReq = URLRequest(url: url("/_nx_usb/files/search?root=pane_a&path=/&q=big"))
        searchReq.setValue(pin, forHTTPHeaderField: "X-NX-Pin")
        let (searchData, searchResp) = try await client.data(for: searchReq)
        XCTAssertEqual((searchResp as? HTTPURLResponse)?.statusCode, 200)
        let searchJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: searchData) as? [String: Any])
        let hits = try XCTUnwrap(searchJSON["results"] as? [[String: Any]])
        XCTAssertEqual(hits.first?["name"] as? String, "big.bin")

        var renReq = URLRequest(url: url("/_nx_usb/files/rename?root=pane_a&from=/FromPC/big.bin&to=/FromPC/BIG.bin"))
        renReq.httpMethod = "POST"
        renReq.setValue(pin, forHTTPHeaderField: "X-NX-Pin")
        let (_, renResp) = try await client.data(for: renReq)
        XCTAssertEqual((renResp as? HTTPURLResponse)?.statusCode, 200)

        // 9. WebDAV over USB (`/dav/pane_a/FromPC/`) PROPFIND parses with WebDAVXMLParser!
        var davReq = URLRequest(url: url("/dav/pane_a/FromPC/"))
        davReq.httpMethod = "PROPFIND"
        davReq.setValue(pin, forHTTPHeaderField: "X-NX-Pin")
        davReq.setValue("1", forHTTPHeaderField: "Depth")
        let (davData, davResp) = try await client.data(for: davReq)
        XCTAssertEqual((davResp as? HTTPURLResponse)?.statusCode, 207)
        let davEntries = try WebDAVXMLParser.parse(data: davData, requestedPath: "/FromPC", basePath: "/dav/pane_a")
        XCTAssertEqual(davEntries.map(\.name), ["BIG.bin"])

        // 10. Path traversal blocked.
        var travReq = URLRequest(url: url("/_nx_usb/files/download?root=pane_a&path=/../../etc/passwd"))
        travReq.setValue(pin, forHTTPHeaderField: "X-NX-Pin")
        let (_, travResp) = try await client.data(for: travReq)
        XCTAssertNotEqual((travResp as? HTTPURLResponse)?.statusCode, 200)

        // 11. Regenerating PIN immediately invalidates the old PIN and accepts the new PIN.
        bridge.regeneratePin()
        let newPin = bridge.pairingPin
        if newPin != pin {
            var oldReq = URLRequest(url: url("/_nx_usb/roots"))
            oldReq.setValue(pin, forHTTPHeaderField: "X-NX-Pin")
            let (_, oldResp) = try await client.data(for: oldReq)
            XCTAssertEqual((oldResp as? HTTPURLResponse)?.statusCode, 401)
        }
        var newReq = URLRequest(url: url("/_nx_usb/roots"))
        newReq.setValue(newPin, forHTTPHeaderField: "X-NX-Pin")
        let (_, newResp) = try await client.data(for: newReq)
        XCTAssertEqual((newResp as? HTTPURLResponse)?.statusCode, 200)
    }

    // MARK: - 3. Direction 2: Pooled Reverse USB Tunnel -> Live Fast Companion (4-Stream Parallel!)

    private final class SimulatedCompanionReversePool: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        private var activeSplices = 0
        private var activeFDs: Set<Int32> = []
        private let reversePort: UInt16
        private let companionPort: UInt16
        private let pcName: String
        private let token: String

        init(reversePort: UInt16, companionPort: UInt16, pcName: String, token: String) {
            self.reversePort = reversePort
            self.companionPort = companionPort
            self.pcName = pcName
            self.token = token
        }

        func start(workers: Int = 6) {
            for _ in 0..<workers {
                Thread.detachNewThread { [weak self] in
                    self?.workerLoop()
                }
            }
        }

        func stop() {
            let fds = lock.withLock { () -> [Int32] in
                stopped = true
                return Array(activeFDs)
            }
            for fd in fds {
                Darwin.shutdown(fd, SHUT_RDWR)
            }
        }

        private func isStopped() -> Bool {
            lock.withLock { stopped }
        }

        private func connectLoopback(_ port: UInt16) -> Int32? {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)
            let ok = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if ok != 0 {
                Darwin.close(fd)
                return nil
            }
            return fd
        }

        private func writeAll(_ fd: Int32, _ data: UnsafeRawPointer, _ count: Int) -> Bool {
            var sent = 0
            while sent < count {
                let n = Darwin.send(fd, data.advanced(by: sent), count - sent, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                sent += n
            }
            return true
        }

        private func spawnDetachedSplice(usbFD: Int32, davFD: Int32) {
            let allowed = lock.withLock { () -> Bool in
                guard !stopped, activeSplices < 32 else { return false }
                activeSplices += 1
                activeFDs.insert(usbFD)
                activeFDs.insert(davFD)
                return true
            }
            guard allowed else {
                Darwin.close(usbFD)
                Darwin.close(davFD)
                return
            }
            Thread.detachNewThread { [weak self] in
                var longTV = timeval(tv_sec: 60, tv_usec: 0)
                setsockopt(usbFD, SOL_SOCKET, SO_RCVTIMEO, &longTV, socklen_t(MemoryLayout<timeval>.size))
                setsockopt(davFD, SOL_SOCKET, SO_RCVTIMEO, &longTV, socklen_t(MemoryLayout<timeval>.size))

                let done = DispatchSemaphore(value: 0)
                let pipe: @Sendable (Int32, Int32) -> Void = { src, dst in
                    let buf = UnsafeMutableRawPointer.allocate(byteCount: 65_536, alignment: 16)
                    defer { buf.deallocate() }
                    while true {
                        let n = Darwin.recv(src, buf, 65_536, 0)
                        if n < 0 {
                            if errno == EINTR { continue }
                            break
                        }
                        if n == 0 { break }
                        var sent = 0
                        var ok = true
                        while sent < n {
                            let w = Darwin.send(dst, buf.advanced(by: sent), n - sent, 0)
                            if w < 0 {
                                if errno == EINTR { continue }
                                ok = false
                                break
                            }
                            if w == 0 { ok = false; break }
                            sent += w
                        }
                        if !ok { break }
                    }
                    Darwin.shutdown(dst, SHUT_WR)
                }
                Thread.detachNewThread {
                    pipe(usbFD, davFD)
                    done.signal()
                }
                pipe(davFD, usbFD)
                done.wait()
                if let self {
                    self.lock.withLock {
                        self.activeFDs.remove(usbFD)
                        self.activeFDs.remove(davFD)
                        self.activeSplices -= 1
                    }
                }
                Darwin.close(usbFD)
                Darwin.close(davFD)
            }
        }

        private func workerLoop() {
            let b64 = Data(pcName.utf8).base64EncodedString()
            let greeting = Data("NX-REV 1 \(b64) \(token)\r\n".utf8)
            while !isStopped() {
                guard let usbFD = connectLoopback(reversePort) else {
                    usleep(50_000)
                    continue
                }
                let greeted = greeting.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return false }
                    return writeAll(usbFD, base, raw.count)
                }
                guard greeted else {
                    Darwin.close(usbFD)
                    continue
                }
                var trig: UInt8 = 0
                var triggered = false
                while !isStopped() {
                    var pfd = pollfd(fd: usbFD, events: Int16(POLLIN), revents: 0)
                    let rc = Darwin.poll(&pfd, 1, 50)
                    if rc == 0 { continue }
                    if rc < 0 {
                        if errno == EINTR { continue }
                        break
                    }
                    if (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 { break }
                    if (pfd.revents & Int16(POLLIN)) != 0 {
                        let n = Darwin.recv(usbFD, &trig, 1, 0)
                        if n == 1 && trig == 0x01 {
                            triggered = true
                        }
                        break
                    }
                }
                guard triggered, !isStopped(), let davFD = connectLoopback(companionPort) else {
                    Darwin.close(usbFD)
                    continue
                }
                // Spawn splice onto detached OS thread so this worker immediately replenishes standby pool.
                spawnDetachedSplice(usbFD: usbFD, davFD: davFD)
            }
        }
    }

    @MainActor func testUSBReverseTunnelDirection2EndToEndWithLiveCompanion() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let companionPort = env["NX_WEBDAV_PORT"].flatMap(UInt16.init),
              let token = env["NX_WEBDAV_TOKEN"], !token.isEmpty else {
            throw XCTSkip("Requires live loopback newexplorer-companion (NX_WEBDAV_PORT / NX_WEBDAV_TOKEN)")
        }

        let bridge = USBBridgeService.shared
        bridge.stop()
        try bridge.start(iphonePort: 0, reversePort: 0)
        defer { bridge.stop() }

        let pool = SimulatedCompanionReversePool(
            reversePort: bridge.reversePort,
            companionPort: companionPort,
            pcName: "Windows-USB-TestPC",
            token: token
        )
        pool.start(workers: 6)
        defer { pool.stop() }

        // Wait until the reverse pool registers at least 2 standby streams with USBBridgeService.
        for _ in 0..<60 {
            if bridge.connectedPeer != nil && bridge.standbyStreams >= 2 { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(bridge.connectedPeer?.pcName, "Windows-USB-TestPC")
        XCTAssertGreaterThanOrEqual(bridge.standbyStreams, 2)

        // Open a real WebDAVSession straight through the Reverse USB Tunnel!
        let session = try await bridge.makeUSBWebDAVSession()
        defer { session.disconnect() }

        XCTAssertEqual(session.displayName, "Windows-USB-TestPC (USB)")
        XCTAssertTrue(session.capabilities.isCompanion)
        XCTAssertEqual(session.capabilities.maxStreams, 4)

        // Round-trip a 5 MiB random payload over 4 parallel streams through the Reverse USB Tunnel!
        let savedMode = WebDAVSettings.shared.mode
        WebDAVSettings.shared.mode = .auto
        defer { WebDAVSettings.shared.mode = savedMode }

        let folderName = "USBRev-\(UUID().uuidString.prefix(8))"
        let rootLoc = Location.webdav(session, "/")
        let subLoc = rootLoc.subdirectory(folderName)
        try await FileActions.perform(.createFolder(folderName), at: rootLoc)

        let localDir = FileManager.default.temporaryDirectory.appendingPathComponent("NXUSBRev-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: localDir) }
        let localLoc = Location.folder(FolderGrant(localDir), localDir)

        var testError: Error?
        do {
            let payload = makeRandomData(bytes: 5 * 1024 * 1024)
            let expectedHash = sha256Hex(payload)
            let srcURL = localDir.appendingPathComponent("usb-5m.bin")
            try payload.write(to: srcURL, options: .atomic)
            let entry = Entry(id: "usb-5m.bin", name: "usb-5m.bin", isFolder: false, bytes: Int64(payload.count), date: nil)

            try await Transfer.run(entry, from: localLoc, to: subLoc, move: false, hooks: TransferHooks())

            let remoteHash = try await session.remoteSHA256(atPath: "/\(folderName)/usb-5m.bin")
            XCTAssertEqual(remoteHash, expectedHash)

            let dlDir = localDir.appendingPathComponent("Out")
            try FileManager.default.createDirectory(at: dlDir, withIntermediateDirectories: true)
            let dlLoc = Location.folder(FolderGrant(dlDir), dlDir)
            try await Transfer.run(entry, from: subLoc, to: dlLoc, move: false, hooks: TransferHooks())
            let dlHash = try sha256Hex(of: dlDir.appendingPathComponent("usb-5m.bin"))
            XCTAssertEqual(dlHash, expectedHash)

            // Run a real bidirectional benchmark right over the Reverse USB Tunnel!
            let bench = try await session.benchmark(path: "/\(folderName)", bytes: 4 * 1024 * 1024, meter: TransferMeter(), mode: .auto) { _ in }
            XCTAssertTrue(bench.usedCompanionFast)
            XCTAssertGreaterThan(bench.uploadRate, 0)
            XCTAssertGreaterThan(bench.downloadRate, 0)
        } catch {
            testError = error
        }

        // Clean up remote test folder while the reverse USB tunnel is still open (no detached Task leak).
        let folderEntry = Entry(id: folderName, name: folderName, isFolder: true, bytes: nil, date: nil)
        _ = try? await FileActions.perform(.delete([folderEntry]), at: rootLoc)
        if let testError {
            throw testError
        }

        // Regression check: requests issued after session.disconnect() MUST throw cleanly (never crash with NSGenericException).
        session.disconnect()
        do {
            _ = try await session.entries("/")
            XCTFail("Expected disconnected WebDAVSession request to throw")
        } catch {
            XCTAssertTrue(error.localizedDescription.localizedCaseInsensitiveContains("disconnect"))
        }
    }
}
