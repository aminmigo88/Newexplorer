import Darwin
import Foundation
import Photos
import Security
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - USB Sharing Settings

struct USBSharePolicy: Sendable {
    var sharePhotos: Bool
    var shareAppFiles: Bool
    var shareOnMyIPhone: Bool
    var shareICloudDrive: Bool
}

@MainActor
final class USBSettings: ObservableObject {
    static let shared = USBSettings()
    nonisolated static let photosKey = "usbSharePhotos.v1"
    nonisolated static let appFilesKey = "usbShareAppFiles.v1"
    nonisolated static let onMyIPhoneKey = "usbShareOnMyIPhone.v1"
    nonisolated static let iCloudKey = "usbShareICloudDrive.v1"
    nonisolated static let wifiLinkKey = "usbWiFiLink.v1"
    nonisolated static let wifiLinkServerKey = "usbWiFiLinkServer.v1"

    private let defaults: UserDefaults

    @Published var sharePhotos: Bool { didSet { defaults.set(sharePhotos, forKey: Self.photosKey) } }
    @Published var shareAppFiles: Bool { didSet { defaults.set(shareAppFiles, forKey: Self.appFilesKey) } }
    @Published var shareOnMyIPhone: Bool { didSet { defaults.set(shareOnMyIPhone, forKey: Self.onMyIPhoneKey) } }
    @Published var shareICloudDrive: Bool { didSet { defaults.set(shareICloudDrive, forKey: Self.iCloudKey) } }
    /// "Let my PC browse over Wi-Fi": while USB Cable Mode runs, keep a link open to a saved Companion.
    @Published var wifiLink: Bool { didSet { defaults.set(wifiLink, forKey: Self.wifiLinkKey) } }
    /// The saved Companion (its `SavedWebDAVServer.id`) the Wi-Fi link goes to.
    @Published var wifiLinkServerID: String { didSet { defaults.set(wifiLinkServerID, forKey: Self.wifiLinkServerKey) } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        sharePhotos = defaults.object(forKey: Self.photosKey) as? Bool ?? true
        shareAppFiles = defaults.object(forKey: Self.appFilesKey) as? Bool ?? true
        shareOnMyIPhone = defaults.object(forKey: Self.onMyIPhoneKey) as? Bool ?? true
        shareICloudDrive = defaults.object(forKey: Self.iCloudKey) as? Bool ?? true
        wifiLink = defaults.object(forKey: Self.wifiLinkKey) as? Bool ?? false
        wifiLinkServerID = defaults.string(forKey: Self.wifiLinkServerKey) ?? ""
    }

    nonisolated static func currentPolicy(defaults: UserDefaults = .standard) -> USBSharePolicy {
        USBSharePolicy(
            sharePhotos: defaults.object(forKey: photosKey) as? Bool ?? true,
            shareAppFiles: defaults.object(forKey: appFilesKey) as? Bool ?? true,
            shareOnMyIPhone: defaults.object(forKey: onMyIPhoneKey) as? Bool ?? true,
            shareICloudDrive: defaults.object(forKey: iCloudKey) as? Bool ?? true
        )
    }
}

// MARK: - Dedicated OS Thread Async Bridge Helpers (NEVER call from GCD or Swift Cooperative Pool)

private final class USBResultBox<T>: @unchecked Sendable {
    var value: T?
}

private final class USBAsyncClosure<T>: @unchecked Sendable {
    let run: () async -> T
    init(_ run: @escaping () async -> T) { self.run = run }
}

private final class USBThrowingAsyncClosure<T>: @unchecked Sendable {
    let run: () async throws -> T
    init(_ run: @escaping () async throws -> T) { self.run = run }
}

private func usbRunAsyncBlocking<T>(_ work: @escaping () async -> T) -> T {
    let box = USBResultBox<T>()
    let closure = USBAsyncClosure(work)
    let sem = DispatchSemaphore(value: 0)
    Task {
        box.value = await closure.run()
        sem.signal()
    }
    sem.wait()
    return box.value!
}

private func usbRunThrowingAsyncBlocking<T>(_ work: @escaping () async throws -> T) throws -> T {
    let box = USBResultBox<Result<T, Error>>()
    let closure = USBThrowingAsyncClosure(work)
    let sem = DispatchSemaphore(value: 0)
    Task {
        do {
            box.value = .success(try await closure.run())
        } catch {
            box.value = .failure(error)
        }
        sem.signal()
    }
    sem.wait()
    return try box.value!.get()
}

// MARK: - POSIX Loopback Socket Primitives (127.0.0.1 only, never exposed to Wi-Fi)

private enum LoopbackSocket {
    static func bindAndListen(port: UInt16) throws -> (fd: Int32, actualPort: UInt16) {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)

        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            let err = errno
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EADDRINUSE)
        }
        guard Darwin.listen(fd, 64) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }

        // Keep listener non-blocking so poll()+accept() exits immediately on stop().
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &actual) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(fd, sa, &len)
            }
        }
        guard got == 0 else {
            let err = errno
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        return (fd, UInt16(bigEndian: actual.sin_port))
    }

    static func configureAccepted(_ fd: Int32, timeoutSeconds: Int = 300) {
        // Darwin accept() inherits O_NONBLOCK from the listening socket; restore blocking mode.
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 && (flags & O_NONBLOCK) != 0 {
            _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: max(0, timeoutSeconds), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    static func gracefulClose(_ fd: Int32) {
        Darwin.shutdown(fd, SHUT_WR)
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var drain = [UInt8](repeating: 0, count: 512)
        let deadline = Date().addingTimeInterval(0.05)
        while Date() < deadline {
            let rc = Darwin.poll(&pfd, 1, 10)
            if rc <= 0 { break }
            if (pfd.revents & Int16(POLLIN)) != 0 {
                let n = Darwin.recv(fd, &drain, drain.count, 0)
                if n <= 0 { break }
            } else {
                break
            }
        }
        Darwin.close(fd)
    }

    static func writeAll(fd: Int32, bytes: UnsafeRawPointer, count: Int) -> Bool {
        var sent = 0
        while sent < count {
            let n = Darwin.send(fd, bytes.advanced(by: sent), count - sent, 0)
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            sent += n
        }
        return true
    }

    static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            return writeAll(fd: fd, bytes: base, count: raw.count)
        }
    }

    static func isAlive(_ fd: Int32) -> Bool {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN | POLLERR | POLLHUP), revents: 0)
        let rc = Darwin.poll(&pfd, 1, 0)
        if rc < 0 { return false }
        if rc == 0 { return true }
        if (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 { return false }
        if (pfd.revents & Int16(POLLIN)) != 0 {
            var byte: UInt8 = 0
            let peek = Darwin.recv(fd, &byte, 1, MSG_PEEK)
            return peek > 0
        }
        return true
    }

    static func spliceBidirectional(_ a: Int32, _ b: Int32, onBeforeClose: (() -> Void)? = nil) {
        let done = DispatchSemaphore(value: 0)
        let copyOneWay: @Sendable (Int32, Int32) -> Void = { src, dst in
            let bufSize = 131_072
            let buf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 16)
            defer { buf.deallocate() }
            var hadError = false
            while true {
                let n = Darwin.recv(src, buf, bufSize, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    hadError = true
                    break
                }
                if n == 0 { break }
                if !writeAll(fd: dst, bytes: buf, count: n) {
                    hadError = true
                    break
                }
            }
            Darwin.shutdown(dst, hadError ? SHUT_RDWR : SHUT_WR)
        }

        Thread.detachNewThread {
            copyOneWay(a, b)
            done.signal()
        }
        copyOneWay(b, a)
        done.wait()
        onBeforeClose?()
        Darwin.close(a)
        Darwin.close(b)
    }
}

// MARK: - Direction 2: Pooled Reverse USB Tunnel (iPhone -> Windows PC over usbmuxd)

struct USBPeerInfo: Sendable, Equatable {
    let pcName: String
    let token: String
}

private final class USBReverseTunnel: @unchecked Sendable {
    private let condition = NSCondition()
    private var running = false
    private var reverseExitSem: DispatchSemaphore?
    private var proxyExitSem: DispatchSemaphore?
    private var idlePool: [Int32] = []
    private var activeFDs: Set<Int32> = []
    private var peerInfo: USBPeerInfo?
    private let onPeerChange: @Sendable (USBPeerInfo?, Int) -> Void

    private(set) var reversePort: UInt16 = 0
    private(set) var localProxyPort: UInt16 = 0

    init(onPeerChange: @escaping @Sendable (USBPeerInfo?, Int) -> Void) {
        self.onPeerChange = onPeerChange
    }

    func start(reversePort requestedPort: UInt16) throws {
        let (revFD, revPort) = try LoopbackSocket.bindAndListen(port: requestedPort)
        do {
            let (prxFD, prxPort) = try LoopbackSocket.bindAndListen(port: 0)
            let revSem = DispatchSemaphore(value: 0)
            let prxSem = DispatchSemaphore(value: 0)
            condition.lock()
            running = true
            reverseExitSem = revSem
            proxyExitSem = prxSem
            reversePort = revPort
            localProxyPort = prxPort
            condition.unlock()

            Thread.detachNewThread { [weak self] in
                defer {
                    Darwin.close(revFD)
                    revSem.signal()
                }
                self?.acceptReverseLoop(listenFD: revFD)
            }
            Thread.detachNewThread { [weak self] in
                defer {
                    Darwin.close(prxFD)
                    prxSem.signal()
                }
                self?.acceptLocalProxyLoop(listenFD: prxFD)
            }
        } catch {
            Darwin.close(revFD)
            throw error
        }
    }

    func stop() {
        condition.lock()
        running = false
        let revSem = reverseExitSem
        let prxSem = proxyExitSem
        reverseExitSem = nil
        proxyExitSem = nil
        let pooled = idlePool
        idlePool.removeAll()
        let active = Array(activeFDs)
        peerInfo = nil
        condition.broadcast()
        condition.unlock()

        for fd in active { Darwin.shutdown(fd, SHUT_RDWR) }
        for fd in pooled { Darwin.close(fd) }
        _ = revSem?.wait(timeout: .now() + 0.5)
        _ = prxSem?.wait(timeout: .now() + 0.5)
        onPeerChange(nil, 0)
    }

    private func isRunning() -> Bool {
        condition.lock()
        let r = running
        condition.unlock()
        return r
    }

    private func acceptReverseLoop(listenFD: Int32) {
        while isRunning() {
            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let rc = Darwin.poll(&pfd, 1, 25)
            if rc == 0 { continue }
            if rc < 0 {
                if errno == EINTR { continue }
                break
            }
            if (pfd.revents & Int16(POLLNVAL | POLLERR)) != 0 { break }
            if (pfd.revents & Int16(POLLIN)) == 0 { continue }

            var addr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(listenFD, sa, &len)
                }
            }
            if client < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                break
            }
            Thread.detachNewThread { [weak self] in
                guard let self else {
                    Darwin.close(client)
                    return
                }
                self.handleIncomingReverse(client)
            }
        }
    }

    private func handleIncomingReverse(_ fd: Int32) {
        LoopbackSocket.configureAccepted(fd, timeoutSeconds: 10)
        // Read 1-line greeting: "NX-REV 1 <pc_name_b64> <token>\r\n"
        var line = Data()
        var byte: UInt8 = 0
        while line.count < 1024 {
            let n = Darwin.recv(fd, &byte, 1, 0)
            if n <= 0 {
                Darwin.close(fd)
                return
            }
            if byte == 0x0A { break }
            if byte != 0x0D { line.append(byte) }
        }
        guard let text = String(data: line, encoding: .utf8) else {
            Darwin.close(fd)
            return
        }
        let parts = text.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 4, parts[0] == "NX-REV", parts[1] == "1" else {
            Darwin.close(fd)
            return
        }
        let pcName: String
        if let decoded = Data(base64Encoded: String(parts[2])),
           let nameStr = String(data: decoded, encoding: .utf8),
           !nameStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            pcName = nameStr
        } else {
            pcName = "Windows PC"
        }
        let token = String(parts[3])
        // Clear handshake timeout while sitting idle in standby pool; active timeout is applied on splice.
        LoopbackSocket.configureAccepted(fd, timeoutSeconds: 0)

        let info = USBPeerInfo(pcName: pcName, token: token)
        var dropped: [Int32] = []
        condition.lock()
        let count: Int
        if !running {
            dropped.append(fd)
            count = 0
        } else {
            idlePool.removeAll { existing in
                if LoopbackSocket.isAlive(existing) { return false }
                dropped.append(existing)
                return true
            }
            while idlePool.count >= 12 {
                dropped.append(idlePool.removeFirst())
            }
            idlePool.append(fd)
            peerInfo = info
            count = idlePool.count
            condition.signal()
        }
        condition.unlock()

        for d in dropped { Darwin.close(d) }
        if count > 0 {
            onPeerChange(info, count)
        }
    }

    private func popReverseConnection(waitSeconds: TimeInterval = 8.0) -> Int32? {
        let deadline = Date().addingTimeInterval(waitSeconds)
        while true {
            var candidate: Int32?
            var remaining = 0
            var currentPeer: USBPeerInfo?
            var dead: [Int32] = []
            var shouldExit = false

            condition.lock()
            if !running {
                shouldExit = true
            } else {
                while !idlePool.isEmpty {
                    let fd = idlePool.removeFirst()
                    if LoopbackSocket.isAlive(fd) {
                        candidate = fd
                        break
                    } else {
                        dead.append(fd)
                    }
                }
                remaining = idlePool.count
                currentPeer = peerInfo
                if candidate == nil {
                    if Date() >= deadline {
                        shouldExit = true
                    } else {
                        condition.wait(until: deadline)
                    }
                }
            }
            condition.unlock()

            for d in dead { Darwin.close(d) }
            if let fd = candidate {
                onPeerChange(currentPeer, remaining)
                var goByte: UInt8 = 0x01
                if LoopbackSocket.writeAll(fd: fd, bytes: &goByte, count: 1) {
                    return fd
                }
                Darwin.close(fd)
                continue
            }
            if shouldExit { return nil }
        }
    }

    private func acceptLocalProxyLoop(listenFD: Int32) {
        while isRunning() {
            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let rc = Darwin.poll(&pfd, 1, 25)
            if rc == 0 { continue }
            if rc < 0 {
                if errno == EINTR { continue }
                break
            }
            if (pfd.revents & Int16(POLLNVAL | POLLERR)) != 0 { break }
            if (pfd.revents & Int16(POLLIN)) == 0 { continue }

            var addr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let localClient = withUnsafeMutablePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(listenFD, sa, &len)
                }
            }
            if localClient < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                break
            }
            Thread.detachNewThread { [weak self] in
                guard let self else {
                    Darwin.close(localClient)
                    return
                }
                LoopbackSocket.configureAccepted(localClient, timeoutSeconds: 300)
                guard let usbFD = self.popReverseConnection(waitSeconds: 8.0) else {
                    Darwin.close(localClient)
                    return
                }
                LoopbackSocket.configureAccepted(usbFD, timeoutSeconds: 300)
                self.condition.lock()
                if !self.running {
                    self.condition.unlock()
                    Darwin.close(localClient)
                    Darwin.close(usbFD)
                    return
                }
                self.activeFDs.insert(localClient)
                self.activeFDs.insert(usbFD)
                self.condition.unlock()

                LoopbackSocket.spliceBidirectional(localClient, usbFD) { [weak self] in
                    guard let self else { return }
                    self.condition.lock()
                    self.activeFDs.remove(localClient)
                    self.activeFDs.remove(usbFD)
                    self.condition.unlock()
                }
            }
        }
    }
}

// MARK: - Direction 1: Loopback iPhone USB HTTP / Photos / Files / WebDAV Server (127.0.0.1:27889)

struct USBPaneFolderSnapshot: @unchecked Sendable {
    let id: String
    let title: String
    let url: URL
    let grant: FolderGrant
}

private struct ParsedHTTPRequest {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let leftoverBody: Data

    func header(_ key: String) -> String? {
        headers[key.lowercased()]
    }

    var contentLength: Int64? {
        header("content-length").flatMap(Int64.init)
    }

    var isChunked: Bool {
        header("transfer-encoding")?.lowercased().contains("chunked") == true
    }
}

// Receiver-reported USB Save to PC progress; bytes are written on the PC,
 // not estimated from preview reads or the phone's socket send buffer.
struct USBPCTransferSnapshot: Sendable, Equatable {
    let id: String
    let started: UInt64
    let name: String
    let index: Int
    let count: Int
    let bytes: Int64
    let total: Int64?
    let speed: Int64
    let state: String
    let direction: String

    var active: Bool { state == "preparing" || state == "copying" }
    var fraction: Double? {
        guard let total, total > 0 else { return nil }
        return min(1, max(0, Double(bytes) / Double(total)))
    }

    init?(query: [String: String]) {
        guard let id = query["id"], !id.isEmpty, id.count <= 128,
              let started = query["started"].flatMap(UInt64.init),
              let index = query["index"].flatMap(Int.init),
              let count = query["count"].flatMap(Int.init), index > 0, index <= count,
              let bytes = query["bytes"].flatMap(Int64.init), bytes >= 0,
              let speed = query["speed"].flatMap(Int64.init), speed >= 0,
              let state = query["state"], ["preparing", "copying", "done", "failed", "cancelled"].contains(state)
        else { return nil }
        self.id = id
        self.started = started
        self.name = String((query["name"] ?? "File").prefix(512))
        self.index = index
        self.count = count
        self.bytes = bytes
        self.total = query["total"].flatMap(Int64.init).flatMap { $0 >= 0 ? $0 : nil }
        self.speed = speed
        self.state = state
        self.direction = query["direction"] == "PC to iPhone" ? "PC to iPhone" : "iPhone to PC"
    }
}

struct USBPCTransferBar: View {
    let snapshot: USBPCTransferSnapshot
    @ObservedObject private var bridge = USBBridgeService.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label {
                Text((snapshot.direction == "PC to iPhone" ? "PC to iPhone" : "Save to PC") + " · " + snapshot.name).lineLimit(1)
            } icon: {
                Image(systemName: bridge.pcLinkIsWiFiOnly ? "wifi" : "cable.connector")
                    .foregroundStyle(Seaglass.accent)
                    .symbolEffect(.pulse, isActive: snapshot.active)
            }
            .font(.caption.weight(.semibold))
            if let fraction = snapshot.fraction {
                ProgressView(value: fraction).tint(Seaglass.accent).animation(.linear(duration: 0.25), value: fraction)
            }
            else if snapshot.active { ProgressView().controlSize(.small) }
            let bytes = ByteCountFormatter.string(fromByteCount: snapshot.bytes, countStyle: .file)
            let total = snapshot.total.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—"
            let percent = snapshot.fraction.map { String(format: " · %.0f%%", $0 * 100) } ?? ""
            let speed = String(format: " · %.2f MB/s", Double(snapshot.speed) / 1_000_000)
            Text("\(snapshot.index)/\(snapshot.count) · \(bytes) / \(total)" + percent + (snapshot.active ? speed : " · " + snapshot.state.capitalized))
                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .seaglassSurface()
        .padding(.horizontal, 8)
        .accessibilityIdentifier("usb-pc-transfer")
    }
}

// The upload receiver measures actual staged disk writes, not socket send-buffer progress.
private final class USBIncomingUpload: @unchecked Sendable {
    private let lock = NSLock()
    private let id: String
    private let name: String
    private let started: UInt64
    private let index: Int
    private let count: Int
    private let total: Int64?
    private let clock = ProcessInfo.processInfo.systemUptime
    private var bytes: Int64 = 0
    private var state = "copying"
    private var cancelled = false
    private var updateTime: TimeInterval = 0

    init?(query: [String: String], name: String, total: Int64?) {
        guard let id = query["job"], !id.isEmpty, id.count <= 128,
              let index = query["index"].flatMap(Int.init),
              let count = query["count"].flatMap(Int.init), index > 0, count >= index
        else { return nil }
        self.id = id
        self.name = String(name.prefix(512))
        self.index = index
        self.count = count
        self.total = total
        self.started = UInt64(Date().timeIntervalSince1970 * 1000)
    }

    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() -> Bool {
        lock.withLock {
            guard state == "copying" else { return false }
            cancelled = true
            return true
        }
    }
    func snapshot() -> USBPCTransferSnapshot {
        lock.withLock {
            let elapsed = max(0.25, ProcessInfo.processInfo.systemUptime - clock)
            return USBPCTransferSnapshot(query: [
                "id": id, "started": String(started), "name": name,
                "index": String(index), "count": String(count), "bytes": String(bytes),
                "total": total.map { String($0) } ?? "", "speed": String(Int64(Double(bytes) / elapsed)),
                "state": state, "direction": "PC to iPhone"
            ])!
        }
    }
    func advance(_ count: Int) -> Bool {
        lock.withLock {
            bytes += Int64(count)
            let now = ProcessInfo.processInfo.systemUptime
            guard now - updateTime >= 0.3 else { return false }
            updateTime = now
            return true
        }
    }
    func finish(success: Bool) {
        lock.withLock { state = success ? "done" : cancelled ? "cancelled" : "failed" }
    }
}

// How a staged upload from the PC ends when it can't be kept: a cancel from the PC is 409, a broken stream 400.
enum USBUploadOutcome {
    struct Failure: Equatable { let status: Int; let reason: String; let body: String }
    static func failure(cancelled: Bool, written: Bool, synced: Bool) -> Failure? {
        if cancelled { return Failure(status: 409, reason: "Conflict", body: "Upload cancelled.") }
        if !written || !synced { return Failure(status: 400, reason: "Bad Request", body: "Incomplete upload stream.") }
        return nil
    }
}

private final class USBHTTPServer: @unchecked Sendable {
    private let uploadLock = NSLock()
    private var uploads: [String: USBIncomingUpload] = [:]
    /// After this many different wrong PINs the iPhone makes a new PIN (the same wrong PIN sent again counts once).
    static let maxDifferentWrongPins = 10

    private let lock = NSLock()
    private var running = false
    private var exitSem: DispatchSemaphore?
    private var pin: String
    private var wrongPins = Set<String>()
    private let paneProvider: @MainActor () -> [USBPaneFolderSnapshot]
    private let onActivity: @Sendable () -> Void
    private let onPinRotated: @Sendable (String) -> Void
    private let onTransferStatus: @Sendable (USBPCTransferSnapshot) -> Void

    private(set) var port: UInt16 = 0

    init(pin: String,
         paneProvider: @escaping @MainActor () -> [USBPaneFolderSnapshot],
         onActivity: @escaping @Sendable () -> Void,
         onPinRotated: @escaping @Sendable (String) -> Void,
         onTransferStatus: @escaping @Sendable (USBPCTransferSnapshot) -> Void) {
        self.pin = pin
        self.paneProvider = paneProvider
        self.onActivity = onActivity
        self.onPinRotated = onPinRotated
        self.onTransferStatus = onTransferStatus
    }

    func updatePin(_ newPin: String) {
        lock.withLock {
            pin = newPin
            wrongPins.removeAll()
        }
    }

    /// Checks a PIN sent in a header. The tenth different wrong PIN replaces the PIN with a new one.
    private func pinMatches(_ supplied: String) -> Bool {
        var rotated: String?
        let ok = lock.withLock { () -> Bool in
            if Self.constantTimeEqual(supplied, pin) { return true }
            wrongPins.insert(String(supplied.prefix(64)))
            if wrongPins.count >= Self.maxDifferentWrongPins {
                var fresh = USBBridgeService.generateSixDigitPin()
                while fresh == pin { fresh = USBBridgeService.generateSixDigitPin() }
                pin = fresh
                wrongPins.removeAll()
                rotated = fresh
            }
            return false
        }
        if let rotated { onPinRotated(rotated) }
        return ok
    }

    func start(port requestedPort: UInt16) throws {
        let (fd, actualPort) = try LoopbackSocket.bindAndListen(port: requestedPort)
        let sem = DispatchSemaphore(value: 0)
        lock.withLock {
            running = true
            exitSem = sem
            port = actualPort
        }
        Thread.detachNewThread { [weak self] in
            defer {
                Darwin.close(fd)
                sem.signal()
            }
            self?.acceptLoop(listenFD: fd)
        }
    }

    func stop() {
        let sem = lock.withLock { () -> DispatchSemaphore? in
            running = false
            let old = exitSem
            exitSem = nil
            return old
        }
        _ = sem?.wait(timeout: .now() + 0.5)
    }

    private func isRunning() -> Bool {
        lock.withLock { running }
    }

    private func acceptLoop(listenFD: Int32) {
        while isRunning() {
            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let rc = Darwin.poll(&pfd, 1, 25)
            if rc == 0 { continue }
            if rc < 0 {
                if errno == EINTR { continue }
                break
            }
            if (pfd.revents & Int16(POLLNVAL | POLLERR)) != 0 { break }
            if (pfd.revents & Int16(POLLIN)) == 0 { continue }

            var addr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(listenFD, sa, &len)
                }
            }
            if client < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                break
            }
            Thread.detachNewThread { [weak self] in
                guard let self else {
                    Darwin.close(client)
                    return
                }
                LoopbackSocket.configureAccepted(client, timeoutSeconds: 180)
                self.handleClient(client)
                LoopbackSocket.gracefulClose(client)
            }
        }
    }

    private func handleClient(_ fd: Int32) {
        guard let req = readRequestHeader(fd: fd) else { return }

        // 1. Unauthenticated minimal health probe (reveals zero user data).
        if req.method == "GET" && req.path == "/_nx_usb/ping" {
            let ver = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.52"
            let payload: [String: Any] = ["app": "NewExplorer", "version": ver, "requires_pin": true]
            sendJSON(fd: fd, status: 200, object: payload)
            return
        }

        // 2. Constant-time PIN authentication required for every other route. The PIN only travels in a
        // header (X-NX-Pin, Bearer, or as the password of WebDAV Basic sign-in), never in a link.
        let isDAV = req.path == "/dav" || req.path.hasPrefix("/dav/")
        guard let supplied = Self.suppliedPin(xNXPin: req.header("x-nx-pin"), authorization: req.header("authorization")),
              pinMatches(supplied) else {
            // WebDAV apps on the PC ask for a password when they see this challenge; the dashboard's own
            // requests get no challenge, so the browser doesn't show its sign-in box.
            let challenge = isDAV ? ["WWW-Authenticate": "Basic realm=\"NewExplorer iPhone (USB)\", charset=\"UTF-8\""] : [:]
            sendBytes(fd: fd, status: 401, reason: "Unauthorized", contentType: "text/plain; charset=utf-8",
                      data: Data("Invalid or missing pairing PIN.".utf8), extraHeaders: challenge)
            return
        }

        onActivity()

        // 3. WebDAV over USB (`/dav` or `/dav/...`).
        if isDAV {
            handleWebDAV(fd: fd, req: req)
            return
        }

        // 4. Structured USB REST API (`/_nx_usb/...`).
        switch (req.method, req.path) {
        case ("POST", "/_nx_usb/transfer-status"):
            guard let snapshot = USBPCTransferSnapshot(query: req.query) else {
                sendText(fd: fd, status: 400, reason: "Bad Request", body: "Invalid transfer snapshot.")
                return
            }
            onTransferStatus(snapshot)
            sendJSON(fd: fd, status: 200, object: ["ok": true])
        case ("GET", "/_nx_usb/roots"):
            handleRoots(fd: fd)
        case ("GET", "/_nx_usb/photos/albums"):
            handlePhotoAlbums(fd: fd)
        case ("GET", "/_nx_usb/photos/items"):
            handlePhotoItems(fd: fd, req: req)
        case ("GET", "/_nx_usb/photos/thumb"):
            handlePhotoThumb(fd: fd, req: req)
        case ("GET", "/_nx_usb/photos/download"), ("HEAD", "/_nx_usb/photos/download"):
            handlePhotoDownload(fd: fd, req: req, headOnly: req.method == "HEAD")
        case ("GET", "/_nx_usb/files/list"):
            handleFilesList(fd: fd, req: req)
        case ("GET", "/_nx_usb/files/search"):
            handleFilesSearch(fd: fd, req: req)
        case ("GET", "/_nx_usb/files/download"), ("HEAD", "/_nx_usb/files/download"):
            handleFilesDownload(fd: fd, req: req, headOnly: req.method == "HEAD")
        case ("GET", "/_nx_usb/upload-status"):
            guard let id = req.query["job"], let job = uploadLock.withLock({ uploads[id] }) else {
                sendJSON(fd: fd, status: 200, object: ["state": "idle"])
                return
            }
            let s = job.snapshot()
            var payload: [String: Any] = ["id":s.id,"name":s.name,"index":s.index,"count":s.count,"bytes":s.bytes,"speed":s.speed,"state":s.state,"direction":s.direction,"cancel_requested":job.isCancelled]
            if let total = s.total { payload["total"] = total } else { payload["total"] = NSNull() }
            sendJSON(fd: fd, status: 200, object: payload)
        case ("POST", "/_nx_usb/upload-cancel"):
            let ok = req.query["job"].flatMap { id in uploadLock.withLock { uploads[id] } }?.cancel() ?? false
            sendJSON(fd: fd, status: ok ? 200 : 409, object: ["ok":ok])
        case ("PUT", "/_nx_usb/files/upload"):
            handleFilesUpload(fd: fd, req: req)
        case ("POST", "/_nx_usb/files/mkdir"):
            handleFilesMkdir(fd: fd, req: req)
        case ("POST", "/_nx_usb/files/rename"):
            handleFilesRename(fd: fd, req: req)
        case ("DELETE", "/_nx_usb/files/item"):
            handleFilesDelete(fd: fd, req: req)
        default:
            sendText(fd: fd, status: 404, reason: "Not Found", body: "Not Found")
        }
    }

    // MARK: Roots & Path Resolution

    private enum ResolvedRoot {
        case folder(url: URL, grant: FolderGrant?, title: String)
        case place(Place, title: String)
    }

    private func availableRoots() -> [(id: String, title: String, isPhotos: Bool)] {
        let policy = USBSettings.currentPolicy()
        var out: [(String, String, Bool)] = []
        if policy.sharePhotos {
            let auth = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if auth == .authorized || auth == .limited {
                out.append(("photos", "Photos", true))
            }
        }
        if policy.shareAppFiles {
            out.append(("app_files", "App files", false))
        }
        if policy.shareOnMyIPhone {
            out.append(("on_my_iphone", "On My iPhone", false))
        }
        if policy.shareICloudDrive {
            out.append(("icloud_drive", "iCloud Drive", false))
        }
        let provider = paneProvider
        let panes = usbRunAsyncBlocking { await MainActor.run { provider() } }
        for pane in panes {
            out.append((pane.id, pane.title, false))
        }
        return out
    }

    private func resolveRoot(_ rootID: String) -> ResolvedRoot? {
        let policy = USBSettings.currentPolicy()
        switch rootID {
        case "app_files":
            guard policy.shareAppFiles else { return nil }
            let docs = Location.documents
            try? Files.fm.createDirectory(at: docs, withIntermediateDirectories: true)
            return .folder(url: docs, grant: nil, title: "App files")
        case "on_my_iphone":
            guard policy.shareOnMyIPhone else { return nil }
            return .place(.onMyIPhone, title: "On My iPhone")
        case "icloud_drive":
            guard policy.shareICloudDrive else { return nil }
            return .place(.iCloudDrive, title: "iCloud Drive")
        default:
            let provider = paneProvider
            let panes = usbRunAsyncBlocking { await MainActor.run { provider() } }
            if let matched = panes.first(where: { $0.id == rootID }) {
                return .folder(url: matched.url, grant: matched.grant, title: matched.title)
            }
            return nil
        }
    }

    /// Resolves a jailed path inside a physical folder root (blocking traversal & escaping symlinks).
    private func resolveJailedLocal(rootURL: URL, logicalPath: String) throws -> (norm: String, url: URL) {
        let norm = try Self.normalizeLogicalPath(logicalPath)
        let canonRoot = rootURL.standardizedFileURL.resolvingSymlinksInPath()
        if norm == "/" { return ("/", canonRoot) }
        let parts = norm.split(separator: "/").map(String.init)
        var current = canonRoot
        for (idx, seg) in parts.enumerated() {
            let safe = try safeName(seg)
            let candidate = current.appendingPathComponent(safe)
            var isDir: ObjCBool = false
            if Files.fm.fileExists(atPath: candidate.path, isDirectory: &isDir) {
                if let vals = try? candidate.resourceValues(forKeys: [.isSymbolicLinkKey]), vals.isSymbolicLink == true {
                    throw ExplorerError("Symbolic links cannot be accessed over USB.")
                }
                let resolved = candidate.standardizedFileURL.resolvingSymlinksInPath()
                let rootPrefix = canonRoot.path.hasSuffix("/") ? canonRoot.path : canonRoot.path + "/"
                guard resolved.path == canonRoot.path || resolved.path.hasPrefix(rootPrefix) else {
                    throw ExplorerError("Path escapes shared folder.")
                }
                current = resolved
            } else {
                for rest in parts[idx...] {
                    let s = try safeName(rest)
                    current = current.appendingPathComponent(s)
                }
                break
            }
        }
        return (norm, current)
    }

    /// Resolves a root + logical path into a physical URL + lifetime-holding FolderGrant (or Place root).
    private enum ResolvedTarget {
        case placeVirtualRoot(Place)
        case local(url: URL, keep: FolderGrant?, norm: String)
    }

    private func resolveTarget(rootID: String, logicalPath: String) throws -> ResolvedTarget {
        guard let root = resolveRoot(rootID) else {
            throw ExplorerError("Requested iPhone location is unavailable or disabled.")
        }
        let norm = try Self.normalizeLogicalPath(logicalPath)
        switch root {
        case let .folder(url, grant, _):
            let resolved = try resolveJailedLocal(rootURL: url, logicalPath: norm)
            return .local(url: resolved.url, keep: grant, norm: resolved.norm)
        case let .place(place, _):
            if norm == "/" {
                return .placeVirtualRoot(place)
            }
            let parts = norm.split(separator: "/").map(String.init)
            let topName = parts[0]
            let subRel = parts.count > 1 ? "/" + parts.dropFirst().joined(separator: "/") : "/"
            let entries = try usbRunThrowingAsyncBlocking { try await Places.shared.entries(for: place) }
            if let matched = entries.first(where: { $0.name == topName }) {
                if let loc = usbRunAsyncBlocking({ await MainActor.run { Places.shared.location(for: matched, in: place) } }),
                   case let .folder(grant, folderURL) = loc {
                    let resolved = try resolveJailedLocal(rootURL: folderURL, logicalPath: subRel)
                    return .local(url: resolved.url, keep: grant, norm: norm)
                }
            }
            // Fallback to top-level place root (e.g. creating a new file or folder at top of On My iPhone).
            if let topGrant = usbRunAsyncBlocking({ await MainActor.run { Places.shared.root(place) } }) {
                let resolved = try resolveJailedLocal(rootURL: topGrant.url, logicalPath: norm)
                return .local(url: resolved.url, keep: topGrant, norm: resolved.norm)
            }
            throw ExplorerError("Top-level folder of \(place.title) has not been granted in NewExplorer.")
        }
    }

    // MARK: REST API Handlers

    private func handleRoots(fd: Int32) {
        let list = availableRoots()
        let jsonList: [[String: Any]] = list.map { ["id": $0.id, "title": $0.title, "is_photos": $0.isPhotos] }
        sendJSON(fd: fd, status: 200, object: ["roots": jsonList])
    }

    private func handlePhotoAlbums(fd: Int32) {
        let policy = USBSettings.currentPolicy()
        guard policy.sharePhotos else {
            sendText(fd: fd, status: 403, reason: "Forbidden", body: "Photos USB sharing is turned off in NewExplorer.")
            return
        }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else {
            sendText(fd: fd, status: 403, reason: "Forbidden", body: "Allow Photos access in NewExplorer first.")
            return
        }
        do {
            let entries = try usbRunThrowingAsyncBlocking { try await PhotosAccess.folders() }
            let albums: [[String: Any]] = entries.map { e in
                let shortID: String
                let builtin: Bool
                if e.id.hasPrefix("photos:album:") {
                    shortID = "album:" + String(e.id.dropFirst("photos:album:".count))
                    builtin = false
                } else {
                    shortID = String(e.id.dropFirst("photos:".count))
                    builtin = true
                }
                var dict: [String: Any] = ["id": shortID, "title": e.name, "builtin": builtin]
                if let note = e.note, let firstWord = note.split(separator: " ").first, let n = Int(firstWord) {
                    dict["count"] = n
                }
                return dict
            }
            sendJSON(fd: fd, status: 200, object: ["albums": albums])
        } catch {
            sendText(fd: fd, status: 500, reason: "Internal Server Error", body: error.localizedDescription)
        }
    }

    private func handlePhotoItems(fd: Int32, req: ParsedHTTPRequest) {
        let policy = USBSettings.currentPolicy()
        guard policy.sharePhotos else {
            sendText(fd: fd, status: 403, reason: "Forbidden", body: "Photos USB sharing is disabled.")
            return
        }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else {
            sendText(fd: fd, status: 403, reason: "Forbidden", body: "Photos access not authorized.")
            return
        }
        let albumParam = req.query["album"] ?? "all"
        let folder: PhotoFolder
        switch albumParam {
        case "all": folder = .all
        case "pictures": folder = .pictures
        case "videos": folder = .videos
        case "screenshots": folder = .screenshots
        case "others": folder = .others
        default:
            if albumParam.hasPrefix("album:") {
                folder = .album(id: String(albumParam.dropFirst("album:".count)), name: "Album")
            } else {
                folder = .all
            }
        }
        let offset = max(0, Int(req.query["offset"] ?? "0") ?? 0)
        let limit = max(1, min(Int(req.query["limit"] ?? "120") ?? 120, 400))
        let search = (req.query["q"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let kind = (req.query["kind"] ?? "all").lowercased()

        do {
            let allEntries = try usbRunThrowingAsyncBlocking { try await PhotosAccess.list(folder, limit: nil, oldestFirst: false) }
            var assetMap: [String: PHAsset] = [:]
            if kind != "all" {
                let allIDs = allEntries.map { $0.id }
                PHAsset.fetchAssets(withLocalIdentifiers: allIDs, options: nil).enumerateObjects { asset, _, _ in
                    assetMap[asset.localIdentifier] = asset
                }
            }
            let filtered = allEntries.filter { e in
                if !search.isEmpty && !e.name.localizedCaseInsensitiveContains(search) { return false }
                if kind == "photo" { return assetMap[e.id]?.mediaType != .video }
                if kind == "video" { return assetMap[e.id]?.mediaType == .video }
                return true
            }
            let total = filtered.count
            let start = min(offset, total)
            let end = min(start + limit, total)
            let slice = Array(filtered[start..<end])

            if assetMap.isEmpty && !slice.isEmpty {
                let ids = slice.map { $0.id }
                PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { asset, _, _ in
                    assetMap[asset.localIdentifier] = asset
                }
            }

            let items: [[String: Any]] = slice.map { e in
                let asset = assetMap[e.id]
                let isVid = asset?.mediaType == .video
                var dict: [String: Any] = [
                    "id": e.id,
                    "name": e.name,
                    "is_video": isVid,
                ]
                if let d = e.date { dict["date"] = d.timeIntervalSince1970 }
                if let asset {
                    dict["width"] = asset.pixelWidth
                    dict["height"] = asset.pixelHeight
                    if isVid {
                        dict["duration"] = asset.duration
                    }
                }
                return dict
            }
            sendJSON(fd: fd, status: 200, object: [
                "total": total,
                "has_more": end < total,
                "items": items,
            ])
        } catch {
            sendText(fd: fd, status: 500, reason: "Internal Server Error", body: error.localizedDescription)
        }
    }

    /// A small JPEG of the photo. With `network` false, only what is saved on this iPhone is used.
    static func photoThumbJPEG(asset: PHAsset, size: Int, network: Bool, timeout: TimeInterval) -> Data? {
        let box = USBResultBox<Data>()
        let sem = DispatchSemaphore(value: 0)
        let resumed = USBOnceFlag()
        let opts = PHImageRequestOptions()
        opts.deliveryMode = .highQualityFormat
        opts.resizeMode = .fast
        opts.isNetworkAccessAllowed = network
        opts.isSynchronous = false
        PHImageManager.default().requestImage(
            for: asset,
            targetSize: CGSize(width: size, height: size),
            contentMode: .aspectFill,
            options: opts
        ) { image, info in
            let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) == true
            let cancelled = (info?[PHImageCancelledKey] as? Bool) == true
            let hasError = info?[PHImageErrorKey] != nil
            if degraded && !cancelled && !hasError && network { return }
            guard resumed.claim() else { return }
            box.value = image?.jpegData(compressionQuality: 0.78)
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + timeout)
        return box.value
    }

    private func handlePhotoThumb(fd: Int32, req: ParsedHTTPRequest) {
        guard let assetID = req.query["id"], !assetID.isEmpty else {
            sendText(fd: fd, status: 400, reason: "Bad Request", body: "Missing photo id.")
            return
        }
        let size = max(64, min(Int(req.query["size"] ?? "320") ?? 320, 800))
        let result = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil)
        guard let asset = result.firstObject else {
            sendText(fd: fd, status: 404, reason: "Not Found", body: "Photo not found.")
            return
        }

        // Use the preview already saved on this iPhone first, so browsing doesn't download each
        // full photo from iCloud just to make a small picture. Only if there is none, ask iCloud.
        let jpeg = Self.photoThumbJPEG(asset: asset, size: size, network: false, timeout: 10)
            ?? Self.photoThumbJPEG(asset: asset, size: size, network: true, timeout: 30)
        guard let jpegData = jpeg else {
            sendText(fd: fd, status: 404, reason: "Not Found", body: "Thumbnail unavailable.")
            return
        }
        sendBytes(fd: fd, status: 200, reason: "OK", contentType: "image/jpeg", data: jpegData, extraHeaders: [
            "Cache-Control": "private, max-age=300",
        ])
    }

    private func handlePhotoDownload(fd: Int32, req: ParsedHTTPRequest, headOnly: Bool) {
        guard let assetID = req.query["id"], !assetID.isEmpty else {
            sendText(fd: fd, status: 400, reason: "Bad Request", body: "Missing photo id.")
            return
        }
        let format = (req.query["format"] ?? "original").lowercased()
        let asAttachment = req.query["download"] == "1"
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil)
        guard let asset = fetched.firstObject else {
            sendText(fd: fd, status: 404, reason: "Not Found", body: "Photo not found.")
            return
        }

        do {
            let ws = try Files.workspace()
            Files.protectWorkspace(ws)
            defer {
                Files.releaseWorkspace(ws)
                try? Files.fm.removeItem(at: ws)
            }
            let entry = Entry(
                id: asset.localIdentifier,
                name: asset.localIdentifier,
                isFolder: false,
                bytes: nil,
                date: asset.creationDate,
                isPhoto: true
            )
            var fileURL = try usbRunThrowingAsyncBlocking { try await PhotosAccess.export(entry, into: ws) }
            if format == "jpeg",
               asset.mediaType == .image,
               let jpgName = PhotosAccess.jpegConvertedName(fileURL.lastPathComponent) {
                let jpgURL = ws.appendingPathComponent(jpgName)
                if (try? PhotosAccess.convertHEICToJPEG(fileURL, to: jpgURL)) != nil {
                    fileURL = jpgURL
                }
            }
            streamLocalFile(fd: fd, url: fileURL, req: req, headOnly: headOnly, asAttachment: asAttachment)
        } catch {
            sendText(fd: fd, status: 500, reason: "Internal Server Error", body: error.localizedDescription)
        }
    }

    private func handleFilesList(fd: Int32, req: ParsedHTTPRequest) {
        let rootID = req.query["root"] ?? "app_files"
        let path = req.query["path"] ?? "/"
        do {
            let target = try resolveTarget(rootID: rootID, logicalPath: path)
            let rows: [[String: Any]]
            switch target {
            case let .placeVirtualRoot(place):
                let entries = try usbRunThrowingAsyncBlocking { try await Places.shared.entries(for: place) }
                rows = entries.filter { !$0.name.hasPrefix(".NX-") }.map { e in
                    var d: [String: Any] = [
                        "name": e.name,
                        "path": "/" + e.name,
                        "is_dir": e.isFolder,
                        "size": e.bytes ?? 0,
                        "in_cloud": e.inCloud,
                    ]
                    if let dt = e.date { d["mtime"] = dt.timeIntervalSince1970 }
                    if let note = e.note { d["note"] = note }
                    return d
                }
            case let .local(url, keep, norm):
                _ = keep
                let items = try Files.read(url) { try Directory.localEntries($0) }
                rows = items.filter { !$0.name.hasPrefix(".NX-") }.map { e in
                    let itemPath = norm == "/" ? "/" + e.name : norm + "/" + e.name
                    var d: [String: Any] = [
                        "name": e.name,
                        "path": itemPath,
                        "is_dir": e.isFolder,
                        "size": e.bytes ?? 0,
                        "in_cloud": e.inCloud,
                    ]
                    if let dt = e.date { d["mtime"] = dt.timeIntervalSince1970 }
                    return d
                }
            }
            sendJSON(fd: fd, status: 200, object: ["entries": rows])
        } catch {
            sendText(fd: fd, status: 400, reason: "Bad Request", body: error.localizedDescription)
        }
    }

    private func handleFilesSearch(fd: Int32, req: ParsedHTTPRequest) {
        let rootID = req.query["root"] ?? "app_files"
        let path = req.query["path"] ?? "/"
        let query = (req.query["q"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            sendJSON(fd: fd, status: 200, object: ["results": []])
            return
        }
        do {
            let target = try resolveTarget(rootID: rootID, logicalPath: path)
            var results: [[String: Any]] = []
            var queue: [(url: URL, rel: String, keep: FolderGrant?)] = []
            switch target {
            case let .placeVirtualRoot(place):
                let entries = try usbRunThrowingAsyncBlocking { try await Places.shared.entries(for: place) }
                for e in entries where !e.name.hasPrefix(".NX-") {
                    if e.name.localizedCaseInsensitiveContains(query) {
                        var d: [String: Any] = [
                            "name": e.name,
                            "path": "/" + e.name,
                            "is_dir": e.isFolder,
                            "size": e.bytes ?? 0,
                            "note": place.title,
                        ]
                        if let dt = e.date { d["mtime"] = dt.timeIntervalSince1970 }
                        results.append(d)
                    }
                    if e.isFolder,
                       let loc = usbRunAsyncBlocking({ await MainActor.run { Places.shared.location(for: e, in: place) } }),
                       case let .folder(grant, url) = loc {
                        queue.append((url, "/" + e.name, grant))
                    }
                }
            case let .local(url, keep, norm):
                queue.append((url, norm, keep))
            }

            var visited = 0
            while !queue.isEmpty && visited < 1500 && results.count < 500 {
                let current = queue.removeFirst()
                visited += 1
                guard let items = try? Files.read(current.url, { try Directory.localEntries($0) }) else { continue }
                for item in items where !item.name.hasPrefix(".NX-") {
                    let childPath = current.rel == "/" ? "/" + item.name : current.rel + "/" + item.name
                    if item.name.localizedCaseInsensitiveContains(query) {
                        var d: [String: Any] = [
                            "name": item.name,
                            "path": childPath,
                            "is_dir": item.isFolder,
                            "size": item.bytes ?? 0,
                            "note": current.rel,
                        ]
                        if let dt = item.date { d["mtime"] = dt.timeIntervalSince1970 }
                        results.append(d)
                        if results.count >= 500 { break }
                    }
                    if item.isFolder {
                        let childURL = current.url.appendingPathComponent(item.name)
                        if (try? childURL.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true {
                            queue.append((childURL, childPath, current.keep))
                        }
                    }
                }
            }
            sendJSON(fd: fd, status: 200, object: ["results": results])
        } catch {
            sendText(fd: fd, status: 400, reason: "Bad Request", body: error.localizedDescription)
        }
    }

    private func handleFilesDownload(fd: Int32, req: ParsedHTTPRequest, headOnly: Bool) {
        let rootID = req.query["root"] ?? "app_files"
        let path = req.query["path"] ?? "/"
        let asAttachment = req.query["download"] == "1"
        do {
            let target = try resolveTarget(rootID: rootID, logicalPath: path)
            guard case let .local(url, keep, _) = target else {
                sendText(fd: fd, status: 400, reason: "Bad Request", body: "Cannot download a virtual root.")
                return
            }
            withExtendedLifetime(keep) {
                streamLocalFile(fd: fd, url: url, req: req, headOnly: headOnly, asAttachment: asAttachment)
            }
        } catch {
            sendText(fd: fd, status: 404, reason: "Not Found", body: error.localizedDescription)
        }
    }

    private func handleFilesUpload(fd: Int32, req: ParsedHTTPRequest) {
        let rootID = req.query["root"] ?? "app_files"
        let path = req.query["path"] ?? "/"
        let overwrite: Bool
        if let q = req.query["overwrite"] {
            overwrite = q == "1" || q.lowercased() == "true"
        } else {
            overwrite = req.header("overwrite")?.uppercased() != "F"
        }
        performStagedUpload(fd: fd, req: req, rootID: rootID, logicalPath: path, overwrite: overwrite)
    }

    private func performStagedUpload(fd: Int32, req: ParsedHTTPRequest, rootID: String, logicalPath: String, overwrite: Bool) {
        let upload = USBIncomingUpload(query: req.query, name: (logicalPath as NSString).lastPathComponent, total: req.contentLength)
        var success = false
        if let upload, let id = req.query["job"] {
            let accepted = uploadLock.withLock {
                uploads = uploads.filter { $0.value.snapshot().active }
                guard uploads.isEmpty else { return false }
                uploads[id] = upload
                return true
            }
            guard accepted else {
                sendJSON(fd: fd, status: 409, object: ["error": "Another upload is active"])
                return
            }
            onTransferStatus(upload.snapshot())
        }
        defer {
            if let upload {
                upload.finish(success: success)
                onTransferStatus(upload.snapshot())
            }
        }
        do {
            let target = try resolveTarget(rootID: rootID, logicalPath: logicalPath)
            guard case let .local(destURL, keep, norm) = target, norm != "/" else {
                sendText(fd: fd, status: 403, reason: "Forbidden", body: "Choose a target file path inside a writable folder.")
                return
            }
            _ = keep
            let parentDir = destURL.deletingLastPathComponent()
            var isDir: ObjCBool = false
            guard Files.fm.fileExists(atPath: parentDir.path, isDirectory: &isDir), isDir.boolValue else {
                sendText(fd: fd, status: 409, reason: "Conflict", body: "Parent folder does not exist.")
                return
            }
            let existed = Files.fm.fileExists(atPath: destURL.path)
            if existed && !overwrite {
                sendText(fd: fd, status: 412, reason: "Precondition Failed", body: "Destination file already exists.")
                return
            }

            if req.header("expect")?.lowercased().contains("100-continue") == true {
                _ = LoopbackSocket.writeAll(fd: fd, data: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
            }

            let stageURL = parentDir.appendingPathComponent(".NX-usb-\(UUID().uuidString)")
            let outFD = Darwin.open(stageURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            guard outFD >= 0 else {
                sendText(fd: fd, status: 500, reason: "Internal Server Error", body: "Could not create staged upload file.")
                return
            }
            let writeOk = streamRequestBodyToFD(clientFD: fd, req: req, outFD: outFD, onWrite: { count in
                if let upload, upload.advance(count) { onTransferStatus(upload.snapshot()) }
                return upload?.isCancelled != true
            })
            let syncOk = Darwin.fsync(outFD) == 0
            Darwin.close(outFD)
            if let failure = USBUploadOutcome.failure(cancelled: upload?.isCancelled == true, written: writeOk, synced: syncOk) {
                // Nothing is kept. A cancel from the PC is reported as a cancel, not as a broken upload.
                try? Files.fm.removeItem(at: stageURL)
                sendText(fd: fd, status: failure.status, reason: failure.reason, body: failure.body)
                return
            }

            // Atomic replace with backup & rollback so existing files are preserved on failure.
            if Files.fm.fileExists(atPath: destURL.path) {
                if !overwrite {
                    try? Files.fm.removeItem(at: stageURL)
                    sendText(fd: fd, status: 412, reason: "Precondition Failed", body: "Destination file already exists.")
                    return
                }
                let backupURL = parentDir.appendingPathComponent(".NX-bak-\(UUID().uuidString)")
                do {
                    try Files.fm.moveItem(at: destURL, to: backupURL)
                    do {
                        try Files.fm.moveItem(at: stageURL, to: destURL)
                        try? Files.fm.removeItem(at: backupURL)
                    } catch {
                        try? Files.fm.moveItem(at: backupURL, to: destURL)
                        try? Files.fm.removeItem(at: stageURL)
                        throw error
                    }
                } catch {
                    try? Files.fm.removeItem(at: stageURL)
                    throw error
                }
            } else {
                try Files.fm.moveItem(at: stageURL, to: destURL)
            }

            success = true
            sendJSON(fd: fd, status: existed ? 200 : 201, object: ["ok": true, "path": norm])
        } catch {
            sendText(fd: fd, status: 400, reason: "Bad Request", body: error.localizedDescription)
        }
    }

    private func handleFilesMkdir(fd: Int32, req: ParsedHTTPRequest) {
        let rootID = req.query["root"] ?? "app_files"
        let path = req.query["path"] ?? "/"
        do {
            let target = try resolveTarget(rootID: rootID, logicalPath: path)
            guard case let .local(url, keep, norm) = target, norm != "/" else {
                sendText(fd: fd, status: 403, reason: "Forbidden", body: "Invalid folder path.")
                return
            }
            _ = keep
            if Files.fm.fileExists(atPath: url.path) {
                sendText(fd: fd, status: 409, reason: "Conflict", body: "Folder already exists.")
                return
            }
            try Files.fm.createDirectory(at: url, withIntermediateDirectories: false)
            sendJSON(fd: fd, status: 201, object: ["ok": true])
        } catch {
            sendText(fd: fd, status: 400, reason: "Bad Request", body: error.localizedDescription)
        }
    }

    private func handleFilesRename(fd: Int32, req: ParsedHTTPRequest) {
        let rootID = req.query["root"] ?? "app_files"
        let fromPath = req.query["from"] ?? ""
        let toPath = req.query["to"] ?? ""
        performMove(fd: fd, rootID: rootID, fromPath: fromPath, toPath: toPath, overwrite: false)
    }

    private func performMove(fd: Int32, rootID: String, fromPath: String, toPath: String, overwrite: Bool) {
        do {
            let srcTarget = try resolveTarget(rootID: rootID, logicalPath: fromPath)
            let dstTarget = try resolveTarget(rootID: rootID, logicalPath: toPath)
            guard case let .local(srcURL, keep1, srcNorm) = srcTarget,
                  case let .local(dstURL, keep2, dstNorm) = dstTarget,
                  srcNorm != "/", dstNorm != "/" else {
                sendText(fd: fd, status: 403, reason: "Forbidden", body: "Cannot rename root location.")
                return
            }
            _ = (keep1, keep2)
            guard Files.fm.fileExists(atPath: srcURL.path) else {
                sendText(fd: fd, status: 404, reason: "Not Found", body: "Source item not found.")
                return
            }
            if srcNorm == dstNorm {
                sendJSON(fd: fd, status: 200, object: ["ok": true])
                return
            }
            // Case-only rename on APFS: two-phase rename via temp name preserving requested leaf casing.
            if srcNorm.caseInsensitiveCompare(dstNorm) == .orderedSame {
                let desiredLeaf = (dstNorm as NSString).lastPathComponent
                let exactDst = dstURL.deletingLastPathComponent().appendingPathComponent(desiredLeaf)
                let tmpURL = dstURL.deletingLastPathComponent().appendingPathComponent(".NX-case-\(UUID().uuidString)")
                try Files.fm.moveItem(at: srcURL, to: tmpURL)
                do {
                    try Files.fm.moveItem(at: tmpURL, to: exactDst)
                } catch {
                    try? Files.fm.moveItem(at: tmpURL, to: srcURL)
                    throw error
                }
                sendJSON(fd: fd, status: 200, object: ["ok": true])
                return
            }
            let existed = Files.fm.fileExists(atPath: dstURL.path)
            if existed && !overwrite {
                sendText(fd: fd, status: 409, reason: "Conflict", body: "Destination already exists.")
                return
            }
            if existed {
                let backup = dstURL.deletingLastPathComponent().appendingPathComponent(".NX-bak-\(UUID().uuidString)")
                try Files.fm.moveItem(at: dstURL, to: backup)
                do {
                    try Files.fm.moveItem(at: srcURL, to: dstURL)
                    try? Files.fm.removeItem(at: backup)
                } catch {
                    try? Files.fm.moveItem(at: backup, to: dstURL)
                    throw error
                }
            } else {
                try Files.fm.moveItem(at: srcURL, to: dstURL)
            }
            sendJSON(fd: fd, status: existed ? 204 : 201, object: ["ok": true])
        } catch {
            sendText(fd: fd, status: 400, reason: "Bad Request", body: error.localizedDescription)
        }
    }

    private func handleFilesDelete(fd: Int32, req: ParsedHTTPRequest) {
        let rootID = req.query["root"] ?? "app_files"
        let path = req.query["path"] ?? ""
        do {
            let target = try resolveTarget(rootID: rootID, logicalPath: path)
            guard case let .local(url, keep, norm) = target, norm != "/" else {
                sendText(fd: fd, status: 403, reason: "Forbidden", body: "Cannot delete root location.")
                return
            }
            _ = keep
            guard Files.fm.fileExists(atPath: url.path) else {
                sendText(fd: fd, status: 404, reason: "Not Found", body: "Item not found.")
                return
            }
            try Files.fm.removeItem(at: url)
            sendText(fd: fd, status: 204, reason: "No Content", body: "")
        } catch {
            sendText(fd: fd, status: 400, reason: "Bad Request", body: error.localizedDescription)
        }
    }

    // MARK: RFC 4918 WebDAV Endpoint over USB (`/dav/<root>/<path>`)

    private func handleWebDAV(fd: Int32, req: ParsedHTTPRequest) {
        if req.method == "OPTIONS" {
            let hdr = """
            HTTP/1.1 200 OK\r
            DAV: 1, 2\r
            Allow: OPTIONS, PROPFIND, GET, HEAD, PUT, MKCOL, DELETE, MOVE\r
            Content-Length: 0\r
            Connection: close\r
            \r\n
            """
            _ = LoopbackSocket.writeAll(fd: fd, data: Data(hdr.utf8))
            return
        }

        let links = Self.davLinkPrefix(req.header("x-nx-dav-base"))
        let trimmed = req.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let parts = trimmed.split(separator: "/").map(String.init)
        // parts[0] == "dav"
        if parts.count <= 1 {
            guard req.method == "PROPFIND" else {
                sendText(fd: fd, status: 405, reason: "Method Not Allowed", body: "Read-only DAV root.")
                return
            }
            let roots = availableRoots().filter { !$0.isPhotos }
            var xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<D:multistatus xmlns:D=\"DAV:\">\n"
            xml += Self.davResponseXML(href: links + "/dav/", displayName: "iPhone", isDir: true, size: 0, date: Date())
            if (req.header("depth") ?? "1").trimmingCharacters(in: .whitespaces) != "0" {
                for r in roots {
                    xml += Self.davResponseXML(href: links + "/dav/\(r.id)/", displayName: r.title, isDir: true, size: 0, date: Date())
                }
            }
            xml += "</D:multistatus>\n"
            sendBytes(fd: fd, status: 207, reason: "Multi-Status", contentType: "application/xml; charset=utf-8", data: Data(xml.utf8))
            return
        }

        let rootID = parts[1]
        let innerPath = parts.count > 2 ? "/" + parts.dropFirst(2).joined(separator: "/") : "/"

        switch req.method {
        case "PROPFIND":
            do {
                let target = try resolveTarget(rootID: rootID, logicalPath: innerPath)
                let depth = (req.header("depth") ?? "1").trimmingCharacters(in: .whitespaces)
                var xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<D:multistatus xmlns:D=\"DAV:\">\n"
                let baseHref = links + "/dav/" + rootID + (innerPath == "/" ? "/" : Self.percentEncodePath(innerPath))
                switch target {
                case let .placeVirtualRoot(place):
                    xml += Self.davResponseXML(href: links + "/dav/\(rootID)/", displayName: place.title, isDir: true, size: 0, date: Date())
                    if depth != "0" {
                        let entries = try usbRunThrowingAsyncBlocking { try await Places.shared.entries(for: place) }
                        for e in entries where !e.name.hasPrefix(".NX-") {
                            let h = links + "/dav/\(rootID)/" + Self.percentEncodePath(e.name) + (e.isFolder ? "/" : "")
                            xml += Self.davResponseXML(href: h, displayName: e.name, isDir: e.isFolder, size: e.bytes ?? 0, date: e.date ?? Date())
                        }
                    }
                case let .local(url, keep, norm):
                    _ = keep
                    var isDir: ObjCBool = false
                    guard Files.fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
                        sendText(fd: fd, status: 404, reason: "Not Found", body: "Not Found")
                        return
                    }
                    let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                    let selfHref = isDir.boolValue && !baseHref.hasSuffix("/") ? baseHref + "/" : baseHref
                    xml += Self.davResponseXML(
                        href: selfHref,
                        displayName: norm == "/" ? rootID : url.lastPathComponent,
                        isDir: isDir.boolValue,
                        size: Int64(vals?.fileSize ?? 0),
                        date: vals?.contentModificationDate ?? Date()
                    )
                    if depth != "0" && isDir.boolValue {
                        let children = try Files.read(url) { try Directory.localEntries($0) }
                        for c in children where !c.name.hasPrefix(".NX-") {
                            let childLogical = norm == "/" ? "/" + c.name : norm + "/" + c.name
                            let h = links + "/dav/\(rootID)" + Self.percentEncodePath(childLogical) + (c.isFolder ? "/" : "")
                            xml += Self.davResponseXML(href: h, displayName: c.name, isDir: c.isFolder, size: c.bytes ?? 0, date: c.date ?? Date())
                        }
                    }
                }
                xml += "</D:multistatus>\n"
                sendBytes(fd: fd, status: 207, reason: "Multi-Status", contentType: "application/xml; charset=utf-8", data: Data(xml.utf8))
            } catch {
                sendText(fd: fd, status: 404, reason: "Not Found", body: error.localizedDescription)
            }
        case "GET", "HEAD":
            do {
                let target = try resolveTarget(rootID: rootID, logicalPath: innerPath)
                guard case let .local(url, keep, _) = target else {
                    sendText(fd: fd, status: 405, reason: "Method Not Allowed", body: "Directory cannot be downloaded.")
                    return
                }
                _ = keep
                streamLocalFile(fd: fd, url: url, req: req, headOnly: req.method == "HEAD", asAttachment: false)
            } catch {
                sendText(fd: fd, status: 404, reason: "Not Found", body: error.localizedDescription)
            }
        case "PUT":
            let overwrite = req.header("overwrite")?.uppercased() != "F"
            performStagedUpload(fd: fd, req: req, rootID: rootID, logicalPath: innerPath, overwrite: overwrite)
        case "MKCOL":
            let syntheticReq = ParsedHTTPRequest(
                method: "POST",
                path: "/_nx_usb/files/mkdir",
                query: ["root": rootID, "path": innerPath],
                headers: req.headers,
                leftoverBody: Data()
            )
            handleFilesMkdir(fd: fd, req: syntheticReq)
        case "DELETE":
            let syntheticReq = ParsedHTTPRequest(
                method: "DELETE",
                path: "/_nx_usb/files/item",
                query: ["root": rootID, "path": innerPath],
                headers: req.headers,
                leftoverBody: Data()
            )
            handleFilesDelete(fd: fd, req: syntheticReq)
        case "MOVE":
            guard let destHeader = req.header("destination"),
                  let destPath = Self.extractDAVDestinationPath(destHeader, rootID: rootID) else {
                sendText(fd: fd, status: 400, reason: "Bad Request", body: "Invalid Destination header.")
                return
            }
            let overwrite = req.header("overwrite")?.uppercased() != "F"
            performMove(fd: fd, rootID: rootID, fromPath: innerPath, toPath: destPath, overwrite: overwrite)
        default:
            sendText(fd: fd, status: 405, reason: "Method Not Allowed", body: "Unsupported method.")
        }
    }

    // MARK: HTTP Parsing & Streaming I/O Helpers

    private func readRequestHeader(fd: Int32) -> ParsedHTTPRequest? {
        var buffer = Data()
        let chunk = UnsafeMutablePointer<UInt8>.allocate(capacity: 8192)
        defer { chunk.deallocate() }
        let marker = Data([0x0D, 0x0A, 0x0D, 0x0A])
        var sepRange: Range<Data.Index>?
        while buffer.count < 65_536 {
            if let r = buffer.range(of: marker) {
                sepRange = r
                break
            }
            let n = Darwin.recv(fd, chunk, 8192, 0)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { return nil }
            buffer.append(chunk, count: n)
        }
        guard let sep = sepRange,
              let headStr = String(data: buffer[..<sep.lowerBound], encoding: .utf8) else {
            return nil
        }
        let leftover = Data(buffer[sep.upperBound...])
        let lines = headStr.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        let (rawPath, rawQuery): (String, String) = {
            if let qIdx = rawTarget.firstIndex(of: "?") {
                return (String(rawTarget[..<qIdx]), String(rawTarget[rawTarget.index(after: qIdx)...]))
            }
            return (rawTarget, "")
        }()
        let decodedPath = rawPath.removingPercentEncoding ?? rawPath
        var query: [String: String] = [:]
        if !rawQuery.isEmpty {
            for pair in rawQuery.split(separator: "&") {
                if let eq = pair.firstIndex(of: "=") {
                    let k = String(pair[..<eq]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(pair[..<eq])
                    let v = String(pair[pair.index(after: eq)...]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? ""
                    query[k] = v
                } else {
                    let k = String(pair).removingPercentEncoding ?? String(pair)
                    query[k] = ""
                }
            }
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }
        return ParsedHTTPRequest(method: method, path: decodedPath, query: query, headers: headers, leftoverBody: leftover)
    }

    private func streamRequestBodyToFD(clientFD: Int32, req: ParsedHTTPRequest, outFD: Int32, onWrite: (Int) -> Bool = { _ in true }) -> Bool {
        func writeAllDisk(_ bytes: UnsafeRawPointer, _ count: Int) -> Bool {
            var written = 0
            while written < count {
                let n = Darwin.write(outFD, bytes.advanced(by: written), count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                guard n > 0 else { return false }
                written += n
            }
            return onWrite(count)
        }

        if req.isChunked {
            var pending = req.leftoverBody
            let tmp = UnsafeMutablePointer<UInt8>.allocate(capacity: 65_536)
            defer { tmp.deallocate() }
            let crlf = Data([0x0D, 0x0A])

            func ensureBytes(_ minCount: Int) -> Bool {
                while pending.count < minCount {
                    let n = Darwin.recv(clientFD, tmp, 65_536, 0)
                    if n < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    if n == 0 { return false }
                    pending.append(tmp, count: n)
                }
                return true
            }

            while true {
                while pending.range(of: crlf) == nil {
                    let n = Darwin.recv(clientFD, tmp, 65_536, 0)
                    if n < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    if n == 0 { return false }
                    pending.append(tmp, count: n)
                }
                guard let lineEnd = pending.range(of: crlf),
                      let sizeStr = String(data: pending[..<lineEnd.lowerBound], encoding: .ascii)?
                        .split(separator: ";").first?.trimmingCharacters(in: .whitespaces),
                      let chunkSize = Int(sizeStr, radix: 16) else {
                    return false
                }
                pending.removeSubrange(..<lineEnd.upperBound)
                if chunkSize == 0 { return true }
                guard ensureBytes(chunkSize + 2) else { return false }
                let ok = pending.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return false }
                    return writeAllDisk(base, chunkSize)
                }
                guard ok else { return false }
                pending.removeSubrange(..<(chunkSize + 2))
            }
        }

        let expected = req.contentLength ?? 0
        if expected <= 0 { return true }
        var remaining = expected
        if !req.leftoverBody.isEmpty {
            let take = Int(min(Int64(req.leftoverBody.count), remaining))
            let ok = req.leftoverBody.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return true }
                return writeAllDisk(base, take)
            }
            guard ok else { return false }
            remaining -= Int64(take)
        }
        let bufSize = 131_072
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: bufSize)
        defer { buf.deallocate() }
        while remaining > 0 {
            let toRead = Int(min(Int64(bufSize), remaining))
            let n = Darwin.recv(clientFD, buf, toRead, 0)
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            guard writeAllDisk(buf, n) else { return false }
            remaining -= Int64(n)
        }
        return true
    }

    private func streamLocalFile(fd: Int32, url: URL, req: ParsedHTTPRequest, headOnly: Bool, asAttachment: Bool) {
        var isDir: ObjCBool = false
        guard Files.fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            sendText(fd: fd, status: 404, reason: "Not Found", body: "File not found.")
            return
        }
        let fileFD = Darwin.open(url.path, O_RDONLY)
        guard fileFD >= 0 else {
            sendText(fd: fd, status: 403, reason: "Forbidden", body: "Could not open file.")
            return
        }
        defer { Darwin.close(fileFD) }
        var st = stat()
        guard fstat(fileFD, &st) == 0 else {
            sendText(fd: fd, status: 500, reason: "Internal Server Error", body: "Could not stat file.")
            return
        }
        let totalSize = Int64(st.st_size)
        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"

        var start: Int64 = 0
        var end: Int64 = max(totalSize - 1, 0)
        var status = 200
        var reason = "OK"
        var extra: [String: String] = ["Accept-Ranges": "bytes"]

        if asAttachment {
            let safeDisp = url.lastPathComponent.replacingOccurrences(of: "\"", with: "_")
            extra["Content-Disposition"] = "attachment; filename=\"\(safeDisp)\""
        }

        if let rangeHdr = req.header("range"), totalSize > 0 {
            if let (rStart, rEnd) = Self.parseRangeHeader(rangeHdr, total: totalSize) {
                start = rStart
                end = rEnd
                status = 206
                reason = "Partial Content"
                extra["Content-Range"] = "bytes \(start)-\(end)/\(totalSize)"
            } else {
                var hdr = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(totalSize)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                _ = LoopbackSocket.writeAll(fd: fd, data: Data(hdr.utf8))
                hdr.removeAll()
                return
            }
        }

        let sendLen = totalSize == 0 ? 0 : (end - start + 1)
        var hdr = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(mime)\r\nContent-Length: \(sendLen)\r\nConnection: close\r\n"
        for (k, v) in extra {
            hdr += "\(k): \(v)\r\n"
        }
        hdr += "\r\n"
        guard LoopbackSocket.writeAll(fd: fd, data: Data(hdr.utf8)) else { return }
        if headOnly || sendLen == 0 { return }

        if start > 0 {
            _ = Darwin.lseek(fileFD, off_t(start), SEEK_SET)
        }
        let bufSize = 131_072
        let buf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 16)
        defer { buf.deallocate() }
        var remaining = sendLen
        while remaining > 0 {
            let toRead = Int(min(Int64(bufSize), remaining))
            let n = Darwin.read(fileFD, buf, toRead)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            if !LoopbackSocket.writeAll(fd: fd, bytes: buf, count: n) { break }
            remaining -= Int64(n)
        }
    }

    private func sendJSON(fd: Int32, status: Int, object: Any) {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [])) ?? Data("{}".utf8)
        let reason = status == 201 ? "Created" : (status == 204 ? "No Content" : "OK")
        sendBytes(fd: fd, status: status, reason: reason, contentType: "application/json; charset=utf-8", data: data)
    }

    private func sendText(fd: Int32, status: Int, reason: String, body: String) {
        sendBytes(fd: fd, status: status, reason: reason, contentType: "text/plain; charset=utf-8", data: Data(body.utf8))
    }

    private func sendBytes(fd: Int32, status: Int, reason: String, contentType: String, data: Data, extraHeaders: [String: String] = [:]) {
        var hdr = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(contentType)\r\nContent-Length: \(data.count)\r\nConnection: close\r\n"
        for (k, v) in extraHeaders {
            hdr += "\(k): \(v)\r\n"
        }
        hdr += "\r\n"
        guard LoopbackSocket.writeAll(fd: fd, data: Data(hdr.utf8)) else { return }
        if !data.isEmpty {
            _ = LoopbackSocket.writeAll(fd: fd, data: data)
        }
    }

    /// The PIN from `X-NX-Pin`, `Authorization: Bearer <PIN>` or `Authorization: Basic` (any user name, the PIN as
    /// password). A `pin` in the link is ignored, so the PIN never ends up in browser history or logs.
    static func suppliedPin(xNXPin: String?, authorization: String?) -> String? {
        // The iPhone shows the PIN as "123 456", so spaces typed with it are ignored.
        func clean(_ raw: Substring) -> String? {
            let pin = String(raw.filter { !$0.isWhitespace })
            return pin.isEmpty ? nil : pin
        }
        if let p = xNXPin, let pin = clean(Substring(p)) { return pin }
        guard let auth = authorization?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        let lower = auth.lowercased()
        if lower.hasPrefix("bearer ") {
            return clean(auth.dropFirst(7))
        }
        if lower.hasPrefix("basic ") {
            let encoded = auth.dropFirst(6).trimmingCharacters(in: .whitespaces)
            guard let decoded = Data(base64Encoded: encoded).flatMap({ String(data: $0, encoding: .utf8) }),
                  let colon = decoded.firstIndex(of: ":") else { return nil }
            return clean(decoded[decoded.index(after: colon)...])
        }
        return nil
    }

    /// The path the PC sees in front of `/dav`. NewExplorer Companion serves the iPhone at `/iphone/dav/`, so it
    /// asks for links with that prefix; anything else gets plain `/dav/` links.
    static func davLinkPrefix(_ requested: String?) -> String {
        requested?.trimmingCharacters(in: .whitespacesAndNewlines) == "/iphone" ? "/iphone" : ""
    }

    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let ba = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ba.count == bb.count, !ba.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<ba.count { diff |= ba[i] ^ bb[i] }
        return diff == 0
    }

    static func normalizeLogicalPath(_ raw: String) throws -> String {
        if raw.contains("\0") || raw.contains("\\") {
            throw ExplorerError("Invalid path characters.")
        }
        var segs: [String] = []
        for s in raw.split(separator: "/") {
            let str = String(s)
            if str.isEmpty || str == "." { continue }
            if str == ".." { throw ExplorerError("Path traversal is not allowed.") }
            segs.append(str)
        }
        return "/" + segs.joined(separator: "/")
    }

    static func parseRangeHeader(_ raw: String, total: Int64) -> (Int64, Int64)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = String(trimmed.dropFirst(6)).split(separator: ",").first.map(String.init) ?? ""
        let pieces = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard pieces.count == 2 else { return nil }
        if pieces[0].isEmpty {
            guard let suffix = Int64(pieces[1]), suffix > 0 else { return nil }
            let start = max(0, total - suffix)
            return (start, total - 1)
        }
        guard let start = Int64(pieces[0]), start >= 0, start < total else { return nil }
        let end: Int64
        if pieces[1].isEmpty {
            end = total - 1
        } else {
            guard let parsedEnd = Int64(pieces[1]), parsedEnd >= start else { return nil }
            end = min(parsedEnd, total - 1)
        }
        return (start, end)
    }

    private static func percentEncodePath(_ path: String) -> String {
        let allowed = CharacterSet.urlPathAllowed
        return path.split(separator: "/", omittingEmptySubsequences: false)
            .map { String($0).addingPercentEncoding(withAllowedCharacters: allowed) ?? String($0) }
            .joined(separator: "/")
    }

    private static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func rfc1123(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return fmt.string(from: date)
    }

    private static func davResponseXML(href: String, displayName: String, isDir: Bool, size: Int64, date: Date) -> String {
        var xml = "  <D:response>\n    <D:href>\(xmlEscape(href))</D:href>\n    <D:propstat>\n      <D:prop>\n"
        xml += "        <D:displayname>\(xmlEscape(displayName))</D:displayname>\n"
        xml += "        <D:getlastmodified>\(xmlEscape(rfc1123(date)))</D:getlastmodified>\n"
        if isDir {
            xml += "        <D:resourcetype><D:collection/></D:resourcetype>\n"
        } else {
            xml += "        <D:resourcetype/>\n        <D:getcontentlength>\(size)</D:getcontentlength>\n"
        }
        xml += "      </D:prop>\n      <D:status>HTTP/1.1 200 OK</D:status>\n    </D:propstat>\n  </D:response>\n"
        return xml
    }

    private static func extractDAVDestinationPath(_ raw: String, rootID: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let pathPart: String
        if let url = URL(string: trimmed), !url.path.isEmpty {
            pathPart = url.path
        } else {
            pathPart = trimmed.removingPercentEncoding ?? trimmed
        }
        let prefix = "/dav/\(rootID)"
        guard pathPart.hasPrefix(prefix) else { return nil }
        let rest = String(pathPart.dropFirst(prefix.count))
        return rest.isEmpty ? "/" : rest
    }
}

private final class USBOnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.withLock {
            guard !done else { return false }
            done = true
            return true
        }
    }
}

// MARK: - USB Bridge Service Singleton (Coordinates Both Directions + ScreenWakeLock)

@MainActor
final class USBBridgeService: ObservableObject {
    static let shared = USBBridgeService()
    nonisolated static let defaultIPhonePort: UInt16 = 27889
    nonisolated static let defaultReversePort: UInt16 = 27890

    @Published private(set) var isRunning = false
    @Published private(set) var pairingPin = ""
    /// True after the iPhone replaced the PIN because too many different wrong PINs were tried.
    @Published private(set) var pinRotatedAfterWrongTries = false
    @Published private(set) var iphonePort: UInt16 = 0
    @Published private(set) var reversePort: UInt16 = 0
    @Published private(set) var localProxyPort: UInt16 = 0
    @Published private(set) var connectedPeer: USBPeerInfo?
    @Published private(set) var standbyStreams = 0
    @Published private(set) var lastError: String?
    @Published private(set) var lastActivity: Date?
    /// The NewExplorer Companion version on the PC at the other end of the cable, once known.
    @Published private(set) var peerCompanionVersion: String?
    /// That Companion can take a newer version of itself over USB (1.0.41 and later).
    @Published private(set) var peerCanSelfUpdate = false
    @Published private(set) var companionUpdateBusy = false
    @Published private(set) var companionUpdateMessage: String?
    @Published private(set) var pcTransfer: USBPCTransferSnapshot?
    private var pcTransferExpiry: Task<Void, Never>?
    /// The Wi-Fi link to the PC ("Let my PC browse over Wi-Fi"), while it runs.
    @Published private(set) var wifiLinkState: PhoneWiFiLinkState = .off
    @Published private(set) var wifiLinkPCName: String?
    private var wifiLink: PhoneWiFiLink?

    private var httpServer: USBHTTPServer?
    private var reverseTunnel: USBReverseTunnel?
    private var wakeToken: UUID?
    private var generation: UInt64 = 0
    private var httpGeneration: UInt64 = 0
    private var paneProvider: @MainActor () -> [USBPaneFolderSnapshot] = { [] }

    var formattedPin: String {
        guard pairingPin.count == 6 else { return pairingPin }
        let mid = pairingPin.index(pairingPin.startIndex, offsetBy: 3)
        return "\(pairingPin[..<mid]) \(pairingPin[mid...])"
    }

    func registerPaneProvider(_ provider: @escaping @MainActor () -> [USBPaneFolderSnapshot]) {
        paneProvider = provider
    }

    /// Starts the iPhone's local server (used by both the cable and Wi-Fi) if it isn't running yet.
    private func ensureHTTPServer(port reqIPhone: UInt16) throws {
        guard httpServer == nil else { return }
        httpGeneration &+= 1
        let gen = httpGeneration
        let pin = Self.generateSixDigitPin()

        let http = USBHTTPServer(pin: pin, paneProvider: { [weak self] in
            self?.paneProvider() ?? []
        }, onActivity: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.httpGeneration == gen else { return }
                self.lastActivity = Date()
            }
        }, onPinRotated: { [weak self] newPin in
            Task { @MainActor [weak self] in
                guard let self, self.httpGeneration == gen else { return }
                self.pairingPin = newPin
                self.pinRotatedAfterWrongTries = true
            }
        }, onTransferStatus: { [weak self] snapshot in
            Task { @MainActor [weak self] in
                guard let self, self.httpGeneration == gen else { return }
                // A late terminal report from the previous queue item must not replace a newer job.
                if let current = self.pcTransfer, current.started > snapshot.started { return }
                self.pcTransfer = snapshot
                self.pcTransferExpiry?.cancel()
                self.pcTransferExpiry = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: snapshot.active ? 8_000_000_000 : 3_000_000_000)
                    guard !Task.isCancelled else { return }
                    self?.pcTransfer = nil
                }
            }
        })
        do {
            try http.start(port: reqIPhone)
        } catch {
            lastError = error.localizedDescription
            throw error
        }
        httpServer = http
        pairingPin = pin
        pinRotatedAfterWrongTries = false
        iphonePort = http.port
        // The screen stays awake while the PC can reach this iPhone, over the cable or Wi-Fi.
        wakeToken = ScreenWakeLock.shared.acquire()
    }

    /// Stops the local server once neither the cable nor Wi-Fi needs it.
    private func stopHTTPServerIfUnused() {
        guard !isRunning, wifiLink == nil, httpServer != nil else { return }
        httpGeneration &+= 1
        httpServer?.stop()
        httpServer = nil
        if let token = wakeToken {
            ScreenWakeLock.shared.release(token)
            wakeToken = nil
        }
        iphonePort = 0
        pinRotatedAfterWrongTries = false
        pcTransferExpiry?.cancel()
        pcTransferExpiry = nil
        pcTransfer = nil
    }

    /// Starts USB Cable Mode: the local server plus the USB listener and tunnel to the PC Companion.
    func start(iphonePort reqIPhone: UInt16 = USBBridgeService.defaultIPhonePort,
               reversePort reqReverse: UInt16 = USBBridgeService.defaultReversePort) throws {
        guard !isRunning else { return }
        lastError = nil
        generation &+= 1
        let gen = generation
        let hadServer = httpServer != nil
        try ensureHTTPServer(port: reqIPhone)

        let rev = USBReverseTunnel { [weak self] peer, count in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen else { return }
                let changed = self.connectedPeer != peer
                self.connectedPeer = peer
                self.standbyStreams = count
                if changed, peer != nil {
                    Task { await self.refreshPeerCompanion() }
                }
            }
        }
        do {
            try rev.start(reversePort: reqReverse)
        } catch {
            if !hadServer { stopHTTPServerIfUnused() }
            lastError = error.localizedDescription
            throw error
        }

        reverseTunnel = rev
        reversePort = rev.reversePort
        localProxyPort = rev.localProxyPort
        isRunning = true
        refreshWiFiLink()
    }

    /// The saved Companions the Wi-Fi link can go to.
    var wifiLinkCandidates: [SavedWebDAVServer] {
        SavedWebDAVServers.shared.all.filter(PhoneWiFiLinkTarget.eligible)
    }

    /// Starts, restarts or stops the Wi-Fi link to match the switch and the chosen PC.
    /// The Wi-Fi link needs only the local server, never the USB part of USB Cable Mode.
    func refreshWiFiLink(settings given: USBSettings? = nil) {
        let settings = given ?? .shared
        let candidates = wifiLinkCandidates
        let server = candidates.first { $0.id == settings.wifiLinkServerID } ?? candidates.first
        var target: PhoneWiFiLinkTarget?
        if settings.wifiLink, let server, case let .token(token)? = SavedWebDAVServers.shared.auth(for: server) {
            target = PhoneWiFiLinkTarget(server: server, token: token)
        }
        if let current = wifiLink, current.target == target, httpServer != nil { return }
        wifiLink?.stop()
        wifiLink = nil
        wifiLinkState = .off
        wifiLinkPCName = nil
        guard let target else {
            stopHTTPServerIfUnused()
            return
        }
        do {
            try ensureHTTPServer(port: Self.defaultIPhonePort)
        } catch {
            wifiLinkState = .failed(error.localizedDescription)
            return
        }
        guard iphonePort > 0 else { return }
        let gen = httpGeneration
        let link = PhoneWiFiLink(target: target, identity: .current(), localPort: iphonePort) { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.httpGeneration == gen, self.wifiLink?.target == target else { return }
                self.wifiLinkState = state
            }
        }
        wifiLink = link
        wifiLinkPCName = target.pcName
        wifiLinkState = .connecting
        link.start()
    }

    /// The Wi-Fi link is running (the switch is on and a PC is chosen).
    var wifiLinkActive: Bool { wifiLink != nil }

    /// The Wi-Fi link is connected to the PC.
    var wifiLinkReady: Bool {
        if case .ready = wifiLinkState { return true }
        return false
    }

    /// The PC reaches this iPhone over Wi-Fi only (no PC Companion on the cable), so icons show Wi-Fi.
    var pcLinkIsWiFiOnly: Bool { connectedPeer == nil && wifiLinkActive }

    /// The PC can reach this iPhone (over the cable, Wi-Fi or both), so the pairing PIN matters.
    var isServing: Bool { httpServer != nil }

    /// Stops USB Cable Mode. The Wi-Fi link keeps running if its switch is on.
    func stop() {
        generation &+= 1
        reverseTunnel?.stop()
        reverseTunnel = nil
        isRunning = false
        reversePort = 0
        localProxyPort = 0
        connectedPeer = nil
        standbyStreams = 0
        lastError = nil
        peerCompanionVersion = nil
        peerCanSelfUpdate = false
        companionUpdateMessage = nil
        stopHTTPServerIfUnused()
    }

    /// Stops USB Cable Mode and the Wi-Fi link.
    func stopAll() {
        wifiLink?.stop()
        wifiLink = nil
        wifiLinkState = .off
        wifiLinkPCName = nil
        stop()
    }

    func regeneratePin() {
        let pin = Self.generateSixDigitPin()
        pairingPin = pin
        pinRotatedAfterWrongTries = false
        httpServer?.updatePin(pin)
    }

    /// Opens a full Fast Companion WebDAVSession routed directly over the Reverse USB Tunnel!
    func makeUSBWebDAVSession() async throws -> WebDAVSession {
        guard isRunning, localProxyPort > 0 else {
            throw ExplorerError("Start USB Cable Mode first.")
        }
        guard let peer = connectedPeer else {
            throw ExplorerError("Waiting for NewExplorer Companion on your Windows PC over USB.")
        }
        return try await WebDAVSession.connect(
            url: "http://127.0.0.1:\(localProxyPort)",
            auth: .token(peer.token),
            displayName: "\(peer.pcName) (USB)"
        )
    }

    /// Asks the PC Companion at the other end of the cable for its version.
    func refreshPeerCompanion() async {
        guard connectedPeer != nil else { return }
        guard let session = try? await makeUSBWebDAVSession() else { return }
        peerCompanionVersion = session.capabilities.companionVersion
        peerCanSelfUpdate = session.capabilities.supportsSelfUpdate
        session.disconnect()
    }

    /// The Companion in this app is newer than the one on the PC.
    var pcCompanionIsOlder: Bool {
        guard let bundled = CompanionBundle.bundled, let current = peerCompanionVersion else { return false }
        return CompanionBundle.isNewer(bundled.version, than: current)
    }

    /// Sends the Companion in this app to the PC over USB. The PC checks it, swaps it in and restarts.
    func updatePCCompanion() async {
        guard !companionUpdateBusy, let bundled = CompanionBundle.bundled else { return }
        companionUpdateBusy = true
        companionUpdateMessage = nil
        defer { companionUpdateBusy = false }
        do {
            let exe = try Data(contentsOf: bundled.url)
            let session = try await makeUSBWebDAVSession()
            let restarting: Bool
            do {
                restarting = try await session.installCompanionUpdate(exe, version: bundled.version)
                session.disconnect()
            } catch {
                session.disconnect()
                throw error
            }
            guard restarting else {
                companionUpdateMessage = "NewExplorer Companion \(bundled.version) is installed. Restart it on the PC."
                return
            }
            companionUpdateMessage = "NewExplorer Companion \(bundled.version) is installed. The PC is restarting it…"
            // The new Companion reconnects over the cable by itself; wait for it to answer.
            for _ in 0..<20 {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard isRunning else { return }
                await refreshPeerCompanion()
                if peerCompanionVersion == bundled.version {
                    companionUpdateMessage = "PC Companion updated to \(bundled.version)."
                    return
                }
            }
            companionUpdateMessage = "NewExplorer Companion \(bundled.version) is installed. If the PC doesn't reconnect, start NewExplorer Companion again on the PC."
        } catch {
            companionUpdateMessage = error.localizedDescription
        }
    }

    nonisolated static func generateSixDigitPin() -> String {
        var bytes = [UInt8](repeating: 0, count: 4)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let raw = UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3])
        return String(format: "%06u", raw % 1_000_000)
    }
}

/// The top line of the USB Cable Mode sheet: says whether the cable, Wi-Fi or neither is on.
enum USBBridgeStatusText {
    static func headline(usbPeer: String?, usbOn: Bool, wifiOn: Bool, wifiReady: Bool, wifiPC: String?) -> String {
        if let usbPeer { return "Connected to \(usbPeer) over USB" }
        if wifiReady { return "Connected to \(wifiPC ?? "your PC") over Wi-Fi" }
        if usbOn { return "USB Cable Mode Active" }
        if wifiOn { return "Connecting to \(wifiPC ?? "your PC") over Wi-Fi…" }
        return "USB Cable Mode Off"
    }
}

// MARK: - USB Cable Mode Sheet UI

struct USBModeSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var bridge = USBBridgeService.shared
    @ObservedObject private var settings = USBSettings.shared
    @ObservedObject private var savedServers = SavedWebDAVServers.shared
    let openInPane: (String, WebDAVSession) -> Void

    @State private var connectingPane: String?
    @State private var errorMessage: String?
    @State private var copiedPin = false
    @State private var scanningPC = false
    @State private var scannedPC: CompanionPairingCode?
    @State private var pairingPC = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Status") {
                    HStack(spacing: 12) {
                        Image(systemName: statusIcon)
                            .font(.title2)
                            .foregroundStyle(statusColor)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(statusHeadline)
                                .font(.headline)
                            Text(statusSubtitle)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)

                    if bridge.isRunning {
                        Button("Stop USB Cable Mode", role: .destructive) {
                            bridge.stop()
                        }
                        .accessibilityIdentifier("usb-stop-button")
                    } else {
                        Button {
                            startBridge()
                        } label: {
                            Label("Start USB Cable Mode", systemImage: "cable.connector")
                                .fontWeight(.semibold)
                        }
                        .accessibilityIdentifier("usb-start-button")
                    }
                }

                if let snapshot = bridge.pcTransfer {
                    Section("PC transfer") { USBPCTransferBar(snapshot: snapshot) }
                }
                if bridge.isServing {
                    Section("1. Browse iPhone from Windows PC") {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Pairing PIN")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(bridge.formattedPin)
                                    .font(.system(size: 30, weight: .bold, design: .monospaced))
                                    .accessibilityIdentifier("usb-pairing-pin")
                            }
                            Spacer()
                            Button {
                                UIPasteboard.general.string = bridge.pairingPin
                                copiedPin = true
                                Task { @MainActor in
                                    try? await Task.sleep(nanoseconds: 1_800_000_000)
                                    copiedPin = false
                                }
                            } label: {
                                Label(copiedPin ? "Copied" : "Copy", systemImage: copiedPin ? "checkmark" : "doc.on.doc")
                            }
                            .buttonStyle(.bordered)
                            Button {
                                bridge.regeneratePin()
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .buttonStyle(.bordered)
                            .accessibilityLabel("Generate new PIN")
                        }
                        .padding(.vertical, 4)
                        if bridge.pinRotatedAfterWrongTries {
                            Label("Too many wrong PINs were tried, so iPhone made a new PIN.", systemImage: "exclamationmark.shield")
                                .font(.footnote)
                                .foregroundStyle(.orange)
                                .accessibilityIdentifier("usb-pin-rotated-notice")
                        }
                        Text(bridge.isRunning
                             ? "Plug in the USB-C cable and double-click NewExplorer Companion on Windows (no command line needed). Enter this PIN in the browser to browse Photos albums and iPhone files at USB speed."
                             : "Enter this PIN in NewExplorer Companion on the PC to browse Photos albums and iPhone files over Wi-Fi.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                if bridge.isRunning {
                    Section("2. Browse Windows PC on iPhone") {
                        if let peer = bridge.connectedPeer {
                            HStack {
                                Label("\(peer.pcName) ready over USB", systemImage: "laptopcomputer")
                                    .foregroundStyle(.green)
                                Spacer()
                                Text("\(bridge.standbyStreams) streams")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Button {
                                openUSBComputer(in: "A")
                            } label: {
                                HStack {
                                    Label("Open \(peer.pcName) in Pane A", systemImage: "bolt.horizontal.circle")
                                    if connectingPane == "A" { Spacer(); ProgressView() }
                                }
                            }
                            .disabled(connectingPane != nil)
                            .accessibilityIdentifier("usb-open-pane-a")

                            Button {
                                openUSBComputer(in: "B")
                            } label: {
                                HStack {
                                    Label("Open \(peer.pcName) in Pane B", systemImage: "bolt.horizontal.circle")
                                    if connectingPane == "B" { Spacer(); ProgressView() }
                                }
                            }
                            .disabled(connectingPane != nil)
                            .accessibilityIdentifier("usb-open-pane-b")

                            if bridge.pcCompanionIsOlder, let bundled = CompanionBundle.bundled {
                                if bridge.peerCanSelfUpdate {
                                    Button {
                                        Task { await bridge.updatePCCompanion() }
                                    } label: {
                                        HStack {
                                            Label("Update PC Companion to \(bundled.version)", systemImage: "arrow.down.circle")
                                            if bridge.companionUpdateBusy { Spacer(); ProgressView() }
                                        }
                                    }
                                    .disabled(bridge.companionUpdateBusy || connectingPane != nil)
                                    .accessibilityIdentifier("usb-update-companion")
                                } else {
                                    Text("NewExplorer Companion \(bridge.peerCompanionVersion ?? "") on this PC is older than \(bundled.version). Replace it once with \(bundled.version) from GitHub; after that, NewExplorer updates it over USB.")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if let message = bridge.companionUpdateMessage {
                                Text(message)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .accessibilityIdentifier("usb-update-companion-message")
                            }
                        } else {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("Waiting for NewExplorer Companion on your Windows PC…")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section {
                    wifiLinkRows
                } header: {
                    Text("Without the cable")
                }

                Section("iPhone Locations Shared over USB") {
                    Toggle("Photos & Albums", isOn: $settings.sharePhotos)
                    Toggle("App files", isOn: $settings.shareAppFiles)
                    Toggle("On My iPhone (granted folders)", isOn: $settings.shareOnMyIPhone)
                    Toggle("iCloud Drive (granted folders)", isOn: $settings.shareICloudDrive)
                    Text(settings.wifiLink
                         ? "Reachable through the USB cable, and over Wi-Fi only by the PC picked above, through an encrypted connection this iPhone makes to it. Nothing listens on Wi-Fi. Keep NewExplorer open during transfers."
                         : "Only reachable through your physical USB cable (127.0.0.1 loopback — never exposed on Wi-Fi). Keep NewExplorer open during transfers.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                if let errorMessage = errorMessage ?? bridge.lastError {
                    Section {
                        Text(errorMessage).foregroundStyle(.red).font(.callout)
                    }
                }
            }
            .navigationTitle("USB Cable Mode")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                // Only the Wi-Fi part starts by itself (when its switch is on); the cable part waits for Start.
                bridge.refreshWiFiLink()
            }
            .sheet(isPresented: $scanningPC, onDismiss: pairScannedPC) {
                CompanionQRScanSheet { code in scannedPC = code }
            }
        }
    }

    /// Saves the PC from its QR code, then starts the Wi-Fi link to it.
    private func pairScannedPC() {
        guard let code = scannedPC else { return }
        scannedPC = nil
        errorMessage = nil
        pairingPC = true
        Task {
            defer { pairingPC = false }
            do {
                _ = try await CompanionPairing.pair(code)
                if let server = bridge.wifiLinkCandidates.first(where: { URL(string: $0.urlString)?.host?.lowercased() == URL(string: code.url)?.host?.lowercased() }) {
                    settings.wifiLinkServerID = server.id
                }
                settings.wifiLink = true
                bridge.refreshWiFiLink()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    @ViewBuilder
    private var wifiLinkRows: some View {
        let candidates = bridge.wifiLinkCandidates
        Toggle(isOn: $settings.wifiLink) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Let my PC browse over Wi-Fi")
                Text(wifiLinkCaption(hasCandidates: !candidates.isEmpty))
                    .font(.footnote)
                    .foregroundStyle(wifiLinkFailed ? .orange : .secondary)
                    .accessibilityIdentifier("usb-wifi-link-status")
            }
        }
        .accessibilityIdentifier("usb-wifi-link-toggle")
        .onChange(of: settings.wifiLink) { _, isOn in
            bridge.refreshWiFiLink()
        }
        .onChange(of: savedServers.all) { _, _ in bridge.refreshWiFiLink() }
        if candidates.isEmpty {
            Button {
                scanningPC = true
            } label: {
                HStack {
                    Label("Scan QR code on PC", systemImage: "qrcode.viewfinder")
                    if pairingPC { Spacer(); ProgressView() }
                }
            }
            .disabled(pairingPC)
            .accessibilityIdentifier("usb-wifi-link-scan")
        }
        if settings.wifiLink, candidates.count > 1 {
            Picker("PC", selection: $settings.wifiLinkServerID) {
                ForEach(candidates) { server in
                    Text(server.title).tag(server.id)
                }
            }
            .accessibilityIdentifier("usb-wifi-link-pc")
            .onChange(of: settings.wifiLinkServerID) { _, _ in bridge.refreshWiFiLink() }
            .onAppear {
                if !candidates.contains(where: { $0.id == settings.wifiLinkServerID }), let first = candidates.first {
                    settings.wifiLinkServerID = first.id
                }
            }
        }
    }

    private var wifiLinkFailed: Bool {
        if case .failed = bridge.wifiLinkState { return true }
        return false
    }

    private func wifiLinkCaption(hasCandidates: Bool) -> String {
        guard hasCandidates else {
            return "First add your PC: open NewExplorer Companion on the PC and scan the QR code on its Home page."
        }
        guard settings.wifiLink else {
            return "The PC can also reach this iPhone without the cable, through an encrypted connection this iPhone makes to it. Keep NewExplorer open."
        }
        let pc = bridge.wifiLinkPCName ?? "your PC"
        switch bridge.wifiLinkState {
        case .off, .connecting:
            return "Connecting to \(pc) over Wi-Fi…"
        case .ready:
            return "\(pc) can browse this iPhone over Wi-Fi. Enter the pairing PIN shown above on the PC. Keep NewExplorer open."
        case let .failed(message):
            return message
        }
    }

    private var wifiReady: Bool { bridge.wifiLinkReady }

    private var statusHeadline: String {
        USBBridgeStatusText.headline(usbPeer: bridge.connectedPeer?.pcName,
                                     usbOn: bridge.isRunning,
                                     wifiOn: bridge.wifiLinkActive,
                                     wifiReady: wifiReady,
                                     wifiPC: bridge.wifiLinkPCName)
    }

    private var statusSubtitle: String {
        if bridge.connectedPeer != nil {
            return "Wired USB-C active · Wi-Fi not required · Screen stays awake"
        }
        if bridge.isRunning {
            return "Listening on USB (loopback only) · Screen stays awake while active"
        }
        if bridge.wifiLinkActive {
            return "Wi-Fi only · USB is off · Screen stays awake while the switch is on"
        }
        return "Connect your iPhone and Windows PC with a USB-C cable."
    }

    private var statusIcon: String {
        if bridge.connectedPeer != nil || bridge.isRunning { return "cable.connector.horizontal" }
        return bridge.wifiLinkActive ? "wifi" : "cable.connector"
    }

    private var statusColor: Color {
        if bridge.connectedPeer != nil || wifiReady { return .green }
        return bridge.isRunning || bridge.wifiLinkActive ? .teal : .secondary
    }

    private func startBridge() {
        errorMessage = nil
        do {
            try bridge.start()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func openUSBComputer(in paneLabel: String) {
        errorMessage = nil
        connectingPane = paneLabel
        Task {
            defer { connectingPane = nil }
            do {
                let session = try await bridge.makeUSBWebDAVSession()
                openInPane(paneLabel, session)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
