import Foundation
import Network
import Security

enum LANBenchmark {
    static func measure(host: String, mib: Int) async throws -> String {
        guard [16, 32, 64, 128].contains(mib) else { throw ExplorerError("Invalid LAN test size.") }
        let connection = NWConnection(host: .init(host), port: 49729, using: .tcp)
        let queue = DispatchQueue(label: "Newexplorer.LAN")
        let deadline = DispatchWorkItem { connection.cancel() }
        queue.asyncAfter(deadline: .now() + 300, execute: deadline)
        defer { deadline.cancel(); connection.cancel() }
        connection.start(queue: queue)
        return try await withTaskCancellationHandler {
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
            let upload = TransferRate.speedText(Double(bytes) / (midpoint - start))
            let download = TransferRate.speedText(Double(bytes) / (end - midpoint))
            return "iPhone → Windows: " + upload + "\nWindows → iPhone: " + download
        } onCancel: { connection.cancel() }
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
