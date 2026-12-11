import Combine
import ImageIO
import Photos
import UniformTypeIdentifiers

@MainActor
final class MediaExportSettings: ObservableObject {
    static let shared = MediaExportSettings()
    nonisolated static let convertHEICKey = "convertHEICToJPEGForShares.v1"

    private let defaults: UserDefaults
    @Published var convertHEICToJPEGForShares: Bool {
        didSet {
            defaults.set(convertHEICToJPEGForShares, forKey: Self.convertHEICKey)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.convertHEICToJPEGForShares = defaults.bool(forKey: Self.convertHEICKey)
    }

    nonisolated static func shouldConvertHEICToJPEG(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: convertHEICKey)
    }
}

// The folders Photos is split into: fixed kinds first, then each album by its name.
// Pictures holds camera shots; Others holds every other image, such as saved or downloaded ones.
enum PhotoFolder: Hashable {
    case all, pictures, videos, screenshots, others
    case album(id: String, name: String)

    var title: String {
        switch self {
        case .all: return "All"
        case .pictures: return "Pictures"
        case .videos: return "Videos"
        case .screenshots: return "Screenshots"
        case .others: return "Others"
        case let .album(_, name): return name
        }
    }
    var id: String {
        switch self {
        case .all: return "photos:all"
        case .pictures: return "photos:pictures"
        case .videos: return "photos:videos"
        case .screenshots: return "photos:screenshots"
        case .others: return "photos:others"
        case let .album(id, _): return "photos:album:" + id
        }
    }
    init?(entry: Entry) {
        switch entry.id {
        case "photos:all": self = .all
        case "photos:pictures": self = .pictures
        case "photos:videos": self = .videos
        case "photos:screenshots": self = .screenshots
        case "photos:others": self = .others
        default:
            guard entry.id.hasPrefix("photos:album:") else { return nil }
            self = .album(id: String(entry.id.dropFirst("photos:album:".count)), name: entry.name)
        }
    }
}

enum PhotosAccess {
    static func authorize() async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else {
            throw ExplorerError("Allow access to Photos in Settings to browse your library.")
        }
    }

    static func folders() async throws -> [Entry] {
        try await authorize()
        return await Task.detached {
            let shots = screenshotAlbum().map { PHAsset.fetchAssets(in: $0, options: nil).count } ?? 0
            func row(_ folder: PhotoFolder, _ count: Int?) -> Entry {
                Entry(id: folder.id, name: folder.title, isFolder: true, bytes: nil, date: nil, note: count.map(itemCount))
            }
            var rows = [row(.all, PHAsset.fetchAssets(with: nil).count),
                        row(.pictures, nil),
                        row(.videos, PHAsset.fetchAssets(with: .video, options: nil).count),
                        row(.screenshots, shots),
                        row(.others, nil)]
            var albums: [Entry] = []
            PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil).enumerateObjects { album, _, _ in
                let name = album.localizedTitle ?? "Album"
                albums.append(row(.album(id: album.localIdentifier, name: name), PHAsset.fetchAssets(in: album, options: nil).count))
            }
            rows += albums.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            return rows
        }.value
    }

    static func itemCount(_ count: Int) -> String { count == 1 ? "1 item" : "\(count) items" }

    // Photos and videos in a folder, for its Info.
    static func counts(_ folder: PhotoFolder) async throws -> (photos: Int, videos: Int) {
        try await authorize()
        switch folder {
        case .pictures: return (await splitCounts().pictures, 0)
        case .others: return (await splitCounts().others, 0)
        default: break
        }
        return await Task.detached {
            func split(_ assets: PHFetchResult<PHAsset>) -> (photos: Int, videos: Int) {
                (assets.countOfAssets(with: .image), assets.countOfAssets(with: .video))
            }
            switch folder {
            case .all: return split(PHAsset.fetchAssets(with: nil))
            case .videos: return (0, PHAsset.fetchAssets(with: .video, options: nil).count)
            case .screenshots: return screenshotAlbum().map { split(PHAsset.fetchAssets(in: $0, options: nil)) } ?? (0, 0)
            case let .album(id, _):
                guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject else { return (0, 0) }
                return split(PHAsset.fetchAssets(in: album, options: nil))
            case .pictures, .others: return (0, 0)
            }
        }.value
    }

    // Counts for Pictures and Others, which the folder list shows once they are ready.
    static func splitCounts() async -> (pictures: Int, others: Int) {
        await Task.detached {
            let shots = screenshotIDs()
            var pictures = 0, others = 0
            PHAsset.fetchAssets(with: .image, options: nil).enumerateObjects { asset, _, _ in
                if isScreenshot(asset, in: shots) { return }
                if isCameraShot(asset) { pictures += 1 } else { others += 1 }
            }
            return (pictures, others)
        }.value
    }

    // Camera shots carry what the Camera app records: a location, a capture style
    // (Live, HDR, Portrait, Panorama or burst), or the camera's HEIC or RAW format.
    // Apps can't read which app saved an image, so everything else counts as Others.
    static func isCameraShot(_ asset: PHAsset) -> Bool {
        if asset.location != nil || asset.burstIdentifier != nil { return true }
        let styles: PHAssetMediaSubtype = [.photoLive, .photoHDR, .photoDepthEffect, .photoPanorama]
        if !asset.mediaSubtypes.isDisjoint(with: styles) { return true }
        guard let photo = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .photo }),
              let type = UTType(photo.uniformTypeIdentifier) else { return false }
        return type.conforms(to: .heic) || type.conforms(to: .heif) || type.conforms(to: .rawImage)
    }
    // Uses the same list as the Screenshots folder, plus the screenshot marker.
    private static func isScreenshot(_ asset: PHAsset, in shots: Set<String>) -> Bool {
        asset.mediaSubtypes.contains(.photoScreenshot) || shots.contains(asset.localIdentifier)
    }
    private static func screenshotIDs() -> Set<String> {
        guard let album = screenshotAlbum() else { return [] }
        var ids = Set<String>()
        PHAsset.fetchAssets(in: album, options: nil).enumerateObjects { asset, _, _ in ids.insert(asset.localIdentifier) }
        return ids
    }

    // Lists a folder in date order straight from Photos, so a page is right for the whole folder.
    // Without a limit the whole folder is listed, which sorting by name and searching need.
    static func list(_ folder: PhotoFolder, limit: Int? = 150, oldestFirst: Bool = false) async throws -> [Entry] {
        try await authorize()
        return await Task.detached {
            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: oldestFirst)]
            let assets: PHFetchResult<PHAsset>
            var keep: ((PHAsset) -> Bool)?
            switch folder {
            case .all:
                options.fetchLimit = limit ?? 0
                assets = PHAsset.fetchAssets(with: options)
            case .videos:
                options.fetchLimit = limit ?? 0
                assets = PHAsset.fetchAssets(with: .video, options: options)
            case .pictures, .others:
                // Sorted while listing, so no fetch limit here.
                let shots = screenshotIDs()
                let camera = folder == .pictures
                keep = { !isScreenshot($0, in: shots) && isCameraShot($0) == camera }
                assets = PHAsset.fetchAssets(with: .image, options: options)
            case .screenshots:
                options.fetchLimit = limit ?? 0
                guard let album = screenshotAlbum() else { return [] }
                assets = PHAsset.fetchAssets(in: album, options: options)
            case let .album(id, _):
                options.fetchLimit = limit ?? 0
                guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject else { return [] }
                assets = PHAsset.fetchAssets(in: album, options: options)
            }
            var entries: [Entry] = []
            assets.enumerateObjects { asset, _, stop in
                if let keep, !keep(asset) { return }
                if let main = originals(asset).first {
                    entries.append(Entry(id: asset.localIdentifier, name: main.originalFilename,
                                         isFolder: false, bytes: nil, date: asset.creationDate, isPhoto: true))
                }
                if let limit, entries.count >= limit { stop.pointee = true }
            }
            return entries
        }.value
    }

    private static func screenshotAlbum() -> PHAssetCollection? {
        PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .smartAlbumScreenshots, options: nil).firstObject
    }

    private static func originals(_ asset: PHAsset) -> [PHAssetResource] {
        let priority: [PHAssetResourceType] = asset.mediaType == .video
            ? [.video, .photo, .pairedVideo, .alternatePhoto, .audio]
            : [.photo, .alternatePhoto, .video, .pairedVideo, .audio]
        return PHAssetResource.assetResources(for: asset)
            .filter { priority.contains($0.type) }
            .sorted { (priority.firstIndex(of: $0.type) ?? 99) < (priority.firstIndex(of: $1.type) ?? 99) }
    }
    // Exports one file as Photos shows it: the edited version when there is one,
    // and only the still image of a Live Photo. Supports cancellation via cancelDataRequest.
    static func export(_ entry: Entry, into folder: URL, meter: TransferMeter? = nil) async throws -> URL {
        try meter?.check()
        try Task.checkCancellation()
        let (resource, name) = try exportChoice(entry)
        let url = folder.appendingPathComponent(try safeName(name))
        guard Files.fm.createFile(atPath: url.path, contents: nil) else {
            throw ExplorerError("Couldn’t create “\(name)”.")
        }
        let handle = try FileHandle(forWritingTo: url)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        let state = PhotoExportState()
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let id = PHAssetResourceManager.default().requestData(for: resource, options: options, dataReceivedHandler: { chunk in
                        if meter?.isCancelled == true {
                            if let id = state.stop(CancellationError()) { PHAssetResourceManager.default().cancelDataRequest(id) }
                            return
                        }
                        if let id = state.write({ try handle.write(contentsOf: chunk) }) {
                            PHAssetResourceManager.default().cancelDataRequest(id)
                        }
                    }, completionHandler: { error in
                        guard let outcome = state.finish() else { return }
                        try? handle.close()
                        if case .failure(let reason) = outcome {
                            continuation.resume(throwing: reason)
                        } else if meter?.isCancelled == true {
                            continuation.resume(throwing: CancellationError())
                        } else if let error {
                            continuation.resume(throwing: error)
                        } else {
                            continuation.resume()
                        }
                    })
                    // A cancel or a failed write may come before Photos hands back the request ID.
                    if state.started(id) || meter?.isCancelled == true {
                        PHAssetResourceManager.default().cancelDataRequest(id)
                    }
                }
            } onCancel: {
                meter?.cancel()
                if let id = state.stop(CancellationError()) {
                    PHAssetResourceManager.default().cancelDataRequest(id)
                }
            }
            return url
        } catch {
            try? handle.close()
            try? Files.fm.removeItem(at: url)
            throw error
        }
    }
    // The name an exported item gets, known before anything is written.
    static func exportFileName(_ entry: Entry) throws -> String { try exportChoice(entry).1 }
    private static func exportChoice(_ entry: Entry) throws -> (PHAssetResource, String) {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [entry.id], options: nil).firstObject
        else { throw ExplorerError("This photo is no longer available.") }
        let resources = PHAssetResource.assetResources(for: asset)
        let isVideo = asset.mediaType == .video
        let originalType: PHAssetResourceType = isVideo ? .video : .photo
        let renderType: PHAssetResourceType = isVideo ? .fullSizeVideo : .fullSizePhoto
        let original = resources.first { $0.type == originalType } ?? originals(asset).first
        let render = resources.first { $0.type == renderType }
        guard let resource = render ?? original else { throw ExplorerError("Photos could not supply this item.") }
        return (resource, exportName(original: original?.originalFilename ?? entry.name, render: render?.originalFilename))
    }
    // An edited render keeps the original name with the render's file type: IMG_1234.HEIC → IMG_1234.JPG.
    static func exportName(original: String, render: String?) -> String {
        guard let render else { return original }
        let base = (original as NSString).deletingPathExtension
        let originalType = (original as NSString).pathExtension
        var type = (render as NSString).pathExtension
        guard !type.isEmpty, type.lowercased() != originalType.lowercased() else { return original }
        if !originalType.isEmpty && originalType == originalType.uppercased() { type = type.uppercased() }
        return base + "." + type
    }
    // Pasting into an album folder also adds the new item to that album.
    static func importFile(_ url: URL, into folder: PhotoFolder? = nil) async throws {
        guard let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image) || type.conforms(to: .movie) else {
            throw ExplorerError("Choose a single image or video to import into Photos.")
        }
        var album: PHAssetCollection?
        if case let .album(id, _) = folder {
            try await authorize()
            album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject
        } else {
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else { throw ExplorerError("Allow adding photos in Settings.") }
        }
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: type.conforms(to: .image) ? .photo : .video, fileURL: url, options: nil)
            if let album, let placeholder = request.placeholderForCreatedAsset,
               let change = PHAssetCollectionChangeRequest(for: album) {
                change.addAssets([placeholder] as NSArray)
            }
        }
    }

    static func isHEICName(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return ext == "heic" || ext == "heif"
    }

    static func jpegConvertedName(_ name: String) -> String? {
        guard isHEICName(name) else { return nil }
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        let targetExt = (!ext.isEmpty && ext == ext.uppercased()) ? "JPG" : "jpg"
        return stem + "." + targetExt
    }

    static func convertHEICToJPEG(_ sourceURL: URL, to destinationURL: URL, quality: CGFloat = 0.92) throws {
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
              CGImageSourceGetCount(source) > 0 else {
            throw ExplorerError("Couldn’t read “\(sourceURL.lastPathComponent)” for JPEG conversion.")
        }
        guard let dest = CGImageDestinationCreateWithURL(destinationURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw ExplorerError("Couldn’t create JPEG destination for “\(destinationURL.lastPathComponent)”.")
        }
        var options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            for (k, v) in props where options[k] == nil {
                options[k] = v
            }
        }
        CGImageDestinationAddImageFromSource(dest, source, 0, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            try? Files.fm.removeItem(at: destinationURL)
            throw ExplorerError("Couldn’t convert “\(sourceURL.lastPathComponent)” to JPEG.")
        }
    }
}

// One Photos export, shared by Photos' callbacks and task cancellation, which can arrive on any thread
// and in any order. A stop that comes before Photos returns the request ID is kept, so the request is
// still cancelled once the ID arrives.
final class PhotoExportState: @unchecked Sendable {
    private let lock = NSLock()
    private var requestID: PHAssetResourceDataRequestID = PHInvalidAssetResourceDataRequestID
    private var stopped = false
    private var finished = false
    private var failure: Error?

    // Records Photos' request ID. True when a stop came first, so the request must be cancelled now.
    func started(_ id: PHAssetResourceDataRequestID) -> Bool {
        lock.withLock {
            requestID = id
            return stopped && !finished
        }
    }
    // Stops the export and keeps the first reason. Returns the request to cancel once Photos has given its ID.
    func stop(_ reason: Error) -> PHAssetResourceDataRequestID? {
        lock.withLock {
            if failure == nil { failure = reason }
            stopped = true
            return finished || requestID == PHInvalidAssetResourceDataRequestID ? nil : requestID
        }
    }
    // Writes one piece unless the export has stopped or ended. A failed write stops it and returns the request to cancel.
    func write(_ body: () throws -> Void) -> PHAssetResourceDataRequestID? {
        lock.withLock {
            guard !stopped, !finished else { return nil }
            do {
                try body()
                return nil
            } catch {
                failure = error
                stopped = true
                return requestID == PHInvalidAssetResourceDataRequestID ? nil : requestID
            }
        }
    }
    // Marks the end, once. Nil when it had already ended; otherwise why it stopped, if it did.
    func finish() -> Result<Void, Error>? {
        lock.withLock {
            guard !finished else { return nil }
            finished = true
            if let failure { return .failure(failure) }
            return .success(())
        }
    }
}
