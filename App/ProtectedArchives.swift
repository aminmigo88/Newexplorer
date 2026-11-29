import Foundation
import PLzmaSDK
import CArchive

enum ProtectedArchives {
    // The decoder writes only to streams we create at validated paths. Archive metadata
    // never creates links, special files or output paths outside the fresh staging folder.
    static func sevenZip(_ input: URL, to output: URL, password: String) throws {
        let decoder = try PLzmaSDK.Decoder(stream: InStream(path: PLzmaSDK.Path(input.path)), fileType: .sevenZ)
        if !password.isEmpty { try decoder.setPassword(password) }
        guard try decoder.open() else { throw ExplorerError("Couldn’t open the 7z archive. Check its password and contents.") }
        let streams = try ItemOutStreamArray()
        var seen = Set<String>()
        var required: UInt64 = 0
        let free = ArchiveTools.availableBytes(at: output.deletingLastPathComponent())
        try Files.fm.createDirectory(at: output, withIntermediateDirectories: false)
        for index in 0..<(try decoder.count()) {
            let item = try decoder.item(at: index)
            guard let path = ArchiveTools.normalized(try item.path().description),
                  seen.insert(path.precomposedStringWithCanonicalMapping.lowercased()).inserted else {
                throw ExplorerError("The 7z archive contains an unsafe or conflicting path.")
            }
            let url = output.appendingPathComponent(path)
            let (sum, overflow) = required.addingReportingOverflow(item.size)
            guard !overflow, free.map({ sum <= UInt64(max(0, $0)) }) ?? true else { throw ExplorerError("Insufficient space for this archive.") }
            required = sum
            try Files.fm.createDirectory(at: item.isDir ? url : url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !item.isDir { try streams.add(item: item, stream: OutStream(path: PLzmaSDK.Path(url.path))) }
        }
        if streams.count > 0 {
            guard try decoder.extract(itemsToStreams: streams) else { throw ExplorerError("Extraction failed. Check the archive password.") }
        }
    }

    static func zip(_ input: URL, to output: URL, password: String) throws {
        ArchiveTools.ensureUTF8Locale()
        guard let archive = archive_read_new() else { throw ExplorerError("Couldn’t initialize ZIP extraction.") }
        defer { _ = archive_read_free(archive) }
        func check(_ code: Int32) throws {
            guard code == ARCHIVE_OK || code == ARCHIVE_WARN else {
                throw ExplorerError(archive_error_string(archive).map { String(cString: $0) } ?? "ZIP extraction failed.")
            }
        }
        try check(archive_read_support_format_zip(archive))
        try check(archive_read_add_passphrase(archive, password))
        try input.withUnsafeFileSystemRepresentation { representation in
            guard let representation else { throw ExplorerError("Couldn’t open the ZIP archive.") }
            try check(archive_read_open_filename(archive, representation, 65536))
        }
        defer { _ = archive_read_close(archive) }
        let free = ArchiveTools.availableBytes(at: output.deletingLastPathComponent())
        var required: Int64 = 0
        try Files.fm.createDirectory(at: output, withIntermediateDirectories: false)
        var entry: OpaquePointer?
        var seen = Set<String>()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let result = archive_read_next_header(archive, &entry)
            if result == ARCHIVE_EOF { break }
            if result == ARCHIVE_RETRY { continue }
            try check(result)
            guard let entry, let raw = ArchiveTools.entryPath(entry) else {
                throw ExplorerError("The ZIP archive contains an unreadable entry path.")
            }
            let type = archive_entry_filetype(entry) & mode_t(0o170000)
            if type == mode_t(0o040000) && (raw == "." || raw.replacingOccurrences(of: "./", with: "").isEmpty) { continue }
            guard let path = ArchiveTools.normalized(raw),
                  seen.insert(path.precomposedStringWithCanonicalMapping.lowercased()).inserted,
                  !ArchiveTools.hasLink(entry) else {
                throw ExplorerError("The ZIP contains a link or a conflicting or unsafe path.")
            }
            let url = output.appendingPathComponent(path)
            if type == mode_t(0o040000) {
                try Files.fm.createDirectory(at: url, withIntermediateDirectories: true)
                continue
            }
            guard type == mode_t(0o100000) else { throw ExplorerError("Unsupported ZIP entry type.") }
            try Files.fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url, options: .withoutOverwriting)
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            while true {
                let count = buffer.withUnsafeMutableBytes { archive_read_data(archive, $0.baseAddress, $0.count) }
                guard count >= 0 else { throw ExplorerError("Couldn’t decrypt or verify this ZIP entry. Check the password.") }
                if count == 0 { break }
                let next = required.addingReportingOverflow(Int64(count))
                guard !next.overflow, free.map({ next.partialValue < $0 }) ?? true else {
                    throw ExplorerError("Insufficient space for this archive.")
                }
                required = next.partialValue
                try handle.write(contentsOf: Data(buffer.prefix(count)))
            }
        }
    }
}
