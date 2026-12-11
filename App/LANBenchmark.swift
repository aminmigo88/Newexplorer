import Foundation
import Network
import Security

enum LANBenchmark {
    static func measure(host: String, mib: Int, port: UInt16 = 49729, connectTimeout: TimeInterval = 10) async throws -> String {
        guard [16, 32, 64, 128].contains(mib) else { throw ExplorerError("Invalid LAN test size.") }
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else { throw ExplorerError("Invalid LAN test port.") }
        let connection = NWConnection(host: .init(host), port: endpointPort, using: .tcp)
        let queue = DispatchQueue(label: "Newexplorer.LAN")
        let deadline = DispatchWorkItem { connection.cancel() }
        queue.asyncAfter(deadline: .now() + 300, execute: deadline)
        defer { deadline.cancel(); connection.cancel() }
        return try await withTaskCancellationHandler {
            try await waitReady(connection, queue: queue, timeout: connectTimeout)
            let bytes = mib << 20
            var header = Data("NXL1".utf8)
            var count = UInt32(bytes).bigEndian
            withUnsafeBytes(of: &count) { header.append(contentsOf: $0) }
            var block = Data(count: 256 << 10)
            let randomStatus = block.withUnsafeMutableBytes { buffer in
                SecRandomCopyBytes(kSecRandomDefault, buffer.count, buffer.baseAddress!)
            }
            guard randomStatus == errSecSuccess else { throw ExplorerError("Random data unavailable.") }
            try await send(header, connection)
            guard try await receive(1, connection) == Data("R".utf8) else { throw ExplorerError("Unexpected LAN peer.") }
            let start = ProcessInfo.processInfo.systemUptime
            for _ in 0..<(bytes / block.count) { try await send(block, connection) }
            guard try await receive(1, connection) == Data("A".utf8) else { throw ExplorerError("Incomplete LAN upload.") }
            let midpoint = ProcessInfo.processInfo.systemUptime
            try await send(Data("D".utf8), connection)
            var remaining = bytes
            while remaining > 0 { remaining -= try await receive(min(remaining, block.count), connection).count }
            let end = ProcessInfo.processInfo.systemUptime
            let upload = TransferRate.speedText(Double(bytes) / max(midpoint - start, 0.001))
            let download = TransferRate.speedText(Double(bytes) / max(end - midpoint, 0.001))
            return "iPhone → Windows: " + upload + "\nWindows → iPhone: " + download
        } onCancel: { connection.cancel() }
    }

    private static func waitReady(_ connection: NWConnection, queue: DispatchQueue, timeout: TimeInterval) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let wait = ReadyWait(continuation)
            let timer = DispatchWorkItem {
                wait.finish(.failure(ExplorerError("LAN peer didn’t answer on port 49729. Check that Scripts/lan_peer.py is running and allowed by Windows Firewall."))) {
                    connection.stateUpdateHandler = nil
                    connection.cancel()
                }
            }
            wait.arm(timer)
            let finish: @Sendable (Result<Void, Error>) -> Void = { result in
                wait.finish(result) { connection.stateUpdateHandler = nil }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(.success(()))
                case let .failed(error):
                    finish(.failure(error))
                case let .waiting(error):
                    if case let .posix(code) = error, code == .ECONNREFUSED || code == .EHOSTUNREACH || code == .ENETUNREACH {
                        connection.cancel()
                        finish(.failure(ExplorerError("LAN peer refused the connection. Start py -3 Scripts/lan_peer.py on Windows and allow TCP 49729.")))
                    }
                case .cancelled:
                    finish(.failure(CancellationError()))
                default:
                    break
                }
            }
            queue.asyncAfter(deadline: .now() + timeout, execute: timer)
            connection.start(queue: queue)
        }
    }

    private static func send(_ data: Data, _ connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    private static func receive(_ maximum: Int, _ connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { data, _, _, error in
                if let error { continuation.resume(throwing: error) }
                else if let data, !data.isEmpty { continuation.resume(returning: data) }
                else { continuation.resume(throwing: ExplorerError("LAN peer disconnected.")) }
            }
        }
    }
}

// Waits for a connection to be ready, a failure or the timeout, whichever comes first,
// from callbacks that run on any thread. Only the first one resumes the caller.
private final class ReadyWait: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var timer: DispatchWorkItem?
    init(_ continuation: CheckedContinuation<Void, Error>) { self.continuation = continuation }
    func arm(_ timer: DispatchWorkItem) { lock.withLock { self.timer = timer } }
    // Runs `cleanup` and resumes, the first time only.
    func finish(_ result: Result<Void, Error>, cleanup: () -> Void = {}) {
        lock.lock()
        let waiting = continuation
        let pending = timer
        continuation = nil
        timer = nil
        lock.unlock()
        guard let waiting else { return }
        pending?.cancel()
        cleanup()
        waiting.resume(with: result)
    }
}
