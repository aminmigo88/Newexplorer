import Citadel
import Foundation
import NIOCore

// SFTP answers each request before the app sends the next one unless several are sent at once.
// These keep a few reads or writes in flight, so a slow link doesn't sit idle between pieces.
// Both SFTP paths (saved servers and Quick SFTP transfer) copy files through here.
enum SFTPPipeline {
    static let readSize = 64 * 1024
    // Citadel splits every write at 32,000 bytes, so one piece is one request.
    static let writeSize = 32_000
    static let window = 8

    // Reads from offset 0 to the end and hands each piece to `deliver` in file order.
    // A server may send less than asked; the rest of that piece is fetched before the next one is delivered.
    @discardableResult
    static func read(window: Int = window, pieceSize: Int = readSize,
                                 fetch: @escaping @Sendable (UInt64, UInt32) async throws -> Data,
                                 deliver: (Data) throws -> Void) async throws -> UInt64 {
        let size = UInt64(max(1, pieceSize))
        let depth = max(1, window)
        var pending: [(offset: UInt64, task: Task<Data, Error>)] = []
        var next: UInt64 = 0
        var total: UInt64 = 0
        do {
            reading: while true {
                while pending.count < depth {
                    let offset = next
                    pending.append((offset: offset, task: Task { try await fetch(offset, UInt32(size)) }))
                    next += size
                }
                try Task.checkCancellation()
                let first = pending.removeFirst()
                var piece = try await first.task.value
                if piece.isEmpty { break reading }
                var ended = false
                while UInt64(piece.count) < size {
                    let more = try await fetch(first.offset + UInt64(piece.count), UInt32(size - UInt64(piece.count)))
                    if more.isEmpty { ended = true; break }
                    piece.append(more)
                }
                try deliver(piece)
                total += UInt64(piece.count)
                if ended { break reading }
            }
        } catch {
            for item in pending { item.task.cancel() }
            for item in pending { _ = try? await item.task.value }
            throw error
        }
        // Reads past the end come back empty; wait for them so none outlives the file handle.
        for item in pending { item.task.cancel() }
        for item in pending { _ = try? await item.task.value }
        return total
    }

    // Sends the pieces that `source` returns, with several writes in flight. Each piece carries its own offset,
    // so the order they land in doesn't matter. `sent` runs in order once each piece is confirmed.
    @discardableResult
    static func write(window: Int = window, pieceSize: Int = writeSize,
                                  source: (Int) throws -> Data?,
                                  send: @escaping @Sendable (Data, UInt64) async throws -> Void,
                                  sent: (Int) throws -> Void = { _ in }) async throws -> UInt64 {
        let size = max(1, pieceSize)
        let depth = max(1, window)
        var pending: [(count: Int, task: Task<Void, Error>)] = []
        var offset: UInt64 = 0
        var finished = false
        do {
            while true {
                while !finished && pending.count < depth {
                    try Task.checkCancellation()
                    guard let data = try source(size), !data.isEmpty else { finished = true; break }
                    let at = offset
                    pending.append((count: data.count, task: Task { try await send(data, at) }))
                    offset += UInt64(data.count)
                }
                guard !pending.isEmpty else { break }
                let first = pending.removeFirst()
                try await first.task.value
                try sent(first.count)
            }
        } catch {
            for item in pending { item.task.cancel() }
            for item in pending { _ = try? await item.task.value }
            throw error
        }
        return offset
    }

    // Copies a whole remote file into `writer`.
    @discardableResult
    static func download(_ file: SFTPFile, into writer: FileHandle,
                                     progress: (Int) throws -> Void = { _ in }) async throws -> UInt64 {
        let remote = RemoteFile(file: file)
        return try await read(fetch: { offset, length in
            let buffer = try await remote.file.read(from: offset, length: length)
            return Data(buffer.readableBytesView)
        }, deliver: { piece in
            try writer.write(contentsOf: piece)
            try progress(piece.count)
        })
    }

    // Copies everything `reader` holds into a remote file opened for writing.
    @discardableResult
    static func upload(from reader: FileHandle, to file: SFTPFile,
                                   before: () throws -> Void = {},
                                   progress: (Int) throws -> Void = { _ in }) async throws -> UInt64 {
        let remote = RemoteFile(file: file)
        return try await write(source: { count in
            try before()
            return try reader.read(upToCount: count)
        }, send: { data, offset in
            try await remote.file.write(ByteBuffer(bytes: data), at: offset)
        }, sent: progress)
    }

    // Citadel's file handle isn't marked Sendable, but its requests are queued on one event loop,
    // so several reads or writes on the same handle at once are safe.
    private struct RemoteFile: @unchecked Sendable { let file: SFTPFile }
}
