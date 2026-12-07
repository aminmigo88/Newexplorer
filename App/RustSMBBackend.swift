import Darwin
import Foundation

// Pure-Rust SMB2/3 backend (vdavid/smb2 0.43.4) bridged through RustSMB/include/nx_smb_rust.h.
// Runs blocking FFI calls on a dedicated concurrent queue so Swift's cooperative pool stays responsive.
enum RustSMBInfo {
    static var engineVersion: String {
        guard let ptr = nx_smb_version() else { return "smb2" }
        return String(cString: ptr)
    }
}

private final class RustTransferCallbacks {
    let trace: (@Sendable (String) -> Void)?
    let progress: @Sendable (Int64, Int64) -> Bool

    init(trace: (@Sendable (String) -> Void)?, progress: @escaping @Sendable (Int64, Int64) -> Bool) {
        self.trace = trace
        self.progress = progress
    }
}

private struct SendableOpaquePointer: @unchecked Sendable {
    let value: OpaquePointer
}

private final class RustHandleBox: @unchecked Sendable {
    let raw: OpaquePointer
    private let queue: DispatchQueue

    init(_ raw: OpaquePointer, queue: DispatchQueue) {
        self.raw = raw
        self.queue = queue
    }

    deinit {
        let ptr = SendableOpaquePointer(value: raw)
        queue.async {
            nx_smb_client_free(ptr.value)
        }
    }
}

private struct RustDirEntryJSON: Decodable {
    let name: String
    let is_dir: Bool
    let size: Int64
    let mtime: Double?
}

final class RustSMB2Backend: SMBBackend, @unchecked Sendable {
    private static let queue = DispatchQueue(label: "Newexplorer.RustSMB", qos: .userInitiated, attributes: .concurrent)

    private let host: String
    private let user: String
    private let password: String
    private let handle: RustHandleBox
    private let stateLock = NSLock()
    private var connectedShare: String?

    var activeEngine: SMBEngine { .rust }

    init(host: String, user: String, password: String) throws {
        var errBuf = [CChar](repeating: 0, count: 512)
        let ptr = host.withCString { h in
            user.withCString { u in
                password.withCString { p in
                    nx_smb_client_new(h, u, p, &errBuf, errBuf.count)
                }
            }
        }
        guard let ptr else {
            let msg = String(cString: errBuf)
            throw ExplorerError(msg.isEmpty ? "Enter a computer name or IP address, share name and username." : msg)
        }
        self.host = host
        self.user = user
        self.password = password
        self.handle = RustHandleBox(ptr, queue: Self.queue)
    }

    private func currentShare() -> String? {
        stateLock.withLock { connectedShare }
    }

    private static func mapError(code: Int32, buffer: [CChar]) -> Error {
        if code == ECANCELED { return CancellationError() }
        let msg = String(cString: buffer).trimmingCharacters(in: .whitespacesAndNewlines)
        if !msg.isEmpty {
            return ExplorerError(msg)
        }
        return POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    private static func runBlocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func openTransferSession() async throws -> (backend: any SMBBackend, owned: Bool) {
        guard let share = currentShare() else { return (self, false) }
        let dedicated = try RustSMB2Backend(host: host, user: user, password: password)
        try await dedicated.connect(share: share)
        return (dedicated, true)
    }

    func connect(share: String) async throws {
        let box = handle
        try await Self.runBlocking {
            var errBuf = [CChar](repeating: 0, count: 512)
            let code = share.withCString { s in
                nx_smb_connect_share(box.raw, s, &errBuf, errBuf.count)
            }
            guard code == 0 else { throw Self.mapError(code: code, buffer: errBuf) }
        }
        stateLock.withLock { connectedShare = share }
    }

    func disconnect() async throws {
        stateLock.withLock { connectedShare = nil }
        let box = handle
        try await Self.runBlocking {
            _ = nx_smb_disconnect_share(box.raw)
        }
    }

    func listShares() async throws -> [String] {
        let box = handle
        return try await Self.runBlocking {
            var outPtr: UnsafeMutablePointer<CChar>?
            var errBuf = [CChar](repeating: 0, count: 512)
            let code = nx_smb_list_shares(box.raw, &outPtr, &errBuf, errBuf.count)
            guard code == 0 else { throw Self.mapError(code: code, buffer: errBuf) }
            guard let outPtr else { return [] }
            defer { nx_smb_free_string(outPtr) }
            let data = Data(String(cString: outPtr).utf8)
            return try JSONDecoder().decode([String].self, from: data)
        }
    }

    func contentsOfDirectory(atPath path: String) async throws -> [SMBRemoteEntry] {
        let box = handle
        return try await Self.runBlocking {
            var outPtr: UnsafeMutablePointer<CChar>?
            var errBuf = [CChar](repeating: 0, count: 512)
            let code = path.withCString { p in
                nx_smb_list_dir(box.raw, p, &outPtr, &errBuf, errBuf.count)
            }
            guard code == 0 else { throw Self.mapError(code: code, buffer: errBuf) }
            guard let outPtr else { return [] }
            defer { nx_smb_free_string(outPtr) }
            let data = Data(String(cString: outPtr).utf8)
            let decoded = try JSONDecoder().decode([RustDirEntryJSON].self, from: data)
            return decoded.map { row in
                SMBRemoteEntry(
                    name: row.name,
                    isDirectory: row.is_dir,
                    size: row.is_dir ? nil : row.size,
                    modified: row.mtime.map { Date(timeIntervalSince1970: $0) }
                )
            }
        }
    }

    func fileSize(atPath path: String) async throws -> Int64? {
        let box = handle
        return try await Self.runBlocking {
            var size: Int64 = 0
            var errBuf = [CChar](repeating: 0, count: 512)
            let code = path.withCString { p in
                nx_smb_file_size(box.raw, p, &size, &errBuf, errBuf.count)
            }
            guard code == 0 else { throw Self.mapError(code: code, buffer: errBuf) }
            return size
        }
    }

    func createDirectory(atPath path: String) async throws {
        let box = handle
        try await Self.runBlocking {
            var errBuf = [CChar](repeating: 0, count: 512)
            let code = path.withCString { p in
                nx_smb_create_dir(box.raw, p, &errBuf, errBuf.count)
            }
            guard code == 0 else { throw Self.mapError(code: code, buffer: errBuf) }
        }
    }

    func moveItem(atPath source: String, toPath destination: String) async throws {
        let box = handle
        try await Self.runBlocking {
            var errBuf = [CChar](repeating: 0, count: 512)
            let code = source.withCString { s in
                destination.withCString { d in
                    nx_smb_move_item(box.raw, s, d, &errBuf, errBuf.count)
                }
            }
            guard code == 0 else { throw Self.mapError(code: code, buffer: errBuf) }
        }
    }

    func removeItem(atPath path: String) async throws {
        let box = handle
        try await Self.runBlocking {
            var errBuf = [CChar](repeating: 0, count: 512)
            let code = path.withCString { p in
                nx_smb_remove_item(box.raw, p, &errBuf, errBuf.count)
            }
            guard code == 0 else { throw Self.mapError(code: code, buffer: errBuf) }
        }
    }

    func downloadItem(atPath path: String, to localURL: URL,
                      maximumReadSize: Int? = nil,
                      trace: (@Sendable (String) -> Void)? = nil,
                      progress: @Sendable @escaping (_ bytes: Int64, _ total: Int64) -> Bool) async throws {
        let box = handle
        let localPath = localURL.path
        let cap = Int32(clamping: maximumReadSize ?? 0)
        try await Self.runBlocking {
            let callbacks = RustTransferCallbacks(trace: trace, progress: progress)
            var errBuf = [CChar](repeating: 0, count: 512)
            let traceCb: nx_smb_trace_cb = { message, ctx in
                guard let message, let ctx else { return }
                let cb = Unmanaged<RustTransferCallbacks>.fromOpaque(ctx).takeUnretainedValue()
                cb.trace?(String(cString: message))
            }
            let progressCb: nx_smb_progress_cb = { bytes, total, ctx in
                guard let ctx else { return true }
                let cb = Unmanaged<RustTransferCallbacks>.fromOpaque(ctx).takeUnretainedValue()
                return cb.progress(bytes, total)
            }
            let code: Int32 = withExtendedLifetime(callbacks) {
                let ctx = Unmanaged.passUnretained(callbacks).toOpaque()
                return path.withCString { rp in
                    localPath.withCString { lp in
                        nx_smb_download_file(box.raw, rp, lp, cap, traceCb, progressCb, ctx, &errBuf, errBuf.count)
                    }
                }
            }
            guard code == 0 else { throw Self.mapError(code: code, buffer: errBuf) }
        }
    }

    func uploadItem(at localURL: URL, toPath path: String,
                    trace: (@Sendable (String) -> Void)? = nil,
                    progress: @Sendable @escaping (_ bytes: Int64) -> Bool) async throws {
        let box = handle
        let localPath = localURL.path
        try await Self.runBlocking {
            let callbacks = RustTransferCallbacks(trace: trace) { bytes, _ in progress(bytes) }
            var errBuf = [CChar](repeating: 0, count: 512)
            let traceCb: nx_smb_trace_cb = { message, ctx in
                guard let message, let ctx else { return }
                let cb = Unmanaged<RustTransferCallbacks>.fromOpaque(ctx).takeUnretainedValue()
                cb.trace?(String(cString: message))
            }
            let progressCb: nx_smb_progress_cb = { bytes, total, ctx in
                guard let ctx else { return true }
                let cb = Unmanaged<RustTransferCallbacks>.fromOpaque(ctx).takeUnretainedValue()
                return cb.progress(bytes, total)
            }
            let code: Int32 = withExtendedLifetime(callbacks) {
                let ctx = Unmanaged.passUnretained(callbacks).toOpaque()
                return localPath.withCString { lp in
                    path.withCString { rp in
                        nx_smb_upload_file(box.raw, lp, rp, traceCb, progressCb, ctx, &errBuf, errBuf.count)
                    }
                }
            }
            guard code == 0 else { throw Self.mapError(code: code, buffer: errBuf) }
        }
    }
}
