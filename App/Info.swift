import SwiftUI
import UIKit
import CryptoKit
import Photos
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

struct InfoRow: Identifiable, Equatable {
    let label: String
    let value: String
    var id: String { label }
}

struct InfoSection: Identifiable {
    let title: String
    let rows: [InfoRow]
    var id: String { title }
}

struct ChecksumTarget {
    let bytes: Int64?
    let resolve: @MainActor () async throws -> URL
}

// What an Info sheet shows and how to load it; cleanup runs when the sheet closes.
struct InfoRequest: Identifiable {
    let id = UUID()
    let title: String
    let load: @MainActor () async throws -> [InfoSection]
    var checksums: ChecksumTarget? = nil
    var cleanup: (@MainActor () -> Void)? = nil
}

// File data plus EXIF for photos and duration and resolution for videos; size and contents for folders.
struct InfoView: View {
    private let title: String
    private let load: @MainActor () async throws -> [InfoSection]
    private let checksumTarget: ChecksumTarget?
    private let cleanup: (@MainActor () -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var sections: [InfoSection]?
    @State private var failure: String?
    @State private var checksumRows: [InfoRow]?
    @State private var hashing = false
    @State private var checksumError: String?
    @State private var hashTask: Task<Void, Never>?
    @State private var expectedChecksum = ""

    init(entry: Entry, model: ViewerModel) {
        title = entry.name
        load = { try await MediaInfo.sections(for: entry, in: model) }
        if case .photos = model.source {
            checksumTarget = nil
        } else {
            checksumTarget = ChecksumTarget(bytes: entry.bytes) { try await model.file(for: entry) }
        }
        cleanup = nil
    }
    init(_ request: InfoRequest) {
        title = request.title
        load = request.load
        checksumTarget = request.checksums
        cleanup = request.cleanup
    }

    var body: some View {
        NavigationStack {
            List {
                if let failure {
                    Text(failure).foregroundStyle(.secondary)
                } else if let sections {
                    ForEach(sections) { section in
                        Section(section.title) {
                            ForEach(section.rows) { row in
                                LabeledContent(row.label) {
                                    Text(row.value).multilineTextAlignment(.trailing).textSelection(.enabled)
                                }
                            }
                        }
                    }
                    if checksumTarget != nil {
                        Section("Checksums") {
                            if let checksumRows {
                                ForEach(checksumRows) { row in
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(row.label).font(.caption).foregroundStyle(.secondary)
                                        Text(row.value)
                                            .font(.system(.caption, design: .monospaced))
                                            .textSelection(.enabled)
                                    }
                                    .contextMenu {
                                        Button("Copy " + row.label, systemImage: "doc.on.doc") {
                                            UIPasteboard.general.string = row.value
                                        }
                                    }
                                }
                                let sha256 = checksumRows.first(where: { $0.label == "SHA-256" })?.value ?? ""
                                let md5 = checksumRows.first(where: { $0.label == "MD5" })?.value ?? ""
                                let match = MediaInfo.verifyChecksum(expectedChecksum, sha256: sha256, md5: md5)
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("Verify checksum").font(.caption).foregroundStyle(.secondary)
                                    HStack(spacing: 8) {
                                        TextField("Paste SHA-256 or MD5", text: $expectedChecksum)
                                            .font(.system(.caption, design: .monospaced))
                                            .textInputAutocapitalization(.never)
                                            .autocorrectionDisabled()
                                            .accessibilityIdentifier("info-verify-checksum-input")
                                        if expectedChecksum.isEmpty {
                                            Button("Paste") {
                                                if let text = UIPasteboard.general.string { expectedChecksum = text }
                                            }
                                            .font(.caption.weight(.medium))
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                            .accessibilityIdentifier("info-verify-checksum-paste")
                                        } else {
                                            Button { expectedChecksum = "" } label: {
                                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                            }
                                            .buttonStyle(.plain)
                                            .accessibilityLabel("Clear checksum")
                                        }
                                    }
                                    switch match {
                                    case .empty:
                                        EmptyView()
                                    case let .matched(algorithm):
                                        Label("Matches \(algorithm)", systemImage: "checkmark.seal.fill")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.green)
                                            .accessibilityIdentifier("info-verify-checksum-match")
                                    case .mismatch:
                                        Label("Does not match SHA-256 or MD5", systemImage: "xmark.octagon.fill")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.red)
                                            .accessibilityIdentifier("info-verify-checksum-mismatch")
                                    }
                                }
                                .padding(.vertical, 2)
                            } else if hashing {
                                HStack {
                                    Text("Calculating SHA-256 and MD5…").foregroundStyle(.secondary)
                                    Spacer()
                                    ProgressView()
                                }
                            } else {
                                if let checksumError {
                                    Text(checksumError).font(.footnote).foregroundStyle(.secondary)
                                }
                                Button("Calculate SHA-256 and MD5", systemImage: "number") {
                                    startHashing(force: true)
                                }.accessibilityIdentifier("info-checksums")
                            }
                        }
                    }
                } else {
                    HStack { Spacer(); ProgressView(); Spacer() }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.accessibilityIdentifier("info-done")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .task {
            do {
                sections = try await load()
                startHashing(force: false)
            } catch { failure = error.localizedDescription }
        }
        .onDisappear {
            hashTask?.cancel()
            hashTask = nil
            cleanup?()
        }
    }

    @MainActor private func startHashing(force: Bool) {
        guard let target = checksumTarget, !hashing, checksumRows == nil else { return }
        if !force, let known = target.bytes, known > MediaInfo.autoChecksumLimit { return }
        hashing = true
        checksumError = nil
        let meter = TransferMeter()
        hashTask = Task {
            defer { hashing = false }
            do {
                let url = try await target.resolve()
                if !force, let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                   Int64(size) > MediaInfo.autoChecksumLimit {
                    return
                }
                let digests = try await withTaskCancellationHandler {
                    try await Task.detached(priority: .utility) {
                        try MediaInfo.checksums(url, meter: meter)
                    }.value
                } onCancel: { meter.cancel() }
                guard !Task.isCancelled else { return }
                checksumRows = [InfoRow(label: "SHA-256", value: digests.sha256),
                                InfoRow(label: "MD5", value: digests.md5)]
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { checksumError = error.localizedDescription }
            }
        }
    }
}

enum ChecksumMatch: Equatable {
    case empty
    case matched(algorithm: String)
    case mismatch
}

enum MediaInfo {
    static let autoChecksumLimit: Int64 = 64 * 1024 * 1024

    static func verifyChecksum(_ input: String, sha256: String, md5: String) -> ChecksumMatch {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        let targetSHA = sha256.lowercased()
        let targetMD5 = md5.lowercased()
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ":=()*,;\"'"))
        for token in trimmed.components(separatedBy: separators) where !token.isEmpty {
            let lower = token.lowercased()
            if !targetSHA.isEmpty && lower == targetSHA { return .matched(algorithm: "SHA-256") }
            if !targetMD5.isEmpty && lower == targetMD5 { return .matched(algorithm: "MD5") }
        }
        let compact = trimmed.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) && $0 != ":" && $0 != "-" }
        let compactLower = String(String.UnicodeScalarView(compact)).lowercased()
        if !targetSHA.isEmpty && compactLower == targetSHA { return .matched(algorithm: "SHA-256") }
        if !targetMD5.isEmpty && compactLower == targetMD5 { return .matched(algorithm: "MD5") }
        return .mismatch
    }

    static func checksums(_ url: URL, meter: TransferMeter? = nil) throws -> (sha256: String, md5: String) {
        try Files.read(url) { item in
            let handle = try FileHandle(forReadingFrom: item)
            defer { try? handle.close() }
            var sha = SHA256()
            var md5 = Insecure.MD5()
            while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
                try meter?.check()
                try Task.checkCancellation()
                sha.update(data: chunk)
                md5.update(data: chunk)
            }
            return (sha.finalize().map { String(format: "%02x", $0) }.joined(),
                    md5.finalize().map { String(format: "%02x", $0) }.joined())
        }
    }

    @MainActor static func sections(for entry: Entry, in model: ViewerModel) async throws -> [InfoSection] {
        let place = model.whereText(for: entry)
        if case .photos = model.source { return try await photoSections(entry, place: place) }
        let url = try await model.file(for: entry)
        var sections = try await fileSections(url, place: place)
        if case .archive = model.source {
            // The unpacked copy is new, so size and date come from the archive.
            sections[0] = InfoSection(title: "File", rows: rows([
                ("Name", entry.name), ("Kind", kind(url)), ("Size", size(entry.bytes)),
                ("Modified", date(entry.date)), ("Where", place)]))
        }
        return sections
    }

    // Info for a row of a pane, opened by a long press.
    @MainActor static func request(for row: Entry, in location: Location) -> InfoRequest {
        if row.isFolder { return InfoRequest(title: row.name) { try await folderSections(row, in: location) } }
        if case .share = location { return InfoRequest(title: row.name) { entrySections(row, place: location.title) } }
        if case .sftp = location { return InfoRequest(title: row.name) { entrySections(row, place: location.title) } }
        if case let .webdav(session, path) = location {
            return InfoRequest(title: row.name) {
                var sections = entrySections(row, place: location.title)
                if session.capabilities.supportsSHA256,
                   let name = try? safeName(row.name),
                   let digest = try? await session.remoteSHA256(atPath: session.child(path, name)),
                   !digest.isEmpty {
                    sections.append(InfoSection(title: "Server checksum", rows: [InfoRow(label: "SHA-256", value: digest)]))
                }
                return sections
            }
        }
        if row.inCloud { return InfoRequest(title: row.name) { entrySections(row, place: location.title, stored: "In iCloud, not downloaded") } }
        let model = ViewerModel(ViewerRequest(items: [row], start: 0, source: location, outcome: ViewerOutcome()))
        let checksumTarget: ChecksumTarget? = {
            if case .photos = location { return nil }
            return ChecksumTarget(bytes: row.bytes) { try await model.file(for: row) }
        }()
        return InfoRequest(title: row.name, load: { try await sections(for: row, in: model) },
                           checksums: checksumTarget, cleanup: { model.cleanup() })
    }
    // What the list already knows, for files that would have to be downloaded first.
    static func entrySections(_ row: Entry, place: String, stored: String? = nil) -> [InfoSection] {
        [InfoSection(title: "File", rows: rows([
            ("Name", row.name), ("Kind", kind(URL(fileURLWithPath: row.name))), ("Size", size(row.bytes)),
            ("Modified", date(row.date)), ("Stored", stored), ("Where", place)]))]
    }
    // Total size and item count of a folder, wherever it is.
    @MainActor static func folderSections(_ row: Entry, in location: Location) async throws -> [InfoSection] {
        var measure = Files.Measure()
        switch location {
        case let .folder(grant, url):
            let folder = url.appendingPathComponent(try safeName(row.name))
            measure = try await Task.detached { try withExtendedLifetime(grant) { try Files.measure(folder) } }.value
        case let .place(place):
            guard let target = Places.shared.location(for: row, in: place), case let .folder(grant, folder) = target else {
                throw ExplorerError("This folder can’t be opened. Add it again.")
            }
            measure = try await Task.detached { try withExtendedLifetime(grant) { try Files.measure(folder) } }.value
        case let .archive(ref, _):
            let items = try await Task.detached { try ref.items() }.value
            measure = archiveMeasure(items, under: row.id)
        case let .share(server, path):
            measure = try await shareMeasure(server, server.child(path, try safeName(row.name)))
        case let .sftp(session, path):
            measure = try await sftpMeasure(session, session.child(path, try safeName(row.name)))
        case let .webdav(session, path):
            measure = try await session.measure(atPath: session.child(path, try safeName(row.name)))
        case .photos(nil):
            guard let folder = PhotoFolder(entry: row) else { throw ExplorerError("This folder is no longer available.") }
            let counts = try await PhotosAccess.counts(folder)
            return [InfoSection(title: "Folder", rows: rows([
                ("Name", row.name), ("Kind", "Photos folder"), ("Photos", counts.photos.formatted()),
                ("Videos", counts.videos.formatted()), ("Where", "Photos")]))]
        default:
            throw ExplorerError("Info isn’t available for this folder.")
        }
        return [InfoSection(title: "Folder", rows: rows([
            ("Name", row.name), ("Kind", "Folder"), ("Size", size(measure.bytes)),
            ("Contains", contents(measure)), ("Modified", date(row.date)), ("Where", location.title)]))]
    }
    static func contents(_ measure: Files.Measure) -> String {
        func count(_ number: Int, _ one: String, _ many: String) -> String { number.formatted() + " " + (number == 1 ? one : many) }
        return count(measure.files, "file", "files") + ", " + count(measure.folders, "folder", "folders")
    }
    // Folders in an archive also come from the paths of the files inside them.
    static func archiveMeasure(_ items: [ArchiveItem], under folder: String) -> Files.Measure {
        let prefix = folder + "/"
        var result = Files.Measure()
        var folders = Set<String>()
        for item in items where item.path.hasPrefix(prefix) {
            let parts = item.path.dropFirst(prefix.count).split(separator: "/").map(String.init)
            guard !parts.isEmpty else { continue }
            let depth = item.isFolder ? parts.count : parts.count - 1
            if depth > 0 { for level in 1...depth { folders.insert(parts.prefix(level).joined(separator: "/")) } }
            if !item.isFolder {
                result.files += 1
                result.bytes += item.size
            }
        }
        result.folders = folders.count
        return result
    }
    static func shareMeasure(_ server: Share, _ path: String) async throws -> Files.Measure {
        var result = Files.Measure()
        var pending = [path]
        var visited = 0
        while let next = pending.popLast() {
            try Task.checkCancellation()
            visited += 1
            let children: [Entry]
            do {
                children = try await server.entries(next)
            } catch {
                // Skip unreadable nested subfolders (e.g. $RECYCLE.BIN) instead of aborting the whole measure.
                if visited == 1 { throw error }
                continue
            }
            for child in children {
                if child.isFolder {
                    result.folders += 1
                    pending.append(server.child(next, child.name))
                } else {
                    result.files += 1
                    result.bytes += child.bytes ?? 0
                }
            }
        }
        return result
    }
    static func sftpMeasure(_ session: SFTPSession, _ path: String) async throws -> Files.Measure {
        var result = Files.Measure()
        var pending = [path]
        var visited = 0
        while let next = pending.popLast() {
            try Task.checkCancellation()
            visited += 1
            let children: [Entry]
            do {
                children = try await session.entries(next)
            } catch {
                if visited == 1 { throw error }
                continue
            }
            for child in children {
                if child.isFolder {
                    result.folders += 1
                    pending.append(session.child(next, child.name))
                } else {
                    result.files += 1
                    result.bytes += child.bytes ?? 0
                }
            }
        }
        return result
    }

    static func fileSections(_ url: URL, place: String) async throws -> [InfoSection] {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey, .localizedTypeDescriptionKey])
        var sections = [InfoSection(title: "File", rows: rows([
            ("Name", url.lastPathComponent),
            ("Kind", values.localizedTypeDescription ?? kind(url)),
            ("Size", size(values.fileSize.map { Int64($0) })),
            ("Created", date(values.creationDate)),
            ("Modified", date(values.contentModificationDate)),
            ("Where", place)]))]
        let type = UTType(filenameExtension: url.pathExtension)
        if type?.conforms(to: .image) == true,
           let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            sections.append(imageSection(properties))
        } else if type?.conforms(to: .audiovisualContent) == true, let media = try? await mediaSection(AVURLAsset(url: url)) {
            sections.append(media)
        }
        return sections
    }

    @MainActor static func photoSections(_ entry: Entry, place: String) async throws -> [InfoSection] {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [entry.id], options: nil).firstObject else {
            throw ExplorerError("This photo is no longer available.")
        }
        var kindText = asset.mediaType == .video ? "Video" : "Photo"
        if asset.mediaSubtypes.contains(.photoScreenshot) { kindText = "Screenshot" }
        else if asset.mediaSubtypes.contains(.photoLive) { kindText = "Live Photo" }
        if let type = UTType(filenameExtension: (entry.name as NSString).pathExtension)?.localizedDescription {
            kindText += " · " + type
        }
        var bytes: Int64?
        var media: InfoSection?
        if asset.mediaType == .video {
            let video = try await videoAsset(asset)
            if let url = (video as? AVURLAsset)?.url, let length = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                bytes = Int64(length)
            }
            media = try? await mediaSection(video)
        } else {
            if let fileURL = await imageFileURL(asset),
               let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil),
               let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
                if let length = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    bytes = Int64(length)
                }
                media = imageSection(properties)
            } else {
                let data = try await imageData(asset)
                bytes = Int64(data.count)
                if let source = CGImageSourceCreateWithData(data as CFData, nil),
                   let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
                    media = imageSection(properties)
                }
            }
        }
        // Photos keeps a location even when the file itself has none.
        if let coordinate = asset.location?.coordinate, let section = media, !section.rows.contains(where: { $0.label == "Location" }) {
            media = InfoSection(title: section.title,
                                rows: section.rows + [InfoRow(label: "Location", value: coordinates(coordinate.latitude, coordinate.longitude))])
        }
        var sections = [InfoSection(title: "File", rows: rows([
            ("Name", entry.name), ("Kind", kindText), ("Size", size(bytes)),
            ("Created", date(asset.creationDate)), ("Modified", date(asset.modificationDate)), ("Where", place)]))]
        if let media { sections.append(media) }
        return sections
    }

    private static func imageFileURL(_ asset: PHAsset) async -> URL? {
        let options = PHContentEditingInputRequestOptions()
        options.isNetworkAccessAllowed = true
        return await withCheckedContinuation { continuation in
            asset.requestContentEditingInput(with: options) { input, _ in
                continuation.resume(returning: input?.fullSizeImageURL)
            }
        }
    }

    private static func imageData(_ asset: PHAsset) async throws -> Data {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.version = .current
        options.deliveryMode = .highQualityFormat
        return try await withCheckedThrowingContinuation { continuation in
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, info in
                if let data { continuation.resume(returning: data) }
                else { continuation.resume(throwing: (info?[PHImageErrorKey] as? Error) ?? ExplorerError("Photos could not supply this photo.")) }
            }
        }
    }
    private static func videoAsset(_ asset: PHAsset) async throws -> AVAsset {
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.version = .current
        return try await withCheckedThrowingContinuation { continuation in
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { video, _, info in
                if let video { continuation.resume(returning: video) }
                else { continuation.resume(throwing: (info?[PHImageErrorKey] as? Error) ?? ExplorerError("Photos could not supply this video.")) }
            }
        }
    }

    static func imageSection(_ properties: [CFString: Any]) -> InfoSection {
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let gps = properties[kCGImagePropertyGPSDictionary] as? [CFString: Any] ?? [:]
        var location: String?
        if let latitude = number(gps[kCGImagePropertyGPSLatitude]), let longitude = number(gps[kCGImagePropertyGPSLongitude]) {
            let south = (gps[kCGImagePropertyGPSLatitudeRef] as? String) == "S"
            let west = (gps[kCGImagePropertyGPSLongitudeRef] as? String) == "W"
            location = coordinates(south ? -latitude : latitude, west ? -longitude : longitude)
        }
        return InfoSection(title: "Image", rows: rows([
            ("Dimensions", dimensions(number(properties[kCGImagePropertyPixelWidth]), number(properties[kCGImagePropertyPixelHeight]))),
            ("Camera", camera(make: tiff[kCGImagePropertyTIFFMake] as? String, model: tiff[kCGImagePropertyTIFFModel] as? String)),
            ("Lens", exif[kCGImagePropertyExifLensModel] as? String),
            ("Focal length", focalLength(number(exif[kCGImagePropertyExifFocalLength]), equivalent: number(exif[kCGImagePropertyExifFocalLenIn35mmFilm]))),
            ("Aperture", aperture(number(exif[kCGImagePropertyExifFNumber]))),
            ("Shutter speed", shutter(number(exif[kCGImagePropertyExifExposureTime]))),
            ("ISO", (exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber])?.first.map { "ISO \($0.intValue)" }),
            ("Taken", taken(exif[kCGImagePropertyExifDateTimeOriginal] as? String)),
            ("Location", location)]))
    }

    static func mediaSection(_ asset: AVAsset) async throws -> InfoSection {
        let length = try await asset.load(.duration)
        var pairs: [(String, String?)] = [("Duration", duration(length.seconds))]
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            return InfoSection(title: "Audio", rows: rows(pairs))
        }
        let (natural, transform, rate) = try await track.load(.naturalSize, .preferredTransform, .nominalFrameRate)
        let shown = CGRect(origin: .zero, size: natural).applying(transform)
        pairs.append(("Dimensions", dimensions(Double(abs(shown.width)), Double(abs(shown.height)))))
        if rate > 0 { pairs.append(("Frame rate", trimmed(Double(rate)) + " fps")) }
        return InfoSection(title: "Video", rows: rows(pairs))
    }

    // Formatting helpers. Missing values leave their row out.
    static func rows(_ pairs: [(String, String?)]) -> [InfoRow] {
        pairs.compactMap { label, value in
            guard let value, !value.isEmpty else { return nil }
            return InfoRow(label: label, value: value)
        }
    }
    private static func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }
    static func kind(_ url: URL) -> String? { UTType(filenameExtension: url.pathExtension)?.localizedDescription }
    static func size(_ bytes: Int64?) -> String? {
        guard let bytes else { return nil }
        if bytes < 1000 { return bytes == 1 ? "1 byte" : "\(bytes) bytes" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) + " (" + bytes.formatted() + " bytes)"
    }
    static func date(_ date: Date?) -> String? { date?.formatted(date: .abbreviated, time: .shortened) }
    static func dimensions(_ width: Double?, _ height: Double?) -> String? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        return "\(Int(width.rounded())) × \(Int(height.rounded()))"
    }
    static func camera(make: String?, model: String?) -> String? {
        let make = make?.trimmingCharacters(in: .whitespaces) ?? ""
        let model = model?.trimmingCharacters(in: .whitespaces) ?? ""
        if model.isEmpty { return make.isEmpty ? nil : make }
        if make.isEmpty || model.lowercased().hasPrefix(make.lowercased()) { return model }
        return make + " " + model
    }
    static func focalLength(_ millimetres: Double?, equivalent: Double?) -> String? {
        guard let millimetres, millimetres > 0 else { return nil }
        var text = trimmed(millimetres) + " mm"
        if let equivalent, equivalent > 0 { text += " (\(Int(equivalent.rounded())) mm equivalent)" }
        return text
    }
    static func aperture(_ number: Double?) -> String? {
        guard let number, number > 0 else { return nil }
        return "ƒ/" + trimmed(number)
    }
    static func shutter(_ seconds: Double?) -> String? {
        guard let seconds, seconds > 0 else { return nil }
        if seconds >= 1 { return trimmed(seconds) + " s" }
        return "1/\(Int((1 / seconds).rounded())) s"
    }
    static func trimmed(_ value: Double) -> String {
        let rounded = (value * 10).rounded() / 10
        return rounded == rounded.rounded() ? String(Int(rounded)) : String(format: "%.1f", rounded)
    }
    static func coordinates(_ latitude: Double, _ longitude: Double) -> String {
        String(format: "%.5f° %@, %.5f° %@", abs(latitude), latitude < 0 ? "S" : "N", abs(longitude), longitude < 0 ? "W" : "E")
    }
    static func taken(_ exif: String?) -> String? {
        guard let exif, !exif.isEmpty else { return nil }
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyy:MM:dd HH:mm:ss"
        guard let date = parser.date(from: exif) else { return exif }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
    static func duration(_ seconds: Double) -> String? {
        guard seconds.isFinite, seconds > 0 else { return nil }
        let total = Int(seconds.rounded())
        let hours = total / 3600, minutes = (total % 3600) / 60, rest = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }
}
