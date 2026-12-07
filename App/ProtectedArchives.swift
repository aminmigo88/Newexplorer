import Foundation
import PLzmaSDK
import CArchive

struct ArchivePasswordError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum ProtectedArchives {
    private static let sevenZipSignature: [UInt8] = [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]

    private static func looksLikeSevenZip(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: sevenZipSignature.count) else { return false }
        return Array(head) == sevenZipSignature
    }

    static func sevenZipItems(_ input: URL, password: String) throws -> [ArchiveItem] {
        let decoder = try PLzmaSDK.Decoder(stream: InStream(path: PLzmaSDK.Path(input.path)), fileType: .sevenZ)
        if !password.isEmpty { try decoder.setPassword(password) }
        let opened: Bool
        do {
            opened = try decoder.open()
        } catch {
            if looksLikeSevenZip(input) {
                throw ArchivePasswordError(password.isEmpty
                    ? "Enter the password to browse this 7z archive."
                    : "Couldn’t open the 7z archive. Check its password.")
            }
            throw error
        }
        guard opened else {
            if looksLikeSevenZip(input) {
                throw ArchivePasswordError(password.isEmpty
                    ? "Enter the password to browse this 7z archive."
                    : "Couldn’t open the 7z archive. Check its password.")
            }
            throw ExplorerError("Couldn’t open the 7z archive.")
        }
        var result: [ArchiveItem] = []
        let total = try decoder.count()
        for index in 0..<total {
            let item = try decoder.item(at: index)
            let raw = try item.path().description
            guard let path = ArchiveTools.normalized(raw) else { continue }
            let mod = item.modificationDate
            let date: Date? = mod.timeIntervalSince1970 > 0 ? mod : nil
            let size = Int64(min(item.size, UInt64(Int64.max)))
            result.append(ArchiveItem(rawPath: raw, path: path, isFolder: item.isDir,
                                      size: size, date: date, encrypted: item.encrypted))
        }
        return result
    }

    static func sevenZipUnpack(_ input: URL, targets: [(ArchiveItem, URL)], password: String,
                               meter: TransferMeter? = nil) throws {
        try meter?.check()
        let decoder = try PLzmaSDK.Decoder(stream: InStream(path: PLzmaSDK.Path(input.path)), fileType: .sevenZ)
        if !password.isEmpty { try decoder.setPassword(password) }
        let opened: Bool
        do {
            opened = try decoder.open()
        } catch {
            if looksLikeSevenZip(input) {
                throw ArchivePasswordError(password.isEmpty
                    ? "Enter the password to open items from this 7z archive."
                    : "Couldn’t open the 7z archive. Check its password.")
            }
            throw error
        }
        guard opened else {
            if looksLikeSevenZip(input) {
                throw ArchivePasswordError(password.isEmpty
                    ? "Enter the password to open items from this 7z archive."
                    : "Couldn’t open the 7z archive. Check its password.")
            }
            throw ExplorerError("Couldn’t open the 7z archive.")
        }
        var remaining: [String: (ArchiveItem, URL)] = [:]
        for pair in targets where remaining[pair.0.rawPath] == nil {
            remaining[pair.0.rawPath] = pair
        }
        let streams = try ItemOutStreamArray()
        var planned: [(url: URL, date: Date?, size: Int64)] = []
        let total = try decoder.count()
        do {
            for index in 0..<total {
                if remaining.isEmpty { break }
                try meter?.check()
                let item = try decoder.item(at: index)
                guard !item.isDir else { continue }
                let raw = try item.path().description
                guard let (archiveItem, destination) = remaining.removeValue(forKey: raw) else { continue }
                if item.encrypted && password.isEmpty {
                    throw ArchivePasswordError("“\(destination.lastPathComponent)” is password-protected.")
                }
                try Files.fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard !Files.fm.fileExists(atPath: destination.path) else {
                    throw ExplorerError("The archive contains conflicting or duplicate paths.")
                }
                try streams.add(item: item, stream: OutStream(path: PLzmaSDK.Path(destination.path)))
                planned.append((destination, archiveItem.date, Int64(min(item.size, UInt64(Int64.max)))))
            }
            if let missing = remaining.values.first {
                throw ExplorerError("Couldn’t unpack “\(missing.0.path)” from “\(input.lastPathComponent)”.")
            }
            if streams.count > 0 {
                try meter?.check()
                let extracted: Bool
                do {
                    extracted = try decoder.extract(itemsToStreams: streams)
                } catch {
                    throw ArchivePasswordError("Couldn’t decrypt or unpack this 7z archive. Check the password.")
                }
                guard extracted else {
                    throw ArchivePasswordError("Couldn’t decrypt or unpack this 7z archive. Check the password.")
                }
                for entry in planned {
                    try meter?.check()
                    meter?.add(entry.size)
                    if let date = entry.date {
                        var copy = entry.url
                        var values = URLResourceValues()
                        values.contentModificationDate = date
                        try? copy.setResourceValues(values)
                    }
                }
            }
        } catch {
            for entry in planned { try? Files.fm.removeItem(at: entry.url) }
            throw error
        }
    }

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
