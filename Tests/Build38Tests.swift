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

    // MARK: - 4. Multi-GB Hardening: POSIX Chunk Read + Keep-Alive Rotation + Transient HTTP 500 / Drop Recovery

    private final class FaultInjectingCompanionServer: @unchecked Sendable {
        private let lock = NSLock()
        private var running = false
        private var exitSem: DispatchSemaphore?
        private(set) var port: UInt16 = 0

        private var uploadSize: Int = 0
        private var uploadBuffer = Data()
        private var committedFile = Data()
        private var downloadPayload: Data

        private var putFaultsInjected = Set<Int>()
        private var getFaultsInjected = Set<Int>()
        private var putRequestCount = 0
        private var getRequestCount = 0

        init(downloadPayload: Data) {
            self.downloadPayload = downloadPayload
        }

        var metrics: (putFaults: Int, getFaults: Int, putCalls: Int, getCalls: Int, committed: Data) {
            lock.withLock {
                (putFaultsInjected.count, getFaultsInjected.count, putRequestCount, getRequestCount, committedFile)
            }
        }

        func start() throws {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)
            let bound = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0, Darwin.listen(fd, 32) == 0 else {
                Darwin.close(fd)
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let flags = fcntl(fd, F_GETFL, 0)
            if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
            var actual = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &actual) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.getsockname(fd, sa, &len)
                }
            }
            let sem = DispatchSemaphore(value: 0)
            lock.withLock {
                port = UInt16(bigEndian: actual.sin_port)
                running = true
                exitSem = sem
            }
            Thread.detachNewThread { [weak self] in
                defer {
                    Darwin.close(fd)
                    sem.signal()
                }
                self?.acceptLoop(fd)
            }
        }

        func stop() {
            let sem = lock.withLock { () -> DispatchSemaphore? in
                running = false
                let s = exitSem
                exitSem = nil
                return s
            }
            _ = sem?.wait(timeout: .now() + 1.0)
        }

        private func isRunning() -> Bool { lock.withLock { running } }

        private func acceptLoop(_ fd: Int32) {
            while isRunning() {
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let rc = Darwin.poll(&pfd, 1, 25)
                if rc <= 0 { continue }
                var addr = sockaddr_in()
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                let client = withUnsafeMutablePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.accept(fd, sa, &len)
                    }
                }
                if client < 0 { continue }
                Thread.detachNewThread { [weak self] in
                    let cFlags = fcntl(client, F_GETFL, 0)
                    if cFlags >= 0 && (cFlags & O_NONBLOCK) != 0 {
                        _ = fcntl(client, F_SETFL, cFlags & ~O_NONBLOCK)
                    }
                    var one: Int32 = 1
                    setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                    var tv = timeval(tv_sec: 10, tv_usec: 0)
                    setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                    setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                    self?.serveClient(client)
                    Darwin.close(client)
                }
            }
        }

        private func sendAll(_ fd: Int32, _ data: Data) -> Bool {
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return true }
                var sent = 0
                while sent < raw.count {
                    let n = Darwin.send(fd, base.advanced(by: sent), raw.count - sent, 0)
                    if n < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    if n == 0 { return false }
                    sent += n
                }
                return true
            }
        }

        private func sendHTTP(_ fd: Int32, status: Int, reason: String, contentType: String = "application/json",
                              body: Data = Data(), keepAlive: Bool = false, extra: [(String, String)] = []) -> Bool {
            var hdr = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: \(keepAlive ? "keep-alive" : "close")\r\n"
            for (k, v) in extra { hdr += "\(k): \(v)\r\n" }
            hdr += "\r\n"
            guard sendAll(fd, Data(hdr.utf8)) else { return false }
            return body.isEmpty ? true : sendAll(fd, body)
        }

        private func serveClient(_ fd: Int32) {
            var buf = Data()
            let tmp = UnsafeMutablePointer<UInt8>.allocate(capacity: 65_536)
            defer { tmp.deallocate() }
            let marker = Data([0x0D, 0x0A, 0x0D, 0x0A])
            var handledOnConn = 0

            while isRunning() {
                var sepRange: Range<Data.Index>?
                while true {
                    if let r = buf.range(of: marker) { sepRange = r; break }
                    let n = Darwin.recv(fd, tmp, 65_536, 0)
                    if n < 0 && errno == EINTR { continue }
                    if n <= 0 { return }
                    buf.append(tmp, count: n)
                }
                guard let sep = sepRange,
                      let headText = String(data: buf[..<sep.lowerBound], encoding: .utf8) else { return }
                buf.removeSubrange(..<sep.upperBound)
                let lines = headText.components(separatedBy: "\r\n")
                guard let first = lines.first else { return }
                let parts = first.split(separator: " ", omittingEmptySubsequences: true)
                guard parts.count >= 2 else { return }
                let method = String(parts[0]).uppercased()
                let target = String(parts[1])
                var headers: [String: String] = [:]
                for l in lines.dropFirst() {
                    if let c = l.firstIndex(of: ":") {
                        headers[l[..<c].trimmingCharacters(in: .whitespaces).lowercased()] = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces)
                    }
                }
                let contentLen = Int(headers["content-length"] ?? "0") ?? 0
                if headers["expect"]?.lowercased().contains("100-continue") == true {
                    _ = sendAll(fd, Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
                }
                while buf.count < contentLen {
                    let n = Darwin.recv(fd, tmp, min(65_536, contentLen - buf.count), 0)
                    if n < 0 && errno == EINTR { continue }
                    if n <= 0 { return }
                    buf.append(tmp, count: n)
                }
                let body = contentLen > 0 ? Data(buf.prefix(contentLen)) : Data()
                if contentLen > 0 { buf.removeFirst(contentLen) }

                handledOnConn += 1
                // Rotate keep-alive every 2 requests to stress connection handoff!
                let keepAlive = handledOnConn < 2 && headers["connection"]?.lowercased() != "close"

                if method == "OPTIONS" {
                    let ok = sendHTTP(fd, status: 200, reason: "OK", contentType: "text/plain", keepAlive: keepAlive, extra: [
                        ("DAV", "1, 2"),
                        ("Accept-Ranges", "bytes"),
                        ("X-NewExplorer-Companion", "1"),
                        ("X-NewExplorer-Version", "1.0.38"),
                        ("X-NewExplorer-Capabilities", "fast-list,sha256,range-download,chunked-upload,search,measure"),
                    ])
                    if !ok || !keepAlive { return }
                } else if method == "GET" && target == "/_nx/v1/caps" {
                    let json = Data("{\"protocol\":1,\"version\":\"1.0.38\",\"hostname\":\"FaultHost\",\"root_name\":\"Share\",\"max_streams\":4,\"chunk_size\":524288,\"features\":[\"range-download\",\"chunked-upload\",\"sha256\"]}".utf8)
                    if !sendHTTP(fd, status: 200, reason: "OK", body: json, keepAlive: keepAlive) || !keepAlive { return }
                } else if method == "POST" && target == "/_nx/v1/upload/init" {
                    let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
                    let sz = (obj["size"] as? NSNumber)?.intValue ?? 0
                    lock.withLock {
                        uploadSize = sz
                        uploadBuffer = Data(count: sz)
                    }
                    let json = Data("{\"id\":\"up-1\",\"chunk_size\":524288,\"max_streams\":4}".utf8)
                    if !sendHTTP(fd, status: 201, reason: "Created", body: json, keepAlive: keepAlive) || !keepAlive { return }
                } else if method == "PUT" && target.hasPrefix("/_nx/v1/upload/up-1") {
                    let offset: Int = {
                        guard let q = target.split(separator: "?").last,
                              let val = q.split(separator: "=").last else { return 0 }
                        return Int(val) ?? 0
                    }()
                    let action: Int = lock.withLock {
                        putRequestCount += 1
                        if offset == 524_288 && putFaultsInjected.insert(offset).inserted {
                            return 1 // Inject HTTP 500 (os error 10060)
                        }
                        if offset == 1_048_576 && putFaultsInjected.insert(offset).inserted {
                            return 2 // Inject abrupt connection drop
                        }
                        if offset >= 0 && offset + body.count <= uploadBuffer.count {
                            uploadBuffer.replaceSubrange(offset..<(offset + body.count), with: body)
                        }
                        return 0
                    }
                    if action == 1 {
                        _ = sendHTTP(fd, status: 500, reason: "Internal Server Error", contentType: "text/plain",
                                     body: Data("A connection attempt failed ... (os error 10060)".utf8), keepAlive: false)
                        return
                    }
                    if action == 2 {
                        return // Drop socket without response
                    }
                    let resp = Data("{\"written\":\(body.count)}".utf8)
                    if !sendHTTP(fd, status: 200, reason: "OK", body: resp, keepAlive: keepAlive) || !keepAlive { return }
                } else if method == "POST" && target == "/_nx/v1/upload/up-1/commit" {
                    let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
                    let want = obj["sha256"] as? String ?? ""
                    let (actual, size) = lock.withLock { () -> (String, Int) in
                        let hex = SHA256.hash(data: uploadBuffer).map { String(format: "%02x", $0) }.joined()
                        if hex == want { committedFile = uploadBuffer }
                        return (hex, uploadSize)
                    }
                    if actual == want {
                        let resp = Data("{\"ok\":true,\"size\":\(size),\"sha256\":\"\(actual)\"}".utf8)
                        if !sendHTTP(fd, status: 200, reason: "OK", body: resp, keepAlive: keepAlive) || !keepAlive { return }
                    } else {
                        _ = sendHTTP(fd, status: 400, reason: "Bad Request", contentType: "text/plain", body: Data("SHA mismatch".utf8), keepAlive: false)
                        return
                    }
                } else if method == "DELETE" && target.hasPrefix("/_nx/v1/upload/") {
                    _ = sendHTTP(fd, status: 204, reason: "No Content", contentType: "text/plain", keepAlive: false)
                    return
                } else if method == "GET" && target == "/resilient.bin" {
                    let rangeVal = headers["range"] ?? ""
                    let spec = rangeVal.replacingOccurrences(of: "bytes=", with: "")
                    let bounds = spec.split(separator: "-")
                    let start = Int(bounds.first ?? "0") ?? 0
                    let end = Int(bounds.last ?? "0") ?? max(downloadPayload.count - 1, 0)
                    let action: Int = lock.withLock {
                        getRequestCount += 1
                        if start == 1_048_576 && getFaultsInjected.insert(start).inserted {
                            return 1 // Inject HTTP 503
                        }
                        if start == 2_097_152 && getFaultsInjected.insert(start).inserted {
                            return 2 // Inject truncated response body
                        }
                        return 0
                    }
                    if action == 1 {
                        _ = sendHTTP(fd, status: 503, reason: "Service Unavailable", contentType: "text/plain", body: Data("busy".utf8), keepAlive: false)
                        return
                    }
                    let slice = downloadPayload.subdata(in: start..<(end + 1))
                    if action == 2 {
                        let truncated = slice.prefix(4096)
                        let hdr = "HTTP/1.1 206 Partial Content\r\nContent-Type: application/octet-stream\r\nContent-Length: \(slice.count)\r\nContent-Range: bytes \(start)-\(end)/\(downloadPayload.count)\r\nConnection: close\r\n\r\n"
                        _ = sendAll(fd, Data(hdr.utf8))
                        _ = sendAll(fd, truncated)
                        return // Drop socket mid-body!
                    }
                    let ok = sendHTTP(fd, status: 206, reason: "Partial Content", contentType: "application/octet-stream", body: slice, keepAlive: keepAlive, extra: [
                        ("Accept-Ranges", "bytes"),
                        ("Content-Range", "bytes \(start)-\(end)/\(downloadPayload.count)"),
                    ])
                    if !ok || !keepAlive { return }
                } else {
                    _ = sendHTTP(fd, status: 404, reason: "Not Found", contentType: "text/plain", body: Data("Not Found".utf8), keepAlive: false)
                    return
                }
            }
        }
    }

    @MainActor func testChunkedUploadAndRangeDownloadRecoverFromTransientHTTP500AndConnectionDrops() async throws {
        // 1. Verify retry classification policy.
        XCTAssertTrue(WebDAVSession.shouldRetryChunkStatus(500))
        XCTAssertTrue(WebDAVSession.shouldRetryChunkStatus(503))
        XCTAssertFalse(WebDAVSession.shouldRetryChunkStatus(401))
        XCTAssertFalse(WebDAVSession.shouldRetryChunkStatus(404))
        XCTAssertFalse(WebDAVSession.shouldRetryChunkStatus(412))
        XCTAssertTrue(WebDAVSession.shouldRetryChunkError(URLError(.timedOut)))
        XCTAssertTrue(WebDAVSession.shouldRetryChunkError(URLError(.networkConnectionLost)))
        XCTAssertFalse(WebDAVSession.shouldRetryChunkError(CancellationError()))

        // 2. Verify pure-POSIX chunk reader reads exact bytes across chunk boundaries with zero FileHandle usage.
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("NXResilient-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let uploadPayload = makeRandomData(bytes: 3 * 1024 * 1024, seed: 0xAA55_1234_5678_9ABC)
        let uploadExpectedSHA = sha256Hex(uploadPayload)
        let srcURL = scratch.appendingPathComponent("upload-3m.bin")
        try uploadPayload.write(to: srcURL, options: .atomic)

        let readFD = Darwin.open(srcURL.path, O_RDONLY)
        XCTAssertGreaterThanOrEqual(readFD, 0)
        var reassembled = Data()
        while true {
            let chunk = try WebDAVSession.readPOSIXChunk(fd: readFD, maxBytes: 524_288)
            if chunk.isEmpty { break }
            reassembled.append(chunk)
        }
        Darwin.close(readFD)
        XCTAssertEqual(sha256Hex(reassembled), uploadExpectedSHA)

        // 3. Exercise full WebDAVSession uploadFile & downloadFile against fault-injecting Companion server.
        let downloadPayload = makeRandomData(bytes: 4_718_592, seed: 0x7788_99AA_BBCC_DDEE) // 4.5 MiB -> 5 parallel ranges
        let downloadExpectedSHA = sha256Hex(downloadPayload)
        let server = FaultInjectingCompanionServer(downloadPayload: downloadPayload)
        try server.start()
        defer { server.stop() }

        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(server.port)", auth: .none)
        defer { session.disconnect() }
        XCTAssertTrue(session.capabilities.isCompanion)

        let upMeter = TransferMeter()
        try await session.uploadFile(at: srcURL, toPath: "/resilient-up.bin", replacing: true, meter: upMeter, mode: .auto)
        XCTAssertEqual(upMeter.bytes, Int64(uploadPayload.count), "Retries must not double-count upload progress bytes")

        let dstURL = scratch.appendingPathComponent("download-4.5m.bin")
        let dnMeter = TransferMeter()
        try await session.downloadFile(atPath: "/resilient.bin", to: dstURL, knownSize: Int64(downloadPayload.count), meter: dnMeter, mode: .auto)
        XCTAssertEqual(dnMeter.bytes, Int64(downloadPayload.count), "Retries must not double-count download progress bytes")
        XCTAssertEqual(try sha256Hex(of: dstURL), downloadExpectedSHA)

        let stats = server.metrics
        XCTAssertEqual(stats.putFaults, 2, "Expected both HTTP 500 (10060) and dropped-socket upload faults to fire")
        XCTAssertEqual(stats.getFaults, 2, "Expected both HTTP 503 and truncated-range download faults to fire")
        XCTAssertGreaterThanOrEqual(stats.putCalls, 8, "6 upload chunks + 2 retries = at least 8 PUT requests")
        XCTAssertGreaterThanOrEqual(stats.getCalls, 7, "5 download ranges + 2 retries = at least 7 GET requests")
        XCTAssertEqual(sha256Hex(stats.committed), uploadExpectedSHA)
    }
}
