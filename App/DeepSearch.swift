import Foundation

// Search inside subfolders: names that contain the text anywhere below the pane's location.
// Each result keeps the folder it is in, so it can be opened, copied, moved or sent from the results.
struct Found {
    let entry: Entry
    let home: Location
}

enum DeepSearch {
    static let limit = 500
    static let maxGrepBytes = 2 * 1024 * 1024

    static func supports(_ location: Location) -> Bool {
        switch location {
        case .folder, .place, .share, .sftp, .webdav, .archive: return true
        case .photos, .selectedFiles: return false
        }
    }

    static func supportsContentSearch(_ location: Location) -> Bool {
        switch location {
        case .folder, .place: return true
        case .share, .sftp, .webdav, .archive, .photos, .selectedFiles: return false
        }
    }

    static func run(_ text: String, in location: Location, hidden: Bool, contentSearch: Bool = false) async throws -> [Found] {
        switch location {
        case let .folder(grant, url):
            return try await local(text, below: url, grant: grant, hidden: hidden, contentSearch: contentSearch)
        case let .place(place):
            var results: [Found] = []
            var seen = Set<String>()
            for (grant, url, label) in await placeFolders(place) {
                let batch = try await local(text, below: url, grant: grant, hidden: hidden, label: label, contentSearch: contentSearch)
                for found in batch where seen.insert(found.entry.id).inserted {
                    results.append(found)
                    if results.count >= limit { break }
                }
                if results.count >= limit { break }
            }
            return Array(results.prefix(limit))
        case let .share(server, path):
            return try await share(text, server: server, below: path, hidden: hidden)
        case let .sftp(session, path):
            return try await sftp(text, session: session, below: path, hidden: hidden)
        case let .webdav(session, path):
            return try await session.search(query: text, below: path, hidden: hidden, limit: limit)
        case let .archive(ref, inner):
            let items = try await Task.detached { try ref.items() }.value
            return archive(text, ref: ref, items: items, below: inner, hidden: hidden)
        case .photos, .selectedFiles:
            return []
        }
    }

    // The top level of On My iPhone or iCloud Drive and each folder added to it.
    @MainActor private static func placeFolders(_ place: Place) async -> [(FolderGrant, URL, String)] {
        var folders: [(FolderGrant, URL, String)] = []
        if let root = Places.shared.root(place) { folders.append((root, root.url, "")) }
        guard let rows = try? await Places.shared.entries(for: place) else { return folders }
        for row in rows where row.placeRole == .savedFolder || row.placeRole == .thisApp {
            if case let .folder(grant, url)? = Places.shared.location(for: row, in: place) { folders.append((grant, url, row.name)) }
        }
        return folders
    }

    static func note(_ folders: [String]) -> String {
        folders.isEmpty ? "In this folder" : "In " + folders.joined(separator: " / ")
    }

    // Searches inside a single local text file (<= 2 MB, skipping binary files) and returns the first matching 1-based line and snippet.
    static func grepFile(_ url: URL, query: String) -> (line: Int, snippet: String)? {
        guard !query.isEmpty else { return nil }
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              info.isRegularFile == true,
              let size = info.fileSize, size > 0, size <= maxGrepBytes else { return nil }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), !data.isEmpty else { return nil }
        let text: String
        if data.starts(with: [0xFF, 0xFE]) {
            guard let s = String(data: data.dropFirst(2), encoding: .utf16LittleEndian) else { return nil }
            text = s
        } else if data.starts(with: [0xFE, 0xFF]) {
            guard let s = String(data: data.dropFirst(2), encoding: .utf16BigEndian) else { return nil }
            text = s
        } else {
            let probeCount = min(data.count, 4096)
            if data.prefix(probeCount).contains(0) { return nil }
            if let s = String(data: data, encoding: .utf8) { text = s }
            else if let s = String(data: data, encoding: .isoLatin1) { text = s }
            else { return nil }
        }
        guard text.localizedCaseInsensitiveContains(query) else { return nil }
        var lineNumber = 1
        var lineStart = text.startIndex
        while lineStart <= text.endIndex {
            let lineEnd = text[lineStart...].firstIndex(of: "\n") ?? text.endIndex
            let slice = text[lineStart..<lineEnd]
            if let match = slice.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) {
                let raw = slice.trimmingCharacters(in: .whitespacesAndNewlines)
                let snippet: String
                if raw.count <= 80 {
                    snippet = raw
                } else {
                    let matchOffset = slice.distance(from: slice.startIndex, to: match.lowerBound)
                    let trimStart = max(0, matchOffset - 24)
                    let startIdx = slice.index(slice.startIndex, offsetBy: min(trimStart, slice.count))
                    let endIdx = slice.index(startIdx, offsetBy: min(76, slice.distance(from: startIdx, to: slice.endIndex)))
                    let core = slice[startIdx..<endIdx].trimmingCharacters(in: .whitespacesAndNewlines)
                    snippet = (trimStart > 0 ? "…" : "") + core + (endIdx < slice.endIndex ? "…" : "")
                }
                return (lineNumber, snippet)
            }
            if lineEnd == text.endIndex { break }
            lineStart = text.index(after: lineEnd)
            lineNumber += 1
        }
        return nil
    }

    // Files still in iCloud are found by name without being downloaded.
    private static func local(_ text: String, below folder: URL, grant: FolderGrant, hidden: Bool, label: String = "",
                              contentSearch: Bool = false) async throws -> [Found] {
        let stop = TransferMeter()
        let matches: [(Entry, URL)] = try await withTaskCancellationHandler {
            try await Task.detached {
                try withExtendedLifetime(grant) {
                    try scan(text, below: folder, hidden: hidden, label: label, contentSearch: contentSearch, stop: stop)
                }
            }.value
        } onCancel: { stop.cancel() }
        return matches.map { Found(entry: $0.0, home: .folder(grant, $0.1)) }
    }
    static func scan(_ text: String, below folder: URL, hidden: Bool, label: String = "",
                     contentSearch: Bool = false, stop: TransferMeter? = nil) throws -> [(Entry, URL)] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .ubiquitousItemDownloadingStatusKey]
        let resolvedRoot = folder.standardizedFileURL.resolvingSymlinksInPath()
        guard let walker = Files.fm.enumerator(at: resolvedRoot, includingPropertiesForKeys: keys, options: [.skipsPackageDescendants],
                                               errorHandler: { _, _ in true }) else { return [] }
        let top = resolvedRoot.pathComponents.count
        var results: [(Entry, URL)] = []
        var seen = Set<String>()
        for case let url as URL in walker {
            try stop?.check()
            let raw = url.lastPathComponent
            let stub = Directory.cloudStubName(raw)
            let info = try? url.resourceValues(forKeys: Set(keys))
            if info?.isSymbolicLink == true { continue }
            let isFolder = stub == nil && info?.isDirectory == true
            if !hidden && stub == nil && raw.hasPrefix(".") {
                if isFolder { walker.skipDescendants() }
                continue
            }
            let name = stub ?? raw
            let inCloud = stub != nil || info?.ubiquitousItemDownloadingStatus == .notDownloaded
            let nameMatched = name.localizedCaseInsensitiveContains(text)
            var grepHit: (line: Int, snippet: String)? = nil
            if !nameMatched {
                guard contentSearch, !isFolder, !inCloud else { continue }
                guard let hit = grepFile(url, query: text) else { continue }
                grepHit = hit
            }
            let parent = url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
            let canonicalID = parent.appendingPathComponent(name).path
            guard seen.insert(canonicalID).inserted else { continue }
            let folders = (label.isEmpty ? [] : [label]) + parent.pathComponents.dropFirst(top)
            let rowNote: String
            if let hit = grepHit {
                let prefix = folders.isEmpty ? "" : folders.joined(separator: "/") + " · "
                rowNote = "\(prefix)Line \(hit.line) · \(hit.snippet)"
            } else {
                rowNote = note(folders)
            }
            let entry = Entry(id: canonicalID, name: name, isFolder: isFolder,
                              bytes: isFolder ? nil : info?.fileSize.map { Int64($0) }, date: info?.contentModificationDate,
                              note: rowNote,
                              inCloud: inCloud)
            results.append((entry, parent))
            if results.count >= limit { break }
        }
        return results
    }

    // A share is walked folder by folder; very large shares stop after a few thousand folders.
    private static func share(_ text: String, server: Share, below path: String, hidden: Bool) async throws -> [Found] {
        var results: [Found] = []
        var pending: [(String, [String])] = [(path, [])]
        var visited = 0
        while visited < 3000, let next = pending.popLast() {
            let (folder, names) = next
            try Task.checkCancellation()
            visited += 1
            let children: [Entry]
            do {
                children = try await server.entries(folder)
            } catch {
                // Skip unreadable subfolders (such as $RECYCLE.BIN or System Volume Information) instead of aborting the whole search.
                if visited == 1 { throw error }
                continue
            }
            for child in children {
                if !hidden && child.name.hasPrefix(".") { continue }
                let inner = server.child(folder, child.name)
                if child.name.localizedCaseInsensitiveContains(text) {
                    let entry = Entry(id: (names + [child.name]).joined(separator: "/"), name: child.name, isFolder: child.isFolder,
                                      bytes: child.bytes, date: child.date, note: note(names))
                    results.append(Found(entry: entry, home: .share(server, folder)))
                    if results.count >= limit { return results }
                }
                if child.isFolder { pending.insert((inner, names + [child.name]), at: 0) }
            }
        }
        return results
    }

    private static func sftp(_ text: String, session: SFTPSession, below path: String, hidden: Bool) async throws -> [Found] {
        var results: [Found] = []
        var pending: [(String, [String])] = [(path, [])]
        var visited = 0
        while visited < 1500, let next = pending.popLast() {
            let (folder, names) = next
            try Task.checkCancellation()
            visited += 1
            let children: [Entry]
            do {
                children = try await session.entries(folder)
            } catch {
                if visited == 1 { throw error }
                continue
            }
            for child in children {
                if !hidden && child.name.hasPrefix(".") { continue }
                let inner = session.child(folder, child.name)
                if child.name.localizedCaseInsensitiveContains(text) {
                    let entry = Entry(id: (names + [child.name]).joined(separator: "/"), name: child.name, isFolder: child.isFolder,
                                      bytes: child.bytes, date: child.date, note: note(names))
                    results.append(Found(entry: entry, home: .sftp(session, folder)))
                    if results.count >= limit { return results }
                }
                if child.isFolder { pending.insert((inner, names + [child.name]), at: 0) }
            }
        }
        return results
    }

    static func archive(_ text: String, ref: ArchiveRef, items: [ArchiveItem], below inner: String, hidden: Bool) -> [Found] {
        let prefix = inner.isEmpty ? "" : inner + "/"
        var results: [Found] = []
        var folders = Set<String>()
        // Folders come from directory entries and from the paths of the files inside them.
        for item in items where item.path.hasPrefix(prefix) {
            let parts = item.path.dropFirst(prefix.count).split(separator: "/").map(String.init)
            for depth in 1..<max(parts.count, 1) { folders.insert(parts.prefix(depth).joined(separator: "/")) }
            if item.isFolder { folders.insert(parts.joined(separator: "/")); continue }
            guard let name = parts.last, name.localizedCaseInsensitiveContains(text), hidden || !parts.contains(where: { $0.hasPrefix(".") }) else { continue }
            let above = Array(parts.dropLast())
            let entry = Entry(id: item.rawPath, name: name, isFolder: false, bytes: item.size, date: item.date,
                              note: note(above))
            results.append(Found(entry: entry, home: .archive(ref, (prefix + above.joined(separator: "/")).trimmingCharacters(in: CharacterSet(charactersIn: "/")))))
        }
        for folder in folders.sorted() {
            let parts = folder.split(separator: "/").map(String.init)
            guard let name = parts.last, name.localizedCaseInsensitiveContains(text), hidden || !parts.contains(where: { $0.hasPrefix(".") }) else { continue }
            let above = Array(parts.dropLast())
            let entry = Entry(id: prefix + folder, name: name, isFolder: true, bytes: nil, date: nil, note: note(above))
            results.append(Found(entry: entry, home: .archive(ref, (prefix + above.joined(separator: "/")).trimmingCharacters(in: CharacterSet(charactersIn: "/")))))
        }
        return Array(results.prefix(limit))
    }
}
