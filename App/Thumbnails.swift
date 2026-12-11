import SwiftUI
import QuickLookThumbnailing
import UniformTypeIdentifiers

struct FileTypeStyle: Equatable {
    let symbol: String
    let badgeSymbol: String
    let tag: String?
    let color: Color
}

// An icon for each kind of file, shown until a thumbnail is ready and wherever there is none.
enum FileIcon {
    static func symbol(for name: String, isFolder: Bool) -> String {
        if isFolder { return "folder.fill" }
        if ArchiveTools.isBrowsable(name) || name.lowercased().hasSuffix(".7z") { return "archivebox" }
        if SCADDocument.handles(name) || Model3DFile.handles(name) { return "cube.transparent" }
        if let type = UTType(filenameExtension: (name as NSString).pathExtension) {
            if type.conforms(to: .image) { return "photo" }
            if type.conforms(to: .audiovisualContent) && !type.conforms(to: .audio) { return "film" }
            if type.conforms(to: .audio) { return "music.note" }
            if type.conforms(to: .pdf) { return "doc.richtext" }
            if type.conforms(to: .presentation) { return "rectangle.on.rectangle" }
            if type.conforms(to: .spreadsheet) { return "tablecells" }
            if type.conforms(to: .archive) { return "archivebox" }
            if type.conforms(to: .sourceCode) || type.conforms(to: .script) || type.conforms(to: .json) || type.conforms(to: .xml) {
                return "chevron.left.forwardslash.chevron.right"
            }
            if type.conforms(to: .text) || type.conforms(to: .compositeContent) { return "doc.text" }
        }
        if PlainTextFile.handles(name) {
            return PlainTextFile.isMonospaced(name) ? "chevron.left.forwardslash.chevron.right" : "doc.text"
        }
        return "doc"
    }

    static func style(for name: String, isFolder: Bool) -> FileTypeStyle {
        if isFolder {
            return FileTypeStyle(symbol: "folder.fill", badgeSymbol: "folder.fill", tag: nil, color: .teal)
        }
        let lower = name.lowercased()
        let ext = (lower as NSString).pathExtension
        func shortTag(_ fallback: String? = nil) -> String? {
            if ext.isEmpty { return fallback }
            if ext == "jpeg" { return "JPG" }
            if ext == "markdown" { return "MD" }
            if ext == "gcode" { return "GCODE" }
            if ext == "swift" { return "SWFT" }
            if ext == "dockerfile" { return "DOCK" }
            return String(ext.prefix(4)).uppercased()
        }

        if MarkdownDocument.handles(name) {
            return FileTypeStyle(symbol: "doc.richtext.fill", badgeSymbol: "doc.richtext.fill", tag: "MD", color: .indigo)
        }
        if SCADDocument.handles(name) {
            return FileTypeStyle(symbol: "cube.transparent.fill", badgeSymbol: "cube.fill", tag: "SCAD", color: .mint)
        }
        if CADReader.handles(name) {
            return FileTypeStyle(symbol: "cube.fill", badgeSymbol: "cube.fill", tag: shortTag("CAD"), color: .cyan)
        }
        if Model3DFile.handles(name) {
            return FileTypeStyle(symbol: "cube.transparent", badgeSymbol: "cube.fill", tag: shortTag("3D"), color: .blue)
        }
        if DXFDrawing.handles(name) {
            return FileTypeStyle(symbol: "ruler.fill", badgeSymbol: "ruler.fill", tag: "DXF", color: .teal)
        }
        if ["gcode", "gco", "g", "nc", "cnc", "tap", "mpf"].contains(ext) {
            return FileTypeStyle(symbol: "gearshape.2.fill", badgeSymbol: "gearshape.fill", tag: shortTag("CNC"), color: .orange)
        }
        if ArchiveTools.isBrowsable(name) || ["7z", "gz", "bz2", "xz", "zst"].contains(ext) {
            let tag = lower.hasSuffix(".tar.gz") ? "TGZ" : shortTag("ARC")
            return FileTypeStyle(symbol: "archivebox.fill", badgeSymbol: "archivebox.fill", tag: tag, color: .brown)
        }
        if ext == "pdf" {
            return FileTypeStyle(symbol: "doc.richtext.fill", badgeSymbol: "doc.richtext.fill", tag: "PDF", color: .red)
        }
        if ["csv", "tsv", "xls", "xlsx", "numbers"].contains(ext) {
            return FileTypeStyle(symbol: "tablecells.fill", badgeSymbol: "tablecells.fill", tag: shortTag("XLS"), color: .green)
        }
        if ["ppt", "pptx", "key"].contains(ext) {
            return FileTypeStyle(symbol: "play.rectangle.fill", badgeSymbol: "play.rectangle.fill", tag: shortTag("PPT"), color: .orange)
        }
        if ["doc", "docx", "pages", "rtf", "rtfd"].contains(ext) {
            return FileTypeStyle(symbol: "doc.text.fill", badgeSymbol: "doc.text.fill", tag: shortTag("DOC"), color: .blue)
        }
        if ["json", "jsonl", "ndjson", "geojson", "yaml", "yml", "toml", "ini", "cfg", "conf", "config", "env", "plist", "xml", "properties"].contains(ext)
            || lower == ".env" || lower == ".gitignore" || lower == ".editorconfig" {
            return FileTypeStyle(symbol: "slider.horizontal.3", badgeSymbol: "slider.horizontal.3", tag: shortTag("CFG"), color: .indigo)
        }
        if ["sh", "bash", "zsh", "fish", "ps1", "bat", "cmd"].contains(ext) {
            return FileTypeStyle(symbol: "terminal.fill", badgeSymbol: "terminal.fill", tag: shortTag("SH"), color: .green)
        }
        if ["ipa", "dmg", "pkg", "deb", "exe", "msi"].contains(ext) {
            return FileTypeStyle(symbol: "shippingbox.fill", badgeSymbol: "shippingbox.fill", tag: shortTag("APP"), color: .orange)
        }

        if let type = UTType(filenameExtension: ext) {
            if type.conforms(to: .image) {
                return FileTypeStyle(symbol: "photo.fill", badgeSymbol: "photo.fill", tag: shortTag("IMG"), color: .blue)
            }
            if type.conforms(to: .audiovisualContent) && !type.conforms(to: .audio) {
                return FileTypeStyle(symbol: "film.fill", badgeSymbol: "play.fill", tag: shortTag("VID"), color: .purple)
            }
            if type.conforms(to: .audio) {
                return FileTypeStyle(symbol: "music.note", badgeSymbol: "music.note", tag: shortTag("AUD"), color: .pink)
            }
            if type.conforms(to: .pdf) {
                return FileTypeStyle(symbol: "doc.richtext.fill", badgeSymbol: "doc.richtext.fill", tag: "PDF", color: .red)
            }
            if type.conforms(to: .presentation) {
                return FileTypeStyle(symbol: "play.rectangle.fill", badgeSymbol: "play.rectangle.fill", tag: shortTag("PPT"), color: .orange)
            }
            if type.conforms(to: .spreadsheet) {
                return FileTypeStyle(symbol: "tablecells.fill", badgeSymbol: "tablecells.fill", tag: shortTag("XLS"), color: .green)
            }
            if type.conforms(to: .archive) {
                return FileTypeStyle(symbol: "archivebox.fill", badgeSymbol: "archivebox.fill", tag: shortTag("ZIP"), color: .brown)
            }
            if type.conforms(to: .sourceCode) || type.conforms(to: .script) || type.conforms(to: .html) {
                return FileTypeStyle(symbol: "chevron.left.forwardslash.chevron.right", badgeSymbol: "chevron.left.forwardslash.chevron.right", tag: shortTag("CODE"), color: .purple)
            }
            if type.conforms(to: .text) || type.conforms(to: .compositeContent) {
                return FileTypeStyle(symbol: "doc.text.fill", badgeSymbol: "doc.text.fill", tag: shortTag("TXT"), color: .gray)
            }
        }
        if PlainTextFile.handles(name) {
            if PlainTextFile.isMonospaced(name) {
                let fallback = lower == "makefile" ? "MAKE" : (lower == "dockerfile" ? "DOCK" : "CODE")
                return FileTypeStyle(symbol: "chevron.left.forwardslash.chevron.right", badgeSymbol: "chevron.left.forwardslash.chevron.right", tag: shortTag(fallback), color: .purple)
            }
            return FileTypeStyle(symbol: "doc.text.fill", badgeSymbol: "doc.text.fill", tag: shortTag("TXT"), color: .gray)
        }
        return FileTypeStyle(symbol: "doc.fill", badgeSymbol: "doc.fill", tag: shortTag(nil), color: .secondary)
    }

    // Photos, videos, PDFs, DXF drawings and 3D models get a thumbnail; other files keep their type icon.
    static func hasThumbnail(_ name: String) -> Bool {
        if DXFDrawing.handles(name) || Model3DThumbnail.handles(name) { return true }
        guard let type = UTType(filenameExtension: (name as NSString).pathExtension) else { return false }
        return type.conforms(to: .image) || type.conforms(to: .pdf)
            || (type.conforms(to: .audiovisualContent) && !type.conforms(to: .audio))
    }
}

// Styled 36x36 icon card shown whenever a file has no thumbnail preview.
struct FileTypeIconView: View {
    let style: FileTypeStyle
    let isFolder: Bool
    // The icon's side in points: list rows use Thumbnail.rowSide, the grid Thumbnail.gridSide.
    var side: CGFloat = Thumbnail.rowSide

    private var zoom: CGFloat { side / 36 }
    var body: some View {
        if isFolder {
            Image(systemName: style.symbol)
                .font(.system(size: 22 * zoom))
                .foregroundStyle(style.color)
                .frame(width: side, height: side)
        } else {
            VStack(spacing: 1) {
                Spacer(minLength: 0)
                Image(systemName: style.symbol)
                    .font(.system(size: (style.tag == nil ? 16 : 13) * zoom, weight: .semibold))
                    .foregroundStyle(style.color)
                Spacer(minLength: 0)
                if let tag = style.tag {
                    Text(tag)
                        .font(.system(size: 7.5 * min(zoom, 1.6), weight: .bold, design: .rounded))
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 1.5)
                        .padding(.horizontal, 2)
                        .background(style.color)
                }
            }
            .frame(width: side, height: side)
            .background(style.color.opacity(0.13), in: Thumbnail.shape(side))
            .clipShape(Thumbnail.shape(side))
            .overlay(Thumbnail.shape(side).stroke(style.color.opacity(0.28), lineWidth: 0.75))
        }
    }
}

// Thumbnail sizes and their rounded corners, shared by files and photos.
enum Thumbnail {
    static let rowSide: CGFloat = 44
    static let gridSide: CGFloat = 96
    static func shape(_ side: CGFloat) -> RoundedRectangle {
        RoundedRectangle(cornerRadius: (side * 0.22).rounded(), style: .continuous)
    }
    // Pictures are made at the size shown, so a grid picture isn't a stretched list picture.
    static func cacheKey(_ key: String, side: CGFloat) -> String { key + "|" + String(Int(side)) }
}

// Tiny high-contrast corner type badge overlaid on the bottom-right of thumbnail previews.
struct PreviewTypeBadge: View {
    let symbol: String
    let color: Color

    /// How far in from the picture's bottom-right corner the badge sits, so the picture's rounded corner
    /// (which also clips the zoom into the viewer) never cuts it.
    static func inset(side: CGFloat) -> CGFloat { max(3, (side * 0.08).rounded()) }

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 8, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 15, height: 15)
            .background(color, in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(.systemBackground), lineWidth: 1.25))
            .shadow(color: .black.opacity(0.22), radius: 1, y: 0.5)
    }
}

// Thumbnails made once per file version and kept while the app runs.
@MainActor
final class ThumbnailCache {
    static let shared = ThumbnailCache()
    private let images = NSCache<NSString, UIImage>()
    // Files a PC said it has no thumbnail for, so their rows don't ask again.
    private var missing = Set<String>()
    private init() { images.countLimit = 600 }
    func image(_ key: String) -> UIImage? { images.object(forKey: key as NSString) }
    func store(_ image: UIImage, _ key: String) { images.setObject(image, forKey: key as NSString) }
    func isMissing(_ key: String) -> Bool { missing.contains(key) }
    func markMissing(_ key: String) {
        if missing.count >= 5000 { missing.removeAll() }
        missing.insert(key)
    }
}

// A file in a NewExplorer Companion folder on a PC; the PC makes its thumbnail.
struct RemoteThumbnailSource: Sendable {
    let session: WebDAVSession
    let path: String
}

enum RemoteThumbnailResult: Sendable {
    case image(Data)
    case missing
    case failed
}

// At most three thumbnail requests to a PC at a time, so a long folder doesn't crowd out browsing.
actor RemoteThumbnailGate {
    static let shared = RemoteThumbnailGate()
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func run(_ body: @Sendable () async -> RemoteThumbnailResult) async -> RemoteThumbnailResult {
        if active >= 3 {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            active += 1
        }
        defer {
            if !waiters.isEmpty {
                waiters.removeFirst().resume()
            } else {
                active = max(0, active - 1)
            }
        }
        guard !Task.isCancelled else { return .failed }
        return await body()
    }
}

private actor DXFThumbnailGate {
    static let shared = DXFThumbnailGate()
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if active < 2 {
            active += 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if !waiters.isEmpty {
            waiters.removeFirst().resume()
        } else {
            active = max(0, active - 1)
        }
    }
}

// A QuickLook thumbnail for a photo, video or PDF on this iPhone, otherwise a color-coded icon for its type.
// When a preview thumbnail is shown, a tiny file-type badge sits on its bottom-right corner.
// Files still in iCloud keep their icon, so listing a folder never downloads them.
// In a NewExplorer Companion folder on a PC, the PC sends the thumbnail Windows shows for the file.
struct FileThumbnail: View {
    let row: Entry
    let url: URL?
    var remote: RemoteThumbnailSource? = nil
    var side: CGFloat = Thumbnail.rowSide
    @Environment(\.displayScale) private var scale
    @Environment(\.colorScheme) private var scheme
    @State private var picture: UIImage?

    private var style: FileTypeStyle { FileIcon.style(for: row.name, isFolder: row.isFolder) }

    private var key: String? {
        guard !row.isFolder, !row.inCloud, FileIcon.hasThumbnail(row.name) else { return nil }
        let stamp = "|" + String(row.date?.timeIntervalSince1970 ?? 0) + "|" + String(row.bytes ?? -1)
        if let remote { return Thumbnail.cacheKey("remote|" + remote.session.baseURLString + "|" + remote.path + stamp, side: side) }
        guard let url else { return nil }
        let version = url.path + stamp
        // Drawings and 3D models are rendered in light or dark mode colors.
        return Thumbnail.cacheKey((DXFDrawing.handles(row.name) || Model3DThumbnail.handles(row.name))
            ? version + (scheme == .dark ? "|dark" : "|light")
            : version, side: side)
    }
    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if let picture {
                Image(uiImage: picture)
                    .resizable()
                    .scaledToFill()
                    .frame(width: side, height: side)
                    .clipShape(Thumbnail.shape(side))
                    .transition(.opacity)
                PreviewTypeBadge(symbol: style.badgeSymbol, color: style.color)
                    .offset(x: -PreviewTypeBadge.inset(side: side), y: -PreviewTypeBadge.inset(side: side))
            } else {
                FileTypeIconView(style: style, isFolder: row.isFolder, side: side)
            }
        }
        .frame(width: side, height: side)
        .animation(.easeOut(duration: 0.2), value: picture != nil)
        .task(id: key) { await load() }
    }
    private func load() async {
        guard let key else { picture = nil; return }
        if let cached = ThumbnailCache.shared.image(key) { picture = cached; return }
        picture = nil
        if let remote {
            guard !ThumbnailCache.shared.isMissing(key) else { return }
            let pixels = Int((side * scale).rounded())
            let result = await RemoteThumbnailGate.shared.run {
                do {
                    guard let data = try await remote.session.thumbnail(atPath: remote.path, pixels: pixels) else { return .missing }
                    return .image(data)
                } catch {
                    return .failed
                }
            }
            switch result {
            case .image(let data):
                guard let made = UIImage(data: data) else {
                    ThumbnailCache.shared.markMissing(key)
                    return
                }
                ThumbnailCache.shared.store(made, key)
                if !Task.isCancelled { picture = made }
            case .missing:
                ThumbnailCache.shared.markMissing(key)
            case .failed:
                break
            }
            return
        }
        guard let url else { return }
        if DXFDrawing.handles(row.name) {
            // Very large drawings keep their icon rather than being read for a thumbnail.
            guard (row.bytes ?? 0) <= 20_000_000 else { return }
            let side = self.side * scale
            let dark = scheme == .dark
            await DXFThumbnailGate.shared.acquire()
            defer { Task { await DXFThumbnailGate.shared.release() } }
            guard !Task.isCancelled else { return }
            guard let made = await Task.detached(priority: .utility, operation: {
                DXFThumbnail.image(url, side: side, dark: dark)
            }).value else { return }
            ThumbnailCache.shared.store(made, key)
            if !Task.isCancelled { picture = made }
            return
        }
        if Model3DThumbnail.handles(row.name) {
            // A 3MF file with the slicer's own picture of the plate (Bambu Studio, OrcaSlicer, PrusaSlicer) shows that
            // picture at any size; other models are drawn from their mesh up to 30 MB.
            let bytes = row.bytes ?? 0
            let isThreeMF = (row.name as NSString).pathExtension.lowercased() == "3mf"
            guard bytes <= 30_000_000 || isThreeMF else { return }
            let side = max(72, self.side * scale)
            let dark = scheme == .dark
            let made = await Model3DThumbnailGate.shared.run {
                await Task.detached(priority: .utility) { () -> UIImage? in
                    if isThreeMF, let picture = SlicedThreeMF.embeddedPicture(url, maxPixels: side) { return picture }
                    guard bytes <= 30_000_000 else { return nil }
                    return Model3DThumbnail.image(url, side: side, dark: dark)
                }.value
            }
            guard let made, !Task.isCancelled else { return }
            ThumbnailCache.shared.store(made, key)
            picture = made
            return
        }
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: side, height: side), scale: scale,
                                                   representationTypes: .thumbnail)
        guard let made = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request) else { return }
        ThumbnailCache.shared.store(made.uiImage, key)
        if !Task.isCancelled { picture = made.uiImage }
    }
}
