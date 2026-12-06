import Foundation
import CryptoKit
import ZIPFoundation

enum Files {
    static let fm = FileManager.default
    static func read<T>(_ url: URL, _ body: (URL) throws -> T) throws -> T {
        var error: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { item in
            result = Result { try body(item) }
        }
        if let error { throw error }
        guard let result else { throw ExplorerError("Could not open the selected item.") }
        return try result.get()
    }
    static func write<T>(_ url: URL, _ body: (URL) throws -> T) throws -> T {
        var error: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &error) { item in
            result = Result { try body(item) }
        }
        if let error { throw error }
        guard let result else { throw ExplorerError("Could not write to this folder.") }
        return try result.get()
    }

    private static let workspaceLock = NSLock()
    private static var protectedWorkspaces: [String: Int] = [:]

    static func protectWorkspace(_ url: URL) {
        let key = url.standardizedFileURL.resolvingSymlinksInPath().path
        workspaceLock.lock()
        protectedWorkspaces[key, default: 0] += 1
        workspaceLock.unlock()
    }
    static func releaseWorkspace(_ url: URL) {
        let key = url.standardizedFileURL.resolvingSymlinksInPath().path
        workspaceLock.lock()
        if let count = protectedWorkspaces[key] {
            if count <= 1 { protectedWorkspaces.removeValue(forKey: key) }
            else { protectedWorkspaces[key] = count - 1 }
        }
        workspaceLock.unlock()
    }
    static func isProtectedWorkspace(_ url: URL) -> Bool {
        let key = url.standardizedFileURL.resolvingSymlinksInPath().path
        workspaceLock.lock()
        defer { workspaceLock.unlock() }
        return (protectedWorkspaces[key] ?? 0) > 0
    }

    static func workspace() throws -> URL {
        let url = fm.temporaryDirectory.appendingPathComponent("NX-" + UUID().uuidString)
        try fm.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
    // On the same volume files are cloned, which is instant and takes no extra space.
    // Across volumes, such as a USB drive, they are streamed in chunks so progress and Cancel work.
    static func copyTree(_ source: URL, to target: URL, clone: Bool = true, meter: TransferMeter? = nil) throws {
        try copyTreeNode(source, to: target, clone: clone, meter: meter, isRoot: true)
    }
    private static func copyTreeNode(_ source: URL, to target: URL, clone: Bool, meter: TransferMeter?, isRoot: Bool) throws {
        try meter?.check()
        let rawName = source.lastPathComponent
        if let realName = Directory.cloudStubName(rawName) {
            let realURL = source.deletingLastPathComponent().appendingPathComponent(realName)
            try? fm.startDownloadingUbiquitousItem(at: realURL)
            try read(realURL) { coordinated in
                try copyTreeNode(coordinated, to: target, clone: clone, meter: meter, isRoot: isRoot)
            }
            return
        }
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey, .ubiquitousItemDownloadingStatusKey]
        let info = try source.resourceValues(forKeys: keys)
        if info.isSymbolicLink == true {
            if isRoot { throw ExplorerError("Copying symbolic links is unsupported.") }
            return
        }
        if info.isDirectory == true {
            try fm.createDirectory(at: target, withIntermediateDirectories: false)
            let items = try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
            var seen = Set<String>()
            let realItems = items.filter { Directory.cloudStubName($0.lastPathComponent) == nil }
            let stubItems = items.filter { Directory.cloudStubName($0.lastPathComponent) != nil }
            for item in realItems + stubItems {
                let name = item.lastPathComponent
                if name.hasPrefix(".NX-") { continue }
                let logical = Directory.cloudStubName(name) ?? name
                guard seen.insert(logical.lowercased()).inserted else { continue }
                try copyTreeNode(item, to: target.appendingPathComponent(try safeName(logical)), clone: clone, meter: meter, isRoot: false)
            }
        } else if info.isRegularFile == true {
            if info.ubiquitousItemDownloadingStatus == .notDownloaded {
                try? fm.startDownloadingUbiquitousItem(at: source)
                try read(source) { coordinated in
                    if clone {
                        try fm.copyItem(at: coordinated, to: target)
                        let size = (try? coordinated.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? info.fileSize ?? 0
                        meter?.add(Int64(size))
                    } else {
                        try streamCopy(coordinated, to: target, meter: meter)
                    }
                }
            } else if clone {
                try fm.copyItem(at: source, to: target)
                meter?.add(Int64(info.fileSize ?? 0))
            } else {
                try streamCopy(source, to: target, meter: meter)
            }
        } else if isRoot {
            throw ExplorerError("Unsupported file type.")
        }
    }
    static func streamCopy(_ source: URL, to target: URL, meter: TransferMeter?) throws {
        guard fm.createFile(atPath: target.path, contents: nil) else { throw ExplorerError("Couldn’t create “\(target.lastPathComponent)”.") }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }
        while let chunk = try input.read(upToCount: 4 << 20), !chunk.isEmpty {
            try meter?.check()
            try output.write(contentsOf: chunk)
            meter?.add(Int64(chunk.count))
        }
        if let date = try? source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
            var values = URLResourceValues()
            values.contentModificationDate = date
            var copy = target
            try? copy.setResourceValues(values)
        }
    }
    static func sameVolume(_ a: URL, _ b: URL) -> Bool {
        guard let first = (try? a.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier,
              let second = (try? b.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier else { return false }
        return first.isEqual(second)
    }
    // The storage an item belongs to: a Files provider's storage, an iCloud container or an app's container.
    // A move renames only inside one of these; between them it copies (a clone on the same volume) and deletes,
    // so iCloud and other providers see a new item instead of a file that left them behind their back.
    static func storageArea(_ url: URL) -> String {
        let parts = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        for (index, part) in parts.enumerated() {
            if part == "File Provider Storage" { return parts[...index].joined(separator: "/") }
            if part == "Mobile Documents", index + 1 < parts.count { return parts[...(index + 1)].joined(separator: "/") }
        }
        for (index, part) in parts.enumerated() where (part == "Application" || part == "AppGroup") && index + 1 < parts.count {
            return parts[...(index + 1)].joined(separator: "/")
        }
        return ""
    }
    static func samePath(_ a: URL, _ b: URL) -> Bool {
        a.standardizedFileURL.resolvingSymlinksInPath().path == b.standardizedFileURL.resolvingSymlinksInPath().path
    }
    // A folder can't be copied or moved into itself or one of its subfolders.
    static func guardNotInside(_ source: URL, _ folder: URL) throws {
        if samePath(source, folder) || isInside(folder, source) {
            throw ExplorerError("A folder can’t be copied or moved into itself.")
        }
    }
    // True when item is somewhere inside folder.
    static func isInside(_ item: URL, _ folder: URL) -> Bool {
        let inner = item.standardizedFileURL.resolvingSymlinksInPath().path
        let outer = folder.standardizedFileURL.resolvingSymlinksInPath().path
        return inner.hasPrefix(outer.hasSuffix("/") ? outer : outer + "/")
    }
    // "photo.jpg" becomes "photo 2.jpg", then "photo 3.jpg", until the name is free.
    // A folder keeps its whole name, so "Pack.zip - extracted" becomes "Pack.zip - extracted 2".
    static func uniqueName(_ name: String, isFolder: Bool = false, taken: (String) -> Bool) -> String {
        guard taken(name) else { return name }
        var type = isFolder ? "" : (name as NSString).pathExtension
        if type.count > 12 || type.contains(where: { !$0.isLetter && !$0.isNumber }) { type = "" }
        let base = type.isEmpty ? name : String(name.dropLast(type.count + 1))
        var number = 2
        while true {
            let candidate = type.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(type)"
            if !taken(candidate) { return candidate }
            number += 1
        }
    }
    // Moves a finished item to its final name. An item it replaces is kept aside until the move succeeds.
    static func place(_ item: URL, at final: URL, replacing: Bool) throws {
        guard fm.fileExists(atPath: final.path) else { try fm.moveItem(at: item, to: final); return }
        guard replacing else { throw ExplorerError("“\(final.lastPathComponent)” already exists. Choose a different folder.") }
        let aside = final.deletingLastPathComponent().appendingPathComponent(".NX-old-" + UUID().uuidString)
        try fm.moveItem(at: final, to: aside)
        do { try fm.moveItem(at: item, to: final) } catch {
            try? fm.moveItem(at: aside, to: final)
            throw error
        }
        try? fm.removeItem(at: aside)
    }
    // Copies straight into a hidden folder inside the destination, then gives it its final name.
    static func copy(_ source: URL, into folder: URL, as name: String, replacing: Bool, meter: TransferMeter?) throws {
        var coordination: NSError?
        var failure: Error?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], writingItemAt: folder, options: [], error: &coordination) { from, destination in
            do {
                try guardNotInside(from, destination)
                let staging = destination.appendingPathComponent(".NX-" + UUID().uuidString)
                try fm.createDirectory(at: staging, withIntermediateDirectories: false)
                defer { try? fm.removeItem(at: staging) }
                let item = staging.appendingPathComponent(try safeName(name))
                try copyTree(from, to: item, clone: sameVolume(from, destination), meter: meter)
                try place(item, at: destination.appendingPathComponent(try safeName(name)), replacing: replacing)
            } catch { failure = error }
        }
        if let coordination { throw coordination }
        if let failure { throw failure }
    }
    // A move on the same volume only renames, so it is instant.
    static func move(_ source: URL, into folder: URL, as name: String, replacing: Bool) throws {
        try guardNotInside(source, folder)
        let target = folder.appendingPathComponent(try safeName(name))
        let coordinator = NSFileCoordinator()
        var coordination: NSError?
        var failure: Error?
        coordinator.coordinate(writingItemAt: source, options: .forMoving, writingItemAt: target, options: .forReplacing, error: &coordination) { from, to in
            do {
                try place(from, at: to, replacing: replacing)
                coordinator.item(at: from, didMoveTo: to)
            } catch { failure = error }
        }
        if let coordination { throw coordination }
        if let failure { throw failure }
    }
    static func remove(_ url: URL) throws {
        var coordination: NSError?
        var failure: Error?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forDeleting, error: &coordination) { item in
            do { try fm.removeItem(at: item) } catch { failure = error }
        }
        if let coordination { throw coordination }
        if let failure { throw failure }
    }
    // Gives a finished item in a staging folder its final name in the destination.
    static func publish(_ item: URL, into folder: URL, as name: String, replacing: Bool) throws {
        try write(folder) { destination in
            try place(item, at: destination.appendingPathComponent(try safeName(name)), replacing: replacing)
        }
    }
    // Creates a hidden staging folder inside a destination, so new items never need a temporary copy.
    static func staging(in folder: URL) throws -> URL {
        try write(folder) { destination in
            let staging = destination.appendingPathComponent(".NX-" + UUID().uuidString)
            try fm.createDirectory(at: staging, withIntermediateDirectories: false)
            return staging
        }
    }
    struct Measure: Equatable {
        var files = 0
        var folders = 0
        var bytes: Int64 = 0
    }
    // Adds up a folder's files, subfolders and size without downloading iCloud items.
    static func measure(_ folder: URL, meter: TransferMeter? = nil) throws -> Measure {
        var result = Measure()
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let walker = fm.enumerator(at: folder, includingPropertiesForKeys: keys, options: [], errorHandler: { _, _ in true }) else { return result }
        for case let url as URL in walker {
            try meter?.check()
            guard let info = try? url.resourceValues(forKeys: Set(keys)), info.isSymbolicLink != true else { continue }
            if info.isDirectory == true {
                result.folders += 1
            } else {
                result.files += 1
                result.bytes += Int64(info.fileSize ?? 0)
            }
        }
        return result
    }
    static func publish(_ source: URL, into folder: URL) throws {
        try write(folder) { destination in
            let final = destination.appendingPathComponent(try safeName(source.lastPathComponent))
            guard !fm.fileExists(atPath: final.path) else { throw ExplorerError("“\(final.lastPathComponent)” already exists. Choose a different folder.") }
            let staging = destination.appendingPathComponent(".NX-" + UUID().uuidString)
            defer { try? fm.removeItem(at: staging) }
            try copyTree(source, to: staging)
            try fm.moveItem(at: staging, to: final)
        }
    }
    @discardableResult
    static func zip(_ item: URL) throws -> URL {
        try zip([item], named: item.lastPathComponent + ".zip", in: item.deletingLastPathComponent())
    }
    // One ZIP from one or more items in the same folder, written next to them.
    @discardableResult
    static func zip(_ items: [URL], named requested: String, in folder: URL) throws -> URL {
        guard !items.isEmpty else { throw ExplorerError("Select the items to put in the ZIP.") }
        var name = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { name = "Archive" }
        if (name as NSString).pathExtension.lowercased() != "zip" { name += ".zip" }
        name = try safeName(name)
        let scratch = try Files.staging(in: folder)
        defer { try? fm.removeItem(at: scratch) }
        let output = scratch.appendingPathComponent(name)
        let archive = try Archive(url: output, accessMode: .create)
        let childKeys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .ubiquitousItemDownloadingStatusKey]
        for item in items {
            // Trigger iCloud download and read through the coordinated URL.
            try? fm.startDownloadingUbiquitousItem(at: item)
            try read(item) { coordinated in
                let base = coordinated.deletingLastPathComponent()
                let info = try coordinated.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard info.isSymbolicLink != true else { return }
                try archive.addEntry(with: coordinated.lastPathComponent, relativeTo: base, compressionMethod: .deflate)
                guard info.isDirectory == true,
                      let walker = fm.enumerator(at: coordinated, includingPropertiesForKeys: childKeys) else { return }
                let root = coordinated.standardizedFileURL.resolvingSymlinksInPath().path
                var seen = Set<String>()
                for case let child as URL in walker {
                    let raw = child.lastPathComponent
                    if raw.hasPrefix(".NX-") { continue }
                    let target: URL
                    if let realName = Directory.cloudStubName(raw) {
                        target = child.deletingLastPathComponent().appendingPathComponent(realName)
                        try? fm.startDownloadingUbiquitousItem(at: target)
                        try read(target) { _ in }
                    } else {
                        target = child
                    }
                    let childInfo = try? target.resourceValues(forKeys: Set(childKeys))
                    if childInfo?.isSymbolicLink == true { continue }
                    if childInfo?.ubiquitousItemDownloadingStatus == .notDownloaded {
                        try? fm.startDownloadingUbiquitousItem(at: target)
                        try read(target) { _ in }
                    }
                    let full = target.standardizedFileURL.resolvingSymlinksInPath().path
                    guard full.hasPrefix(root + "/"), seen.insert(full.lowercased()).inserted else { continue }
                    let relative = coordinated.lastPathComponent + "/" + full.dropFirst(root.count + 1)
                    try archive.addEntry(with: relative, relativeTo: base, compressionMethod: .deflate)
                }
            }
        }
        let final = uniqueName(name) { fm.fileExists(atPath: folder.appendingPathComponent($0).path) }
        try publish(output, into: folder, as: final, replacing: false)
        return folder.appendingPathComponent(final)
    }
    static func digest(_ url: URL) throws -> SHA256.Digest {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize()
    }
}

struct ScanRoot {
    let label: String
    let grant: FolderGrant
    let url: URL

    init(label: String = "", grant: FolderGrant? = nil, url: URL) {
        self.label = label
        self.grant = grant ?? FolderGrant(url)
        self.url = url
    }
}

struct ScanReport {
    struct RankedFile: Equatable, Identifiable {
        let path: String
        let bytes: Int64
        let date: Date?
        var id: String { path }
    }

    struct ItemLocation: Equatable {
        let rootIndex: Int
        let relativePath: String
    }

    struct BatchDeleteOutcome: Equatable {
        var deletedFiles = 0
        var deletedFolders = 0
        var failures: [String] = []
    }

    static let largestLimit = 25
    var groups: [[String]] = []
    var groupSizes: [Int64] = []
    var largestFiles: [RankedFile] = []
    var emptyFolders: [String] = []
    var fileSizes: [String: Int64] = [:]
    var locations: [String: ItemLocation] = [:]
    var skipped = 0
    var notDownloaded = 0
    var reclaimable: Int64 = 0

    static func scan(_ root: URL) throws -> ScanReport {
        try scan([ScanRoot(url: root)])
    }

    static func scan(_ roots: [ScanRoot]) throws -> ScanReport {
        let grants = roots.map(\.grant)
        return try withExtendedLifetime(grants) {
            var report = ScanReport()
            var sizes: [Int64: [(display: String, url: URL)]] = [:]
            var allFiles: [RankedFile] = []
            var visitedFiles = Set<String>()
            var visitedDirs = Set<String>()

            func makeDisplayPath(label: String, relative: String, rootIndex: Int) -> String {
                let base = label.isEmpty ? relative : (relative.isEmpty ? label : label + "/" + relative)
                if report.locations[base] == nil {
                    report.locations[base] = ItemLocation(rootIndex: rootIndex, relativePath: relative)
                    return base
                }
                var n = 2
                while true {
                    let disambiguated = label.isEmpty ? "\(relative) (\(n))" : "\(label) (\(n))/\(relative)"
                    if report.locations[disambiguated] == nil {
                        report.locations[disambiguated] = ItemLocation(rootIndex: rootIndex, relativePath: relative)
                        return disambiguated
                    }
                    n += 1
                }
            }

            for (rootIndex, scanRoot) in roots.enumerated() {
                try Task.checkCancellation()
                try Files.read(scanRoot.url) { coordinatedRoot in
                    let baseRoot = coordinatedRoot.standardizedFileURL.resolvingSymlinksInPath()
                    let baseCount = baseRoot.pathComponents.count
                    func relative(_ url: URL) -> String {
                        url.standardizedFileURL.resolvingSymlinksInPath().pathComponents.dropFirst(baseCount).joined(separator: "/")
                    }
                    func collect(_ directory: URL) throws {
                        try Task.checkCancellation()
                        let canonicalDir = directory.standardizedFileURL.resolvingSymlinksInPath().path
                        guard visitedDirs.insert(canonicalDir).inserted else { return }
                        let contents = try Files.fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(Directory.keys))
                        if contents.isEmpty && canonicalDir != baseRoot.path {
                            let rel = relative(directory)
                            let display = makeDisplayPath(label: scanRoot.label, relative: rel, rootIndex: rootIndex)
                            report.emptyFolders.append(display)
                        }
                        for url in contents {
                            try Task.checkCancellation()
                            let rawName = url.lastPathComponent
                            if rawName.hasPrefix(".NX-") || Files.samePath(url, Incoming.inbox) { continue }
                            if Directory.cloudStubName(rawName) != nil {
                                report.notDownloaded += 1
                                continue
                            }
                            do {
                                let info = try url.resourceValues(forKeys: Directory.keys)
                                if info.isSymbolicLink == true { continue }
                                if info.isDirectory == true {
                                    try collect(url)
                                } else if info.ubiquitousItemDownloadingStatus == .notDownloaded {
                                    report.notDownloaded += 1
                                } else if info.isRegularFile == true, let size = info.fileSize, size > 0 {
                                    let canonicalFile = url.standardizedFileURL.resolvingSymlinksInPath().path
                                    guard visitedFiles.insert(canonicalFile).inserted else { continue }
                                    let byteCount = Int64(size)
                                    let rel = relative(url)
                                    let display = makeDisplayPath(label: scanRoot.label, relative: rel, rootIndex: rootIndex)
                                    report.fileSizes[display] = byteCount
                                    sizes[byteCount, default: []].append((display, url))
                                    allFiles.append(RankedFile(path: display, bytes: byteCount, date: info.contentModificationDate))
                                }
                            } catch is CancellationError {
                                throw CancellationError()
                            } catch { report.skipped += 1 }
                        }
                    }
                    try collect(baseRoot)
                }
            }

            report.largestFiles = Array(allFiles.sorted {
                if $0.bytes != $1.bytes { return $0.bytes > $1.bytes }
                return $0.path.localizedStandardCompare($1.path) == .orderedAscending
            }.prefix(largestLimit))

            var pairedGroups: [([String], Int64)] = []
            for (size, candidates) in sizes where candidates.count > 1 {
                try Task.checkCancellation()
                var hashes: [Data: [String]] = [:]
                for candidate in candidates {
                    try Task.checkCancellation()
                    do {
                        let hash = try Files.read(candidate.url) { try Files.digest($0) }
                        hashes[Data(hash), default: []].append(candidate.display)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch { report.skipped += 1 }
                }
                for matches in hashes.values where matches.count > 1 {
                    pairedGroups.append((matches.sorted(), size))
                    report.reclaimable += size * Int64(matches.count - 1)
                }
            }
            pairedGroups.sort { $0.0[0] < $1.0[0] }
            report.groups = pairedGroups.map(\.0)
            report.groupSizes = pairedGroups.map(\.1)
            report.emptyFolders.sort()
            return report
        }
    }

    static func looksLikeDuplicateCopyName(_ path: String) -> Bool {
        let file = (path as NSString).lastPathComponent
        let ext = (file as NSString).pathExtension
        let stem = (ext.isEmpty ? file : String(file.dropLast(ext.count + 1))).trimmingCharacters(in: .whitespaces)
        let lower = stem.lowercased()
        if lower.hasPrefix("copy of ") || lower.hasSuffix(" copy") || lower.hasSuffix("-copy") || lower.hasSuffix("_copy") {
            return true
        }
        if lower.range(of: #"(?:\scopy|\s-\scopy)\s*\d*$"#, options: .regularExpression) != nil {
            return true
        }
        if stem.range(of: #"\s*\(\d+\)$"#, options: .regularExpression) != nil {
            return true
        }
        if stem.range(of: #"\s(?:[2-9]\d*|1\d+)$"#, options: .regularExpression) != nil {
            return true
        }
        return false
    }

    static func preferredKeep(in group: [String]) -> String? {
        group.min { a, b in
            let copyA = looksLikeDuplicateCopyName(a), copyB = looksLikeDuplicateCopyName(b)
            if copyA != copyB { return !copyA }
            let depthA = a.split(separator: "/").count, depthB = b.split(separator: "/").count
            if depthA != depthB { return depthA < depthB }
            let nameA = (a as NSString).lastPathComponent.count, nameB = (b as NSString).lastPathComponent.count
            if nameA != nameB { return nameA < nameB }
            return a.localizedStandardCompare(b) == .orderedAscending
        }
    }

    // Selects all extra copies in each duplicate group while leaving one preferred copy unselected.
    func recommendedExtraCopies() -> Set<String> {
        var extra = Set<String>()
        for group in groups where group.count > 1 {
            guard let keep = Self.preferredKeep(in: group) else { continue }
            for path in group where path != keep { extra.insert(path) }
        }
        return extra
    }

    func selectedBytes(for selectedFiles: Set<String>) -> Int64 {
        selectedFiles.reduce(0) { $0 + (fileSizes[$1] ?? 0) }
    }

    func fullySelectedGroupCount(for selectedFiles: Set<String>) -> Int {
        groups.filter { !$0.isEmpty && $0.allSatisfy { selectedFiles.contains($0) } }.count
    }

    func resolve(_ displayPath: String, in roots: [ScanRoot]) throws -> (grant: FolderGrant, root: URL, target: URL) {
        if let loc = locations[displayPath], roots.indices.contains(loc.rootIndex) {
            let scanRoot = roots[loc.rootIndex]
            let target = try Self.resolve(loc.relativePath, in: scanRoot.url)
            return (scanRoot.grant, scanRoot.url, target)
        }
        if roots.count == 1, roots[0].label.isEmpty {
            let target = try Self.resolve(displayPath, in: roots[0].url)
            return (roots[0].grant, roots[0].url, target)
        }
        throw ExplorerError("“\(displayPath)” is no longer in the scan results.")
    }

    func deleteSelection(files: Set<String>, emptyFolders: Set<String>, in roots: [ScanRoot]) -> BatchDeleteOutcome {
        var outcome = BatchDeleteOutcome()
        let grants = roots.map(\.grant)
        withExtendedLifetime(grants) {
            for path in files.sorted() {
                do {
                    let resolved = try resolve(path, in: roots)
                    let info = try resolved.target.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    guard info.isSymbolicLink != true, info.isRegularFile == true else {
                        throw ExplorerError("Only regular files can be deleted here.")
                    }
                    try Files.remove(resolved.target)
                    outcome.deletedFiles += 1
                } catch {
                    outcome.failures.append("\(path): \(error.localizedDescription)")
                }
            }
            // Deeper empty folders go first so newly emptied parent folders also succeed when selected.
            let orderedFolders = emptyFolders.sorted {
                let da = $0.split(separator: "/").count, db = $1.split(separator: "/").count
                return da != db ? da > db : $0 > $1
            }
            for folder in orderedFolders {
                do {
                    let resolved = try resolve(folder, in: roots)
                    try Self.removeEmptyDirectory(resolved.target)
                    outcome.deletedFolders += 1
                } catch {
                    outcome.failures.append("\(folder): \(error.localizedDescription)")
                }
            }
        }
        return outcome
    }

    static func resolve(_ relativePath: String, in root: URL) throws -> URL {
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty else { throw ExplorerError("Invalid item path.") }
        var current = root.standardizedFileURL
        for part in parts {
            current = current.appendingPathComponent(try safeName(part))
            let info = try current.resourceValues(forKeys: [.isSymbolicLinkKey])
            guard info.isSymbolicLink != true else { throw ExplorerError("Symbolic links cannot be modified here.") }
        }
        guard PaneSpot.path(from: root, to: current) == parts else {
            throw ExplorerError("Item is outside the scanned folder.")
        }
        return current
    }

    static func deleteFile(_ relativePath: String, in root: URL) throws {
        let target = try resolve(relativePath, in: root)
        let info = try target.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard info.isSymbolicLink != true, info.isRegularFile == true else {
            throw ExplorerError("Only regular files can be deleted here.")
        }
        try Files.remove(target)
    }

    static func deleteEmptyFolder(_ relativePath: String, in root: URL) throws {
        let target = try resolve(relativePath, in: root)
        try removeEmptyDirectory(target)
    }

    private static func removeEmptyDirectory(_ target: URL) throws {
        try Files.write(target.deletingLastPathComponent()) { _ in
            let info = try target.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard info.isSymbolicLink != true, info.isDirectory == true else {
                throw ExplorerError("Only empty folders can be removed here.")
            }
            let contents = try Files.fm.contentsOfDirectory(at: target, includingPropertiesForKeys: nil)
            guard contents.isEmpty else {
                throw ExplorerError("“\(target.lastPathComponent)” is no longer empty.")
            }
            try Files.fm.removeItem(at: target)
        }
    }
}
