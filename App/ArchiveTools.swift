import CArchive
import Darwin
import Foundation

enum ArchiveTools {
    private static let localeLock = NSLock()

    // iOS apps launch with the ASCII "C" ctype locale, and CArchive is built without iconv.
    // Switching LC_CTYPE to UTF-8 lets libarchive decode non-ASCII filenames without changing LC_NUMERIC.
    static func ensureUTF8Locale() {
        localeLock.lock()
        defer { localeLock.unlock() }
        guard let current = setlocale(LC_CTYPE, nil) else { return }
        let name = String(cString: current)
        if name == "C" || name == "POSIX" {
            _ = setlocale(LC_CTYPE, "UTF-8") ?? setlocale(LC_CTYPE, "en_US.UTF-8") ?? setlocale(LC_CTYPE, "C.UTF-8")
        }
    }

    // Includes purgeable APFS space on iPhone so multi-gigabyte RAR/7z/ZIP archives aren't rejected prematurely.
    static func availableBytes(at directory: URL) -> Int64? {
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        let values = try? directory.resourceValues(forKeys: keys)
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return values?.volumeAvailableCapacity.map { Int64($0) }
    }

    static func entryPath(_ entry: OpaquePointer) -> String? {
        if let utf8 = archive_entry_pathname_utf8(entry), utf8.pointee != 0 { return String(cString: utf8) }
        if let raw = archive_entry_pathname(entry), raw.pointee != 0 { return String(cString: raw) }
        return nil
    }

    static func hasLink(_ entry: OpaquePointer) -> Bool {
        archive_entry_hardlink_is_set(entry) != 0
            || archive_entry_hardlink_utf8(entry) != nil
            || archive_entry_hardlink(entry) != nil
            || archive_entry_symlink_utf8(entry) != nil
            || archive_entry_symlink(entry) != nil
            || (archive_entry_filetype(entry) & mode_t(0o170000)) == mode_t(0o120000)
    }

    // Extracts into a hidden folder next to the archive, then names it "<archive> - extracted"
    // (with a number added if that name is taken). Nothing goes through a temporary copy.
    @discardableResult
    static func extract(_ archive: URL, password: String = "") throws -> URL {
        let folder = archive.deletingLastPathComponent()
        let staging = try Files.staging(in: folder)
        defer { try? Files.fm.removeItem(at: staging) }
        let base = archive.lastPathComponent + " - extracted"
        let output = staging.appendingPathComponent(try safeName(base))
        try Files.read(archive) { input in
            let ext = archive.pathExtension.lowercased()
            if ext == "7z" {
                try ProtectedArchives.sevenZip(input, to: output, password: password)
                return
            }
            if ext == "zip" && !password.isEmpty {
                try ProtectedArchives.zip(input, to: output, password: password)
                return
            }
            try extractStream(input, to: output, free: availableBytes(at: folder))
        }
        let name = Files.uniqueName(base, isFolder: true) { Files.fm.fileExists(atPath: folder.appendingPathComponent($0).path) }
        try Files.publish(output, into: folder, as: name, replacing: false)
        return folder.appendingPathComponent(name)
    }
}

// An archive opened like a folder. Its listing is read once and kept while the pane shows it.
final class ArchiveRef {
    let url: URL
    // Where the archive file lives; holds the folder access while the archive is browsed.
    let parent: Location
    let password: String
    private let temporaryWorkspace: URL?
    private let lock = NSLock()
    private var cached: [ArchiveItem]?
    init(url: URL, parent: Location, password: String = "", temporaryWorkspace: URL? = nil) {
        self.url = url
        self.parent = parent
        self.password = password
        self.temporaryWorkspace = temporaryWorkspace
        if let temporaryWorkspace { Files.protectWorkspace(temporaryWorkspace) }
    }
    deinit {
        if let temporaryWorkspace {
            Files.releaseWorkspace(temporaryWorkspace)
            try? Files.fm.removeItem(at: temporaryWorkspace)
        }
    }
    var name: String { url.lastPathComponent }
    func items() throws -> [ArchiveItem] {
        lock.lock()
        if let cached { lock.unlock(); return cached }
        lock.unlock()
        let loaded = try withExtendedLifetime(parent) {
            try Files.read(url) { try ArchiveTools.items(in: $0, password: password) }
        }
        lock.lock()
        cached = loaded
        lock.unlock()
        return loaded
    }
}

struct ArchiveItem {
    let rawPath: String
    let path: String
    let isFolder: Bool
    let size: Int64
    let date: Date?
    let encrypted: Bool
}

extension ArchiveTools {
    static let browsableTypes: Set<String> = ["zip", "rar", "tar", "tgz", "iso", "7z"]
    static func isBrowsable(_ name: String) -> Bool {
        let lower = name.lowercased()
        return browsableTypes.contains((lower as NSString).pathExtension) || lower.hasSuffix(".tar.gz")
    }

    // Entries with unsafe paths, links or special files are left out of the listing.
    static func items(in archive: URL, password: String = "") throws -> [ArchiveItem] {
        if archive.pathExtension.lowercased() == "7z" {
            return try ProtectedArchives.sevenZipItems(archive, password: password)
        }
        return try withOpenArchive(at: archive) { handle in
            var result: [ArchiveItem] = []
            while let entry = try nextHeader(handle, name: archive.lastPathComponent) {
                let kind = archive_entry_filetype(entry) & mode_t(0o170000)
                if (kind == mode_t(0o100000) || kind == mode_t(0o040000)), !hasLink(entry),
                   let raw = entryPath(entry), let path = normalized(raw) {
                    let size = archive_entry_size_is_set(entry) != 0 ? max(archive_entry_size(entry), 0) : 0
                    result.append(ArchiveItem(rawPath: raw, path: path, isFolder: kind == mode_t(0o040000),
                                              size: size, date: modificationDate(entry),
                                              encrypted: isEncrypted(entry)))
                }
                let skip = archive_read_data_skip(handle)
                guard skip == ARCHIVE_OK || skip == ARCHIVE_WARN else {
                    throw ExplorerError(errorMessage(handle, fallback: "Couldn’t read “\(archive.lastPathComponent)”."))
                }
            }
            return result
        }
    }

    static func normalized(_ raw: String) -> String? {
        var path = raw
        while path.hasPrefix("./") { path.removeFirst(2) }
        while path.hasSuffix("/") { path.removeLast() }
        guard !path.isEmpty, !path.hasPrefix("/") else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.allSatisfy({ (try? safeName($0)) != nil }) else { return nil }
        return parts.joined(separator: "/")
    }

    // Folders come from directory entries and from the paths of the files inside them.
    static func children(of inner: String, in items: [ArchiveItem]) -> [Entry] {
        let prefix = inner.isEmpty ? "" : inner + "/"
        var folders: [String: Entry] = [:]
        var files: [Entry] = []
        var seen = Set<String>()
        for item in items where item.path.hasPrefix(prefix) && item.path.count > prefix.count {
            let parts = item.path.dropFirst(prefix.count).split(separator: "/")
            guard let first = parts.first else { continue }
            let name = String(first)
            if parts.count > 1 || item.isFolder {
                if folders[name] == nil || (parts.count == 1 && folders[name]?.date == nil) {
                    folders[name] = Entry(id: prefix + name, name: name, isFolder: true, bytes: nil,
                                          date: parts.count == 1 ? item.date : nil)
                }
            } else if seen.insert(name).inserted {
                files.append(Entry(id: item.rawPath, name: name, isFolder: false, bytes: item.size, date: item.date,
                                   note: item.encrypted ? "Password-protected" : nil))
            }
        }
        return Array(folders.values) + files
    }

    // Unpacks one file, or one folder with everything inside it, in a single sequential pass.
    static func unpack(_ entry: Entry, from ref: ArchiveRef, into folder: URL, meter: TransferMeter? = nil) throws -> URL {
        let items = try ref.items()
        let target = folder.appendingPathComponent(try safeName(entry.name))
        let files: [(ArchiveItem, URL)]
        var folders: [URL] = []
        if entry.isFolder {
            let prefix = entry.id + "/"
            let inside = items.filter { $0.path.hasPrefix(prefix) }
            folders = [target] + inside.filter(\.isFolder).map { target.appendingPathComponent(String($0.path.dropFirst(prefix.count))) }
            files = inside.filter { !$0.isFolder }.map { ($0, target.appendingPathComponent(String($0.path.dropFirst(prefix.count)))) }
        } else {
            guard let item = items.first(where: { $0.rawPath == entry.id && !$0.isFolder }) else {
                throw ExplorerError("“\(entry.name)” is no longer in the archive.")
            }
            files = [(item, target)]
        }
        let ext = ref.url.pathExtension.lowercased()
        if ext == "7z" {
            if ref.password.isEmpty && files.contains(where: { $0.0.encrypted }) {
                throw ArchivePasswordError("“\(entry.name)” is password-protected. Reopen the 7z archive with its password or use Extract with password.")
            }
        } else if !files.allSatisfy({ !$0.0.encrypted }) {
            throw ExplorerError(ext == "zip"
                ? "“\(entry.name)” is password-protected. Use Extract with password from the ZIP file’s menu."
                : "“\(entry.name)” is password-protected. Encrypted \(ext.uppercased()) archives aren’t supported.")
        }
        var seenTargets = Set<String>()
        for (_, destination) in files {
            let key = destination.standardizedFileURL.path.precomposedStringWithCanonicalMapping.lowercased()
            guard seenTargets.insert(key).inserted else {
                throw ExplorerError("The archive contains conflicting or duplicate paths.")
            }
        }
        let needed = files.reduce(Int64(0)) { $0 + $1.0.size }
        if let free = availableBytes(at: folder.deletingLastPathComponent()), needed >= free {
            throw ExplorerError("There is not enough free space to open “\(entry.name)”.")
        }
        try withExtendedLifetime(ref.parent) {
            try Files.read(ref.url) { archiveURL in
                try Files.fm.createDirectory(at: folder, withIntermediateDirectories: true)
                for directory in folders { try Files.fm.createDirectory(at: directory, withIntermediateDirectories: true) }
                guard !files.isEmpty else { return }
                if ext == "7z" {
                    try ProtectedArchives.sevenZipUnpack(archiveURL, targets: files, password: ref.password, meter: meter)
                    return
                }
                var remaining: [String: (ArchiveItem, URL)] = [:]
                for pair in files where remaining[pair.0.rawPath] == nil {
                    remaining[pair.0.rawPath] = pair
                }
                try withOpenArchive(at: archiveURL) { archive in
                    while !remaining.isEmpty, let header = try nextHeader(archive, name: ref.name) {
                        try meter?.check()
                        let kind = archive_entry_filetype(header) & mode_t(0o170000)
                        guard kind == mode_t(0o100000), !hasLink(header), let raw = entryPath(header),
                              let (item, output) = remaining.removeValue(forKey: raw) else {
                            let skip = archive_read_data_skip(archive)
                            guard skip == ARCHIVE_OK || skip == ARCHIVE_WARN else {
                                throw ExplorerError(errorMessage(archive, fallback: "Couldn’t read “\(ref.name)”."))
                            }
                            continue
                        }
                        try Files.fm.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
                        guard !Files.fm.fileExists(atPath: output.path) else {
                            throw ExplorerError("The archive contains conflicting or duplicate paths.")
                        }
                        try Data().write(to: output, options: .withoutOverwriting)
                        _ = try writeEntryData(from: archive, entry: header, to: output, meter: meter, limit: nil)
                        applyModificationDate(item.date ?? modificationDate(header), to: output)
                    }
                }
                if let missing = remaining.values.first {
                    throw ExplorerError("Couldn’t unpack “\(missing.0.path)” from “\(ref.name)”.")
                }
            }
        }
        return target
    }

    private static func extractStream(_ input: URL, to output: URL, free: Int64?) throws {
        try Files.fm.createDirectory(at: output, withIntermediateDirectories: false)
        var seen = Set<String>()
        var total: Int64 = 0
        var folderDates: [(URL, Date)] = []
        try withOpenArchive(at: input) { archive in
            while let entry = try nextHeader(archive, name: input.lastPathComponent) {
                let kind = archive_entry_filetype(entry) & mode_t(0o170000)
                guard let raw = entryPath(entry) else {
                    throw ExplorerError("This archive contains an unreadable entry path.")
                }
                // "./" names the archive's own top folder, not an item.
                if kind == mode_t(0o040000) && (raw == "." || raw.replacingOccurrences(of: "./", with: "").isEmpty) {
                    _ = archive_read_data_skip(archive)
                    continue
                }
                guard (kind == mode_t(0o100000) || kind == mode_t(0o040000)), !hasLink(entry), !isEncrypted(entry) else {
                    throw ExplorerError("This archive contains an encrypted item, link or unsupported file type.")
                }
                guard let path = normalized(raw),
                      seen.insert(path.precomposedStringWithCanonicalMapping.lowercased()).inserted else {
                    throw ExplorerError("The archive contains conflicting or unsupported paths.")
                }
                let declared = archive_entry_size_is_set(entry) != 0 ? archive_entry_size(entry) : 0
                let sum = total.addingReportingOverflow(max(declared, 0))
                guard declared >= 0, !sum.overflow, free.map({ sum.partialValue < $0 }) ?? true else {
                    throw ExplorerError("There is not enough free space to extract this archive.")
                }
                if kind == mode_t(0o040000) {
                    let directory = output.appendingPathComponent(path, isDirectory: true)
                    try Files.fm.createDirectory(at: directory, withIntermediateDirectories: true)
                    if let date = modificationDate(entry) { folderDates.append((directory, date)) }
                    _ = archive_read_data_skip(archive)
                    total = sum.partialValue
                } else {
                    let destination = output.appendingPathComponent(path, isDirectory: false)
                    try Files.fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data().write(to: destination, options: .withoutOverwriting)
                    let written = try writeEntryData(from: archive, entry: entry, to: destination, meter: nil, limit: free.map { $0 - total })
                    let used = total.addingReportingOverflow(max(declared, written))
                    guard !used.overflow else { throw ExplorerError("There is not enough free space to extract this archive.") }
                    total = used.partialValue
                    applyModificationDate(modificationDate(entry), to: destination)
                }
            }
        }
        for (directory, date) in folderDates.reversed() {
            applyModificationDate(date, to: directory)
        }
    }

    private static func withOpenArchive<T>(at url: URL, _ body: (OpaquePointer) throws -> T) throws -> T {
        ensureUTF8Locale()
        return try url.withUnsafeFileSystemRepresentation { representation in
            guard let representation else {
                throw ExplorerError("Couldn’t open “\(url.lastPathComponent)”.")
            }
            guard let archive = archive_read_new() else {
                throw ExplorerError("Couldn’t initialize the archive reader.")
            }
            defer { _ = archive_read_free(archive) }
            _ = archive_read_support_filter_none(archive)
            _ = archive_read_support_filter_gzip(archive)
            _ = archive_read_support_filter_compress(archive)
            _ = archive_read_support_filter_uu(archive)
            _ = archive_read_support_filter_rpm(archive)
            _ = archive_read_support_format_7zip(archive)
            _ = archive_read_support_format_ar(archive)
            _ = archive_read_support_format_cab(archive)
            _ = archive_read_support_format_cpio(archive)
            _ = archive_read_support_format_empty(archive)
            _ = archive_read_support_format_iso9660(archive)
            _ = archive_read_support_format_lha(archive)
            _ = archive_read_support_format_mtree(archive)
            _ = archive_read_support_format_rar(archive)
            _ = archive_read_support_format_rar5(archive)
            _ = archive_read_support_format_tar(archive)
            _ = archive_read_support_format_warc(archive)
            _ = archive_read_support_format_zip(archive)
            let status = archive_read_open_filename(archive, representation, 65536)
            guard status == ARCHIVE_OK || status == ARCHIVE_WARN else {
                throw ExplorerError(errorMessage(archive, fallback: "Couldn’t open “\(url.lastPathComponent)”."))
            }
            defer { _ = archive_read_close(archive) }
            return try body(archive)
        }
    }

    private static func nextHeader(_ archive: OpaquePointer, name: String) throws -> OpaquePointer? {
        var entry: OpaquePointer?
        while true {
            let status = archive_read_next_header(archive, &entry)
            if status == ARCHIVE_EOF { return nil }
            if status == ARCHIVE_RETRY { continue }
            guard status == ARCHIVE_OK || status == ARCHIVE_WARN else {
                throw ExplorerError(errorMessage(archive, fallback: "Couldn’t read “\(name)”."))
            }
            if let entry { return entry }
        }
    }

    private static func writeEntryData(from archive: OpaquePointer, entry: OpaquePointer, to destination: URL,
                                       meter: TransferMeter?, limit: Int64?) throws -> Int64 {
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        var endOffset: Int64 = 0
        while true {
            var buffer: UnsafeRawPointer?
            var size = 0
            var offset: Int64 = 0
            let status = archive_read_data_block(archive, &buffer, &size, &offset)
            if status == ARCHIVE_EOF { break }
            if status == ARCHIVE_RETRY { continue }
            guard status == ARCHIVE_OK || status == ARCHIVE_WARN else {
                throw ExplorerError(errorMessage(archive, fallback: "Couldn’t unpack “\(destination.lastPathComponent)”."))
            }
            guard offset >= 0 else { throw ExplorerError("The archive is damaged.") }
            try meter?.check()
            guard let buffer, size > 0 else { continue }
            let nextEnd = offset.addingReportingOverflow(Int64(size))
            guard !nextEnd.overflow else { throw ExplorerError("The archive entry is too large.") }
            if let limit, nextEnd.partialValue >= limit {
                throw ExplorerError("There is not enough free space to extract this archive.")
            }
            try handle.seek(toOffset: UInt64(offset))
            try handle.write(contentsOf: Data(bytes: buffer, count: size))
            meter?.add(Int64(size))
            endOffset = max(endOffset, nextEnd.partialValue)
        }
        if archive_entry_size_is_set(entry) != 0 {
            let declared = archive_entry_size(entry)
            if declared > endOffset {
                if let limit, declared >= limit {
                    throw ExplorerError("There is not enough free space to extract this archive.")
                }
                try handle.truncate(atOffset: UInt64(declared))
                endOffset = declared
            }
        }
        return endOffset
    }

    private static func modificationDate(_ entry: OpaquePointer) -> Date? {
        archive_entry_mtime_is_set(entry) != 0 ? Date(timeIntervalSince1970: TimeInterval(archive_entry_mtime(entry))) : nil
    }

    private static func isEncrypted(_ entry: OpaquePointer) -> Bool {
        archive_entry_is_data_encrypted(entry) != 0 || archive_entry_is_metadata_encrypted(entry) != 0
    }

    private static func applyModificationDate(_ date: Date?, to url: URL) {
        guard let date else { return }
        var copy = url
        var values = URLResourceValues()
        values.contentModificationDate = date
        try? copy.setResourceValues(values)
    }

    private static func errorMessage(_ archive: OpaquePointer, fallback: String) -> String {
        if let raw = archive_error_string(archive) {
            let text = String(cString: raw).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
        }
        return fallback
    }
}
