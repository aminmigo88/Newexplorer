import Foundation
import CryptoKit
import Security

struct Shelf {
    let id = UUID()
    let from: Location
    let items: [Entry]
    var move = false
    // The folders of items picked from a search inside subfolders.
    var homes: [String: Location] = [:]

    // The items a failed, cancelled or stopped paste didn't finish; nil when none are left.
    func remaining(after finished: Int) -> Shelf? {
        guard finished > 0 else { return self }
        let rest = Array(items.dropFirst(finished))
        guard !rest.isEmpty else { return nil }
        let ids = Set(rest.map(\.id))
        return Shelf(from: from, items: rest, move: move, homes: homes.filter { ids.contains($0.key) })
    }
}

enum ConflictChoice { case replace, keepBoth, skip, stop }

// Thrown when the person chooses Stop in the name conflict question.
struct TransferStopped: Error {}

// Shared with a running transfer: bytes finished so far and the Cancel flag.
final class TransferMeter: @unchecked Sendable {
    private let lock = NSLock()
    private let parent: TransferMeter?
    private var done: Int64 = 0
    private var movedBytes: Int64 = 0
    private var stopped = false
    init(parent: TransferMeter? = nil) { self.parent = parent }
    func add(_ bytes: Int64, transferred: Bool = true) {
        lock.lock()
        done += bytes
        if transferred { movedBytes += bytes }
        lock.unlock()
    }
    var bytes: Int64 { lock.lock(); defer { lock.unlock() }; return done }
    var transferredBytes: Int64 { lock.lock(); defer { lock.unlock() }; return movedBytes }
    func cancel() { lock.lock(); stopped = true; lock.unlock() }
    var isCancelled: Bool {
        lock.lock()
        let local = stopped
        lock.unlock()
        return local || (parent?.isCancelled == true)
    }
    func check() throws { if isCancelled { throw CancellationError() } }
    // Forwards Cancel without double-counting staging bytes when the upload step reports its own progress.
    func cancellationOnly() -> TransferMeter { TransferMeter(parent: self) }
}

// Turns the running total a transfer callback reports into the bytes added since the last call.
final class ByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var last: Int64 = 0
    func delta(to total: Int64) -> Int64 {
        lock.lock(); defer { lock.unlock() }
        let delta = max(total - last, 0)
        last = max(total, last)
        return delta
    }
}

struct TransferHooks {
    var meter = TransferMeter()
    // Asked when the name already exists. Without it the copy fails, as a single Paste did before.
    var resolve: (@MainActor (String) async -> ConflictChoice)?
}

enum Transfer {
    // Copies one item and fails if its name already exists in the destination.
    static func copy(_ entry: Entry, from origin: Location, to destination: Location) async throws {
        try await run(entry, from: origin, to: destination, move: false, hooks: TransferHooks())
    }

    // Copies or moves one item. Returns false when it was skipped.
    @discardableResult
    static func run(_ entry: Entry, from origin: Location, to destination: Location, move: Bool, hooks: TransferHooks) async throws -> Bool {
        if move, !canMove(from: origin) {
            throw ExplorerError("Items in Photos, archives and picked files can only be copied.")
        }
        if move, case .place = origin, (entry.placeRole ?? .rootItem) != .rootItem {
            throw ExplorerError("App folders can only be copied, not moved.")
        }
        try hooks.meter.check()
        switch destination {
        case .selectedFiles: throw ExplorerError("Choose a destination folder before pasting.")
        case .archive: throw ExplorerError("Archives are read-only. Paste into a folder instead.")
        case let .folder(grant, folder):
            return try await toDisk(entry, from: origin, folder: folder, keep: grant, move: move, hooks: hooks)
        case let .place(place):
            guard let root = await Places.shared.root(place) else { throw ExplorerError("Open the top of \(place.title) before pasting there.") }
            return try await toDisk(entry, from: origin, folder: root.url, keep: root, move: move, hooks: hooks)
        case let .share(server, path):
            return try await toShare(entry, from: origin, server: server, path: path, move: move, hooks: hooks)
        case let .sftp(session, path):
            return try await toSFTP(entry, from: origin, session: session, path: path, move: move, hooks: hooks)
        case let .webdav(session, path):
            return try await toWebDAV(entry, from: origin, session: session, path: path, move: move, hooks: hooks)
        case let .photos(folder):
            try await toPhotos(entry, from: origin, folder: folder, move: move, hooks: hooks)
            return true
        }
    }

    static func canMove(from origin: Location) -> Bool {
        switch origin {
        case .folder, .place, .share, .sftp, .webdav: return true
        case .photos, .archive, .selectedFiles: return false
        }
    }

    // Stages the item in a temporary folder; used where the destination needs a local file first.
    static func prepare(_ entry: Entry, from origin: Location, in temporary: URL, meter: TransferMeter? = nil) async throws -> URL {
        try await produce(entry, from: origin, into: temporary, as: try await finalName(entry, from: origin), meter: meter ?? TransferMeter())
    }

    // A local file for sharing: the file itself when it is on disk, otherwise a temporary copy.
    static func localFile(_ entry: Entry, from origin: Location) async throws -> (url: URL, temporary: URL?) {
        if let source = diskSource(entry, origin) {
            if entry.inCloud { try await download(source, keep: origin) }
            return (source, nil)
        }
        let temporary = try Files.workspace()
        do { return (try await prepare(entry, from: origin, in: temporary), temporary) }
        catch { try? Files.fm.removeItem(at: temporary); throw error }
    }

    // Bytes a transfer will move, when every item's size is known.
    static func plannedBytes(_ items: [Entry], from origin: Location, meter: TransferMeter? = nil) async -> Int64? {
        var total: Int64 = 0
        for item in items {
            if meter?.isCancelled == true { return nil }
            if !item.isFolder {
                guard let bytes = item.bytes else { return nil }
                total += bytes
                continue
            }
            switch origin {
            case .folder, .place:
                guard let url = origin.fileURL(for: item),
                      let size = try? await Task.detached(operation: { try withExtendedLifetime(origin) { try Files.measure(url, meter: meter) } }).value
                else { return nil }
                total += size.bytes
            case let .archive(ref, _):
                guard let items = try? await Task.detached(operation: { try ref.items() }).value else { return nil }
                total += items.filter { !$0.isFolder && $0.path.hasPrefix(item.id + "/") }.reduce(0) { $0 + $1.size }
            default:
                return nil
            }
        }
        return total
    }

    // MARK: Destinations

    private static func toDisk(_ entry: Entry, from origin: Location, folder: URL, keep: AnyObject, move: Bool, hooks: TransferHooks) async throws -> Bool {
        defer { withExtendedLifetime(keep) {} }
        let wanted = try await finalName(entry, from: origin)
        let source = diskSource(entry, origin)
        if let source {
            try Files.guardNotInside(source, folder)
            // Moving an item into the folder it is already in changes nothing.
            if move, Files.samePath(source.deletingLastPathComponent(), folder) { return false }
        }
        var name = wanted
        var replacing = false
        if Files.fm.fileExists(atPath: folder.appendingPathComponent(wanted).path) {
            switch try await ask(hooks, wanted) {
            case .replace: replacing = true
            case .keepBoth: name = Files.uniqueName(wanted, isFolder: entry.isFolder) { Files.fm.fileExists(atPath: folder.appendingPathComponent($0).path) }
            case .skip: return false
            case .stop: throw TransferStopped()
            }
        }
        if replacing, let source {
            let target = folder.appendingPathComponent(name)
            // Replacing an item with itself changes nothing; replacing a folder that holds the item would lose it.
            if Files.samePath(source, target) { return false }
            if Files.isInside(source, target) { throw ExplorerError("“\(name)” can’t be replaced by an item that is inside it.") }
        }
        let meter = hooks.meter
        if let source {
            let inCloud = entry.inCloud
            let fast = move && Files.sameVolume(source, folder) && Files.storageArea(source) == Files.storageArea(folder)
            let size = entry.bytes ?? 0
            try await Task.detached {
                try withExtendedLifetime(origin) {
                    if inCloud { try? Files.fm.startDownloadingUbiquitousItem(at: source) }
                    if fast {
                        try Files.move(source, into: folder, as: name, replacing: replacing)
                        meter.add(size, transferred: false)
                    } else {
                        try Files.copy(source, into: folder, as: name, replacing: replacing, meter: meter)
                        if move { try Files.remove(source) }
                    }
                }
            }.value
            return true
        }
        // Photos, archive and share items are written straight into a hidden folder in the destination.
        let staging = try Files.staging(in: folder)
        defer { try? Files.fm.removeItem(at: staging) }
        let produced = try await produce(entry, from: origin, into: staging, as: name, meter: meter)
        try await Task.detached { try Files.publish(produced, into: folder, as: name, replacing: replacing) }.value
        if move { try await removeSource(entry, origin) }
        return true
    }

    private static func toShare(_ entry: Entry, from origin: Location, server: Share, path: String, move: Bool, hooks: TransferHooks) async throws -> Bool {
        let rawName = try await finalName(entry, from: origin)
        let shouldConvertHEIC: Bool
        let targetRawName: String
        if case .photos = origin, !entry.isFolder, MediaExportSettings.shouldConvertHEICToJPEG(),
           let converted = PhotosAccess.jpegConvertedName(rawName) {
            shouldConvertHEIC = true
            targetRawName = converted
        } else {
            shouldConvertHEIC = false
            targetRawName = rawName
        }
        let wanted = try windowsName(targetRawName)
        // The item's path when it is on this same computer and shared folder, even through the other pane's connection.
        var item: String?
        if case let .share(source, sourcePath) = origin, await Share.samePlace(source, server) {
            let here = server.child(sourcePath, try safeName(entry.name))
            if move {
                // Moving an item into the folder it is already in changes nothing.
                if Share.samePath(sourcePath, path) { return false }
                if Share.samePath(path, here) || Share.isInside(path, here) {
                    throw ExplorerError("A folder can’t be moved into itself.")
                }
            }
            item = here
        }
        let existing = try await server.entries(path).map(\.name)
        func taken(_ name: String) -> Bool { existing.contains { $0.caseInsensitiveCompare(name) == .orderedSame } }
        var name = wanted
        var replacing = false
        if taken(wanted) {
            switch try await ask(hooks, wanted) {
            case .replace: replacing = true
            case .keepBoth: name = Files.uniqueName(wanted, isFolder: entry.isFolder, taken: taken)
            case .skip: return false
            case .stop: throw TransferStopped()
            }
        }
        let final = server.child(path, name)
        if replacing, let item {
            // Replacing an item with itself changes nothing; replacing a folder that holds the item would lose it.
            if Share.samePath(item, final) { return false }
            if Share.isInside(item, final) { throw ExplorerError("“\(name)” can’t be replaced by an item that is inside it.") }
        }
        // On the same share a move is a rename on the computer: no download and upload.
        let remote = SMBDirectory(server: server, path: path)
        let folder = ShareFolder(server, path)
        if move, let item {
            try await ShareRecovery.shared.perform(in: folder, remote: remote, name: name, upload: false,
                                                   replacing: replacing, prepare: { _ in try hooks.meter.check() }) { _ in
                try await server.backend.moveItem(atPath: item, toPath: final)
            }
            hooks.meter.add(entry.bytes ?? 0, transferred: false)
            return true
        }
        // Files on disk upload directly; other items get a temporary local copy first.
        let temporary = try Files.workspace()
        defer { try? Files.fm.removeItem(at: temporary) }
        let local: URL
        if let source = diskSource(entry, origin) {
            if entry.inCloud { try await download(source, keep: origin) }
            local = source
        } else if shouldConvertHEIC {
            let exported = try await produce(entry, from: origin, into: temporary, as: rawName, meter: hooks.meter.cancellationOnly())
            let jpegURL = temporary.appendingPathComponent(name)
            try await Task.detached(priority: .userInitiated) {
                try PhotosAccess.convertHEICToJPEG(exported, to: jpegURL)
            }.value
            try? Files.fm.removeItem(at: exported)
            local = jpegURL
        } else {
            local = try await produce(entry, from: origin, into: temporary, as: name, meter: hooks.meter.cancellationOnly())
        }
        // Open a dedicated SMB transfer connection when available so browsing the share stays responsive during bulk uploads.
        let (txBackend, ownedSession) = (try? await server.backend.openTransferSession()) ?? (server.backend, false)
        defer { if ownedSession { Task { try? await txBackend.disconnect() } } }
        try await ShareRecovery.shared.perform(in: folder, remote: remote, name: name, upload: true, replacing: replacing) { stage in
            try await withExtendedLifetimeAsync(origin) {
                try await upload(local, server: server, path: server.child(path, stage), meter: hooks.meter, backend: txBackend)
            }
            try hooks.meter.check()
        } publish: { stage in
            try await remote.rename(stage, to: name)
        }
        if move { try await removeSource(entry, origin) }
        return true
    }

    private static func toSFTP(_ entry: Entry, from origin: Location, session: SFTPSession, path: String, move: Bool, hooks: TransferHooks) async throws -> Bool {
        let wanted = try safeName(try await finalName(entry, from: origin))
        var sameServerItem: String?
        if case let .sftp(sourceSession, sourcePath) = origin,
           (sourceSession === session || (sourceSession.host.caseInsensitiveCompare(session.host) == .orderedSame
                                          && sourceSession.port == session.port && sourceSession.user == session.user)) {
            let here = session.child(sourcePath, try safeName(entry.name))
            if move {
                if SFTPSession.samePath(sourcePath, path) { return false }
                if SFTPSession.samePath(path, here) || SFTPSession.isInside(path, here) {
                    throw ExplorerError("A folder can’t be moved into itself.")
                }
            }
            sameServerItem = here
        }
        let existing = try await session.entries(path).map(\.name)
        func taken(_ candidate: String) -> Bool { existing.contains(candidate) }
        var name = wanted
        var replacing = false
        if taken(wanted) {
            switch try await ask(hooks, wanted) {
            case .replace: replacing = true
            case .keepBoth: name = Files.uniqueName(wanted, isFolder: entry.isFolder, taken: taken)
            case .skip: return false
            case .stop: throw TransferStopped()
            }
        }
        let finalPath = session.child(path, name)
        if replacing, let sameServerItem {
            if SFTPSession.samePath(sameServerItem, finalPath) { return false }
            if SFTPSession.isInside(sameServerItem, finalPath) {
                throw ExplorerError("“\(name)” can’t be replaced by an item that is inside it.")
            }
        }
        if move, let sameServerItem {
            try hooks.meter.check()
            if replacing {
                let backup = session.child(path, ".NX-bak-" + UUID().uuidString)
                try await session.rename(at: finalPath, to: backup)
                do {
                    try await session.rename(at: sameServerItem, to: finalPath)
                    try? await session.removeRecursive(atPath: backup, isFolder: entry.isFolder)
                } catch {
                    try? await session.rename(at: backup, to: finalPath)
                    throw error
                }
            } else {
                try await session.rename(at: sameServerItem, to: finalPath)
            }
            hooks.meter.add(entry.bytes ?? 0, transferred: false)
            return true
        }
        let temporary = try Files.workspace()
        defer { try? Files.fm.removeItem(at: temporary) }
        let local: URL
        if let source = diskSource(entry, origin) {
            if entry.inCloud { try await download(source, keep: origin) }
            local = source
        } else {
            local = try await produce(entry, from: origin, into: temporary, as: name, meter: hooks.meter.cancellationOnly())
        }
        try await withExtendedLifetimeAsync(origin) {
            try await uploadSFTP(local, session: session, path: finalPath, replacing: replacing, meter: hooks.meter)
        }
        if move { try await removeSource(entry, origin) }
        return true
    }

    private static func toWebDAV(_ entry: Entry, from origin: Location, session: WebDAVSession, path: String, move: Bool, hooks: TransferHooks) async throws -> Bool {
        let wanted = try safeName(try await finalName(entry, from: origin))
        var sameServerItem: String?
        if case let .webdav(sourceSession, sourcePath) = origin, sourceSession.sameServer(as: session) {
            let here = session.child(sourcePath, try safeName(entry.name))
            if move {
                if WebDAVSession.samePath(sourcePath, path) { return false }
                if WebDAVSession.samePath(path, here) || WebDAVSession.isInside(path, here) {
                    throw ExplorerError("A folder can’t be moved into itself.")
                }
            }
            sameServerItem = here
        }
        let existing = try await session.entries(path).map(\.name)
        func taken(_ candidate: String) -> Bool { existing.contains(candidate) }
        var name = wanted
        var replacing = false
        if taken(wanted) {
            switch try await ask(hooks, wanted) {
            case .replace: replacing = true
            case .keepBoth: name = Files.uniqueName(wanted, isFolder: entry.isFolder, taken: taken)
            case .skip: return false
            case .stop: throw TransferStopped()
            }
        }
        let finalPath = session.child(path, name)
        if replacing, let sameServerItem {
            if WebDAVSession.samePath(sameServerItem, finalPath) { return false }
            if WebDAVSession.isInside(sameServerItem, finalPath) {
                throw ExplorerError("“\(name)” can’t be replaced by an item that is inside it.")
            }
        }
        if move, let sameServerItem {
            try hooks.meter.check()
            if replacing {
                let backup = session.child(path, ".NX-bak-" + UUID().uuidString)
                try await session.rename(at: finalPath, to: backup, overwrite: false)
                do {
                    try await session.rename(at: sameServerItem, to: finalPath, overwrite: false)
                    try? await session.remove(atPath: backup)
                } catch {
                    try? await session.rename(at: backup, to: finalPath, overwrite: true)
                    throw error
                }
            } else {
                try await session.rename(at: sameServerItem, to: finalPath, overwrite: false)
            }
            hooks.meter.add(entry.bytes ?? 0, transferred: false)
            return true
        }
        let temporary = try Files.workspace()
        defer { try? Files.fm.removeItem(at: temporary) }
        let local: URL
        if let source = diskSource(entry, origin) {
            if entry.inCloud { try await download(source, keep: origin) }
            local = source
        } else {
            local = try await produce(entry, from: origin, into: temporary, as: name, meter: hooks.meter.cancellationOnly())
        }
        try await withExtendedLifetimeAsync(origin) {
            try await uploadWebDAV(local, session: session, path: finalPath, replacing: replacing, meter: hooks.meter)
        }
        if move { try await removeSource(entry, origin) }
        return true
    }

    private static func toPhotos(_ entry: Entry, from origin: Location, folder: PhotoFolder?, move: Bool, hooks: TransferHooks) async throws {
        guard !entry.isFolder else { throw ExplorerError("Choose a single image or video to import into Photos.") }
        // Photos imports from the app's own temporary folder; on the same volume that copy is a clone.
        let temporary = try Files.workspace()
        defer { try? Files.fm.removeItem(at: temporary) }
        let local = try await produce(entry, from: origin, into: temporary, as: try await finalName(entry, from: origin), meter: hooks.meter)
        try await PhotosAccess.importFile(local, into: folder)
        if move { try await removeSource(entry, origin) }
    }

    // MARK: Sources

    private static func diskSource(_ entry: Entry, _ origin: Location) -> URL? {
        switch origin {
        case .folder, .selectedFiles, .place: return origin.fileURL(for: entry)
        default: return nil
        }
    }

    private static func finalName(_ entry: Entry, from origin: Location) async throws -> String {
        if case .photos = origin { return try PhotosAccess.exportFileName(entry) }
        return try safeName(entry.name)
    }

    // Writes the item into a local folder under the given name.
    private static func produce(_ entry: Entry, from origin: Location, into folder: URL, as name: String, meter: TransferMeter) async throws -> URL {
        let output = folder.appendingPathComponent(try safeName(name))
        switch origin {
        case .folder, .selectedFiles, .place:
            guard let url = origin.fileURL(for: entry) else { throw ExplorerError("Select this file again in Files.") }
            let inCloud = entry.inCloud
            try await Task.detached {
                try withExtendedLifetime(origin) {
                    // A coordinated read waits for iCloud to download the file.
                    if inCloud { try? Files.fm.startDownloadingUbiquitousItem(at: url) }
                    try Files.read(url) { try Files.copyTree($0, to: output, clone: Files.sameVolume($0, folder), meter: meter) }
                }
            }.value
            return output
        case let .share(server, path):
            let (txBackend, owned) = (try? await server.backend.openTransferSession()) ?? (server.backend, false)
            defer { if owned { Task { try? await txBackend.disconnect() } } }
            try await download(entry, server: server, from: path, to: output, meter: meter, backend: txBackend)
            return output
        case let .sftp(session, path):
            try await downloadSFTP(entry, session: session, from: path, to: output, meter: meter)
            return output
        case let .webdav(session, path):
            try await downloadWebDAV(entry, session: session, from: path, to: output, meter: meter)
            return output
        case .photos:
            guard !entry.isFolder else { throw ExplorerError("Open the Photos folder and select the items to copy.") }
            let exported = try await PhotosAccess.export(entry, into: folder, meter: meter)
            meter.add(Int64((try? exported.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0))
            return try rename(exported, to: output)
        case let .archive(ref, _):
            let unpacked = try await Task.detached { try ArchiveTools.unpack(entry, from: ref, into: folder, meter: meter) }.value
            return try rename(unpacked, to: output)
        }
    }

    private static func rename(_ item: URL, to target: URL) throws -> URL {
        if item.lastPathComponent == target.lastPathComponent { return item }
        try Files.fm.moveItem(at: item, to: target)
        return target
    }

    private static func removeSource(_ entry: Entry, _ origin: Location) async throws {
        switch origin {
        case let .share(server, path):
            try await server.backend.removeItem(atPath: server.child(path, try safeName(entry.name)))
        case let .sftp(session, path):
            try await session.removeRecursive(atPath: session.child(path, try safeName(entry.name)), isFolder: entry.isFolder)
        case let .webdav(session, path):
            try await session.remove(atPath: session.child(path, try safeName(entry.name)))
        default:
            guard let source = diskSource(entry, origin) else { return }
            try await Task.detached { try withExtendedLifetime(origin) { try Files.remove(source) } }.value
        }
    }

    private static func download(_ url: URL, keep: Location) async throws {
        try await Task.detached {
            try withExtendedLifetime(keep) {
                try? Files.fm.startDownloadingUbiquitousItem(at: url)
                try Files.read(url) { _ in }
            }
        }.value
    }

    private static func ask(_ hooks: TransferHooks, _ name: String) async throws -> ConflictChoice {
        guard let resolve = hooks.resolve else { throw ExplorerError("“\(name)” already exists. Choose a different folder.") }
        return await resolve(name)
    }

    private static func withExtendedLifetimeAsync<T>(_ value: T, _ body: () async throws -> Void) async throws {
        defer { withExtendedLifetime(value) {} }
        try await body()
    }

    // MARK: SFTP transfers

    static func downloadSFTP(_ entry: Entry, session: SFTPSession, from parent: String, to output: URL, meter: TransferMeter) async throws {
        try meter.check()
        let remotePath = session.child(parent, try safeName(entry.name))
        if entry.isFolder {
            try Files.fm.createDirectory(at: output, withIntermediateDirectories: false)
            for child in try await session.entries(remotePath) {
                try await downloadSFTP(child, session: session, from: remotePath,
                                       to: output.appendingPathComponent(try safeName(child.name)), meter: meter)
            }
        } else {
            guard !Files.fm.fileExists(atPath: output.path) else { throw ExplorerError("Two filenames would collide locally.") }
            try await session.downloadFile(atPath: remotePath, to: output, meter: meter)
        }
    }

    private static func uploadSFTP(_ url: URL, session: SFTPSession, path: String, replacing: Bool, meter: TransferMeter, isRoot: Bool = true) async throws {
        try meter.check()
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .ubiquitousItemDownloadingStatusKey]
        let rawName = url.lastPathComponent
        if let realName = Directory.cloudStubName(rawName) {
            let realURL = url.deletingLastPathComponent().appendingPathComponent(realName)
            try await Task.detached {
                try? Files.fm.startDownloadingUbiquitousItem(at: realURL)
                try Files.read(realURL) { _ in }
            }.value
            try await uploadSFTP(realURL, session: session, path: path, replacing: replacing, meter: meter, isRoot: isRoot)
            return
        }
        let info = try url.resourceValues(forKeys: keys)
        if info.isSymbolicLink == true {
            if isRoot { throw ExplorerError("Uploading symbolic links is unsupported.") }
            return
        }
        if info.isDirectory == true {
            if replacing && isRoot {
                let parent = (SFTPSession.normalizePath(path) as NSString).deletingLastPathComponent
                let stage = session.child(parent, ".NX-dir-" + UUID().uuidString)
                let backup = session.child(parent, ".NX-bak-" + UUID().uuidString)
                try await uploadSFTP(url, session: session, path: stage, replacing: false, meter: meter, isRoot: false)
                try await session.rename(at: path, to: backup)
                do {
                    try await session.rename(at: stage, to: path)
                    try? await session.removeRecursive(atPath: backup, isFolder: true)
                } catch {
                    try? await session.rename(at: backup, to: path)
                    try? await session.removeRecursive(atPath: stage, isFolder: true)
                    throw error
                }
                return
            }
            try await session.createDirectory(atPath: path)
            let children = try Files.fm.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys))
            var seen = Set<String>()
            let realChildren = children.filter { Directory.cloudStubName($0.lastPathComponent) == nil }
            let stubChildren = children.filter { Directory.cloudStubName($0.lastPathComponent) != nil }
            for child in realChildren + stubChildren {
                let childRaw = child.lastPathComponent
                if childRaw.hasPrefix(".NX-") { continue }
                let logicalName = Directory.cloudStubName(childRaw) ?? childRaw
                guard seen.insert(logicalName).inserted else { continue }
                try await uploadSFTP(child, session: session, path: session.child(path, try safeName(logicalName)),
                                     replacing: false, meter: meter, isRoot: false)
            }
        } else if info.isRegularFile == true {
            if info.ubiquitousItemDownloadingStatus == .notDownloaded {
                try await Task.detached {
                    try? Files.fm.startDownloadingUbiquitousItem(at: url)
                    try Files.read(url) { _ in }
                }.value
            }
            try await session.uploadFile(at: url, toPath: path, replacing: replacing, meter: meter)
        } else if isRoot {
            throw ExplorerError("Unsupported file type.")
        }
    }

    // MARK: WebDAV & Companion transfers

    static func downloadWebDAV(_ entry: Entry, session: WebDAVSession, from parent: String, to output: URL, meter: TransferMeter) async throws {
        try meter.check()
        let remotePath = session.child(parent, try safeName(entry.name))
        if entry.isFolder {
            try Files.fm.createDirectory(at: output, withIntermediateDirectories: false)
            for child in try await session.entries(remotePath) {
                try await downloadWebDAV(child, session: session, from: remotePath,
                                         to: output.appendingPathComponent(try safeName(child.name)), meter: meter)
            }
        } else {
            guard !Files.fm.fileExists(atPath: output.path) else { throw ExplorerError("Two filenames would collide locally.") }
            try await session.downloadFile(atPath: remotePath, to: output, knownSize: entry.bytes, meter: meter)
        }
    }

    private static func uploadWebDAV(_ url: URL, session: WebDAVSession, path: String, replacing: Bool, meter: TransferMeter, isRoot: Bool = true) async throws {
        try meter.check()
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .ubiquitousItemDownloadingStatusKey]
        let rawName = url.lastPathComponent
        if let realName = Directory.cloudStubName(rawName) {
            let realURL = url.deletingLastPathComponent().appendingPathComponent(realName)
            try await Task.detached {
                try? Files.fm.startDownloadingUbiquitousItem(at: realURL)
                try Files.read(realURL) { _ in }
            }.value
            try await uploadWebDAV(realURL, session: session, path: path, replacing: replacing, meter: meter, isRoot: isRoot)
            return
        }
        let info = try url.resourceValues(forKeys: keys)
        if info.isSymbolicLink == true {
            if isRoot { throw ExplorerError("Uploading symbolic links is unsupported.") }
            return
        }
        if info.isDirectory == true {
            if replacing && isRoot {
                let parent = (WebDAVSession.normalizePath(path) as NSString).deletingLastPathComponent
                let stage = session.child(parent.isEmpty ? "/" : parent, ".NX-dir-" + UUID().uuidString)
                let backup = session.child(parent.isEmpty ? "/" : parent, ".NX-bak-" + UUID().uuidString)
                try await uploadWebDAV(url, session: session, path: stage, replacing: false, meter: meter, isRoot: false)
                try await session.rename(at: path, to: backup, overwrite: false)
                do {
                    try await session.rename(at: stage, to: path, overwrite: false)
                    try? await session.remove(atPath: backup)
                } catch {
                    try? await session.rename(at: backup, to: path, overwrite: true)
                    try? await session.remove(atPath: stage)
                    throw error
                }
                return
            }
            try await session.createDirectory(atPath: path)
            let children = try Files.fm.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys))
            var seen = Set<String>()
            let realChildren = children.filter { Directory.cloudStubName($0.lastPathComponent) == nil }
            let stubChildren = children.filter { Directory.cloudStubName($0.lastPathComponent) != nil }
            for child in realChildren + stubChildren {
                let childRaw = child.lastPathComponent
                if childRaw.hasPrefix(".NX-") { continue }
                let logicalName = Directory.cloudStubName(childRaw) ?? childRaw
                guard seen.insert(logicalName).inserted else { continue }
                try await uploadWebDAV(child, session: session, path: session.child(path, try safeName(logicalName)),
                                       replacing: false, meter: meter, isRoot: false)
            }
        } else if info.isRegularFile == true {
            if info.ubiquitousItemDownloadingStatus == .notDownloaded {
                try await Task.detached {
                    try? Files.fm.startDownloadingUbiquitousItem(at: url)
                    try Files.read(url) { _ in }
                }.value
            }
            try await session.uploadFile(at: url, toPath: path, replacing: replacing, meter: meter)
        } else if isRoot {
            throw ExplorerError("Unsupported file type.")
        }
    }

    // MARK: Windows shares

    static func windowsName(_ name: String) throws -> String {
        _ = try safeName(name)
        let reserved = ["CON", "PRN", "AUX", "NUL"] + (1...9).flatMap { ["COM\($0)", "LPT\($0)"] }
        guard name.rangeOfCharacter(from: CharacterSet(charactersIn: ":*?\"<>|").union(.controlCharacters)) == nil,
              !name.hasSuffix("."), !name.hasSuffix(" "), !reserved.contains(String(name.prefix(while: { $0 != "." })).uppercased()) else {
            throw ExplorerError("Windows cannot store the name “\(name)”.")
        }
        return name
    }
    static func download(_ entry: Entry, server: Share, from parent: String, to output: URL, meter: TransferMeter, maximumReadSize: Int? = nil, trace: (@Sendable (String) -> Void)? = nil, backend: (any SMBBackend)? = nil) async throws {
        try meter.check()
        let activeBackend = backend ?? server.backend
        let path = server.child(parent, try safeName(entry.name))
        if entry.isFolder {
            try Files.fm.createDirectory(at: output, withIntermediateDirectories: false)
            let remoteEntries = try await activeBackend.contentsOfDirectory(atPath: path).compactMap { row -> Entry? in
                guard (try? safeName(row.name)) != nil else { return nil }
                return Entry(id: row.name, name: row.name, isFolder: row.isDirectory, bytes: row.size, date: row.modified)
            }
            for child in remoteEntries {
                try await download(child, server: server, from: path, to: output.appendingPathComponent(child.name), meter: meter, maximumReadSize: maximumReadSize, trace: trace, backend: activeBackend)
            }
        } else {
            guard !Files.fm.fileExists(atPath: output.path) else { throw ExplorerError("Two filenames would collide locally.") }
            let counter = ByteCounter()
            do {
                try await activeBackend.downloadItem(atPath: path, to: output, maximumReadSize: maximumReadSize, trace: trace, progress: { bytes, _ in
                    meter.add(counter.delta(to: bytes))
                    return !meter.isCancelled
                })
            } catch {
                if meter.isCancelled { throw CancellationError() }
                throw error
            }
            try meter.check()
            if let expected = entry.bytes, Int64(try output.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1) != expected {
                throw ExplorerError("The remote file changed size during the transfer.")
            }
        }
    }
    enum BenchmarkReadSize: String {
        case negotiated = "Server maximum"
        case small = "512 KiB cap"

        var limit: Int? { self == .small ? 512 * 1024 : nil }

        // Reverse the order on half the runs to reduce cache and ordering bias.
        static func passes(compare: Bool, smallFirst: Bool) -> [Self] {
            guard compare else { return [.negotiated] }
            return smallFirst ? [.small, .negotiated, .negotiated, .small] : [.negotiated, .small, .small, .negotiated]
        }
    }

    struct BenchmarkRead {
        let size: BenchmarkReadSize
        let seconds: TimeInterval
    }

    struct BenchmarkResult {
        let bytes: Int64
        let uploadSeconds: TimeInterval
        let reads: [BenchmarkRead]
        let diagnostics: String
        let engine: SMBEngine
        var uploadRate: Double { Double(bytes) / max(uploadSeconds, 0.001) }
    }

    // Generate genuinely random bytes so compression does not inflate measured throughput.
    static func benchmarkPayload(at url: URL, bytes: Int64, meter: TransferMeter) throws -> SHA256.Digest {
        guard bytes > 0, bytes <= 128 * 1024 * 1024 else { throw ExplorerError("Invalid speed-test size.") }
        guard Files.fm.createFile(atPath: url.path, contents: nil) else { throw ExplorerError("Cannot create speed-test file.") }
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        var digest = SHA256()
        var remaining = bytes
        while remaining > 0 {
            try meter.check()
            let count = Int(min(remaining, 1024 * 1024))
            var buffer = Data(count: count)
            let status = buffer.withUnsafeMutableBytes { raw -> OSStatus in
                guard let base = raw.baseAddress else { return errSecParam }
                return SecRandomCopyBytes(kSecRandomDefault, count, base)
            }
            guard status == errSecSuccess else { throw ExplorerError("Cannot generate random test data.") }
            try file.write(contentsOf: buffer)
            digest.update(data: buffer)
            remaining -= Int64(count)
        }
        return digest.finalize()
    }

    static func benchmarkDigest(at url: URL, meter: TransferMeter) throws -> SHA256.Digest {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var digest = SHA256()
        while let chunk = try file.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try meter.check()
            digest.update(data: chunk)
        }
        return digest.finalize()
    }

    static func verifiedBenchmarkReads(passes: [BenchmarkReadSize], target: URL, expected: SHA256.Digest,
                                       meter: TransferMeter,
                                       read: (BenchmarkReadSize, Int) async throws -> TimeInterval) async throws -> [BenchmarkRead] {
        var samples: [BenchmarkRead] = []
        for (index, size) in passes.enumerated() {
            try meter.check()
            let seconds = try await read(size, index + 1)
            try meter.check()
            let actual = try await Task.detached { try benchmarkDigest(at: target, meter: meter) }.value
            guard expected == actual else { throw ExplorerError("SHA-256 verification failed on download \(index + 1) (\(size.rawValue)).") }
            try Files.fm.removeItem(at: target)
            samples.append(BenchmarkRead(size: size, seconds: seconds))
        }
        try meter.check()
        return samples
    }

    static func benchmark(server: Share, path: String, bytes: Int64, meter: TransferMeter, compareReadSizes: Bool = false,
                          phase: @escaping @MainActor (String) -> Void) async throws -> BenchmarkResult {
        let directory = try Files.workspace()
        defer { try? Files.fm.removeItem(at: directory) }
        let source = directory.appendingPathComponent("upload.bin")
        let target = directory.appendingPathComponent("download.bin")
        let engine = server.backend.activeEngine
        await phase("Preparing random test data…")
        let expected = try await Task.detached { try benchmarkPayload(at: source, bytes: bytes, meter: meter) }.value
        try meter.check()
        let remote = SMBDirectory(server: server, path: path)
        return try await ShareRecovery.shared.withBenchmarkStage(in: ShareFolder(server, path), remote: remote) { stage in
            try meter.check()
            await phase("Uploading to Windows (\(engine.shortTitle))…")
            let log = BenchmarkLog()
            let start = ProcessInfo.processInfo.systemUptime
            try await upload(source, server: server, path: server.child(path, stage), meter: meter, trace: { log.append("Upload · \(engine.title)", $0) })
            let uploadSeconds = ProcessInfo.processInfo.systemUptime - start
            try meter.check()
            let entry = Entry(id: stage, name: stage, isFolder: false, bytes: bytes, date: nil)
            let passes = BenchmarkReadSize.passes(compare: compareReadSizes, smallFirst: Bool.random())
            let reads = try await verifiedBenchmarkReads(passes: passes, target: target, expected: expected, meter: meter) { size, pass in
                let title = compareReadSizes ? "Download \(pass)/\(passes.count) · \(size.rawValue)" : "Downloading from Windows (\(engine.shortTitle))"
                await phase(title + "…")
                let downloadStart = ProcessInfo.processInfo.systemUptime
                try await download(entry, server: server, from: path, to: target, meter: meter, maximumReadSize: size.limit,
                                   trace: { log.append(title, $0) })
                let seconds = ProcessInfo.processInfo.systemUptime - downloadStart
                await phase("Verifying downloaded data…")
                return seconds
            }
            await phase("Cleaning up…")
            return BenchmarkResult(bytes: bytes, uploadSeconds: uploadSeconds, reads: reads, diagnostics: log.text, engine: engine)
        }
    }

    private static func upload(_ url: URL, server: Share, path: String, meter: TransferMeter, trace: (@Sendable (String) -> Void)? = nil, isRoot: Bool = true, backend: (any SMBBackend)? = nil) async throws {
        try meter.check()
        let activeBackend = backend ?? server.backend
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey, .ubiquitousItemDownloadingStatusKey]
        let rawName = url.lastPathComponent
        if let realName = Directory.cloudStubName(rawName) {
            let realURL = url.deletingLastPathComponent().appendingPathComponent(realName)
            try await Task.detached {
                try? Files.fm.startDownloadingUbiquitousItem(at: realURL)
                try Files.read(realURL) { _ in }
            }.value
            try await upload(realURL, server: server, path: path, meter: meter, trace: trace, isRoot: isRoot, backend: activeBackend)
            return
        }
        let info = try url.resourceValues(forKeys: keys)
        if info.isSymbolicLink == true {
            if isRoot { throw ExplorerError("Uploading symbolic links is unsupported.") }
            return
        }
        if info.isDirectory == true {
            try await activeBackend.createDirectory(atPath: path)
            let children = try Files.fm.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys))
            var seen = Set<String>()
            let realChildren = children.filter { Directory.cloudStubName($0.lastPathComponent) == nil }
            let stubChildren = children.filter { Directory.cloudStubName($0.lastPathComponent) != nil }
            for child in realChildren + stubChildren {
                let childRaw = child.lastPathComponent
                if childRaw.hasPrefix(".NX-") { continue }
                let logicalName = Directory.cloudStubName(childRaw) ?? childRaw
                guard seen.insert(logicalName.lowercased()).inserted else { continue }
                try await upload(child, server: server, path: server.child(path, try windowsName(logicalName)), meter: meter, isRoot: false, backend: activeBackend)
            }
        } else if info.isRegularFile == true {
            if info.ubiquitousItemDownloadingStatus == .notDownloaded {
                try await Task.detached {
                    try? Files.fm.startDownloadingUbiquitousItem(at: url)
                    try Files.read(url) { _ in }
                }.value
            }
            let refreshedSize = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? info.fileSize
            let counter = ByteCounter()
            do {
                try await activeBackend.uploadItem(at: url, toPath: path, trace: trace, progress: { bytes in
                    meter.add(counter.delta(to: bytes))
                    return !meter.isCancelled
                })
            } catch {
                if meter.isCancelled { throw CancellationError() }
                throw error
            }
            try meter.check()
            guard let count = try await activeBackend.fileSize(atPath: path), count == Int64(refreshedSize ?? -1) else {
                throw ExplorerError("The uploaded file size could not be verified.")
            }
        } else if isRoot {
            throw ExplorerError("Unsupported file type.")
        }
    }
}

private final class BenchmarkLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    func append(_ direction: String, _ summary: String) {
        lock.lock()
        defer { lock.unlock() }
        entries.append(direction + "\n" + summary)
    }
    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return entries.joined(separator: "\n\n")
    }
}
