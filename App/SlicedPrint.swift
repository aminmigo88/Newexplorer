import Foundation
import ImageIO
import UIKit
import ZIPFoundation

/// 3MF files from slicers. Bambu Studio and OrcaSlicer keep a picture of each plate in them (PrusaSlicer and
/// Cura a single thumbnail), and a sliced Bambu file (`.gcode.3mf`) holds the G-code of each plate.
enum SlicedThreeMF {
    struct Opened {
        let plates: [Int]
        let first: GCodeFileLoader.Loaded
    }

    static let maxPictureBytes: UInt64 = 20 * 1024 * 1024

    static func isSlicedName(_ name: String) -> Bool {
        name.lowercased().hasSuffix(".gcode.3mf")
    }

    /// Plate numbers that have G-code (`Metadata/plate_<n>.gcode`), lowest first.
    static func plates(_ url: URL) -> [Int] {
        guard let archive = openArchive(url) else { return [] }
        return plates(in: archive)
    }

    static func plates(in archive: Archive) -> [Int] {
        var found = Set<Int>()
        for entry in archive where entry.type == .file {
            if let plate = number(in: entry.path, prefix: "Metadata/plate_", suffix: ".gcode") { found.insert(plate) }
        }
        return found.sorted()
    }

    /// The plates and the first plate's G-code; nil when the file has no G-code.
    static func open(_ url: URL) throws -> Opened? {
        let archive: Archive
        do { archive = try Archive(url: url, accessMode: .read) } catch { throw ExplorerError("This 3MF file can’t be opened.") }
        let list = Self.plates(in: archive)
        guard let first = list.first else { return nil }
        return Opened(plates: list, first: try loadPlate(archive, plate: first))
    }

    static func loadPlate(_ url: URL, plate: Int) throws -> GCodeFileLoader.Loaded {
        let archive: Archive
        do { archive = try Archive(url: url, accessMode: .read) } catch { throw ExplorerError("This 3MF file can’t be opened.") }
        return try loadPlate(archive, plate: plate)
    }

    /// Reads a plate's G-code in pieces straight from the ZIP, so a big print never sits in memory as text.
    private static func loadPlate(_ archive: Archive, plate: Int) throws -> GCodeFileLoader.Loaded {
        guard let entry = entry(in: archive, path: "Metadata/plate_\(plate).gcode") else {
            throw ExplorerError("Plate \(plate) has no G-code in this file.")
        }
        var stream = GCodeStream()
        do {
            _ = try archive.extract(entry, consumer: { chunk in stream.feed(chunk) })
        } catch {
            throw ExplorerError("The G-code of plate \(plate) can’t be read.")
        }
        return try stream.finish()
    }

    /// The slicer's picture of the (first) plate, scaled down to `maxPixels`; nil when there is none.
    static func embeddedPicture(_ url: URL, maxPixels: CGFloat) -> UIImage? {
        guard let archive = openArchive(url) else { return nil }
        // ZIPFoundation's Entry, not the app's file-list Entry.
        var best: (rank: Int, entry: ZIPFoundation.Entry)?
        for entry in archive where entry.type == .file && entry.uncompressedSize <= maxPictureBytes {
            guard let rank = pictureRank(entry.path) else { continue }
            if best == nil || rank < best!.rank { best = (rank, entry) }
        }
        guard let entry = best?.entry else { return nil }
        var data = Data()
        do {
            _ = try archive.extract(entry, consumer: { data.append($0) })
        } catch {
            return nil
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(16, maxPixels),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }

    /// Lower is better: the first plate's picture, then a package thumbnail, then any other plate.
    /// Bambu's `pick_<n>.png` (object colors for picking) and `top_<n>.png` are not pictures of the print.
    static func pictureRank(_ rawPath: String) -> Int? {
        let path = rawPath.hasPrefix("/") ? String(rawPath.dropFirst()) : rawPath
        switch path.lowercased() {
        case "metadata/plate_1.png": return 0
        case "metadata/thumbnail.png": return 1
        case "metadata/plate_1_small.png": return 2
        case "auxiliaries/.thumbnails/thumbnail_middle.png": return 1_000_001
        case "auxiliaries/.thumbnails/thumbnail_3mf.png": return 1_000_002
        default:
            if let plate = number(in: path, prefix: "Metadata/plate_", suffix: ".png") { return 2 + plate }
            return nil
        }
    }

    private static func entry(in archive: Archive, path: String) -> ZIPFoundation.Entry? {
        archive[path] ?? archive["/" + path]
    }

    /// The throwing initializer; the failable one is deprecated in ZIPFoundation.
    private static func openArchive(_ url: URL) -> Archive? {
        let archive: Archive
        do { archive = try Archive(url: url, accessMode: .read) } catch { return nil }
        return archive
    }

    /// `n` from `<prefix><n><suffix>` (letter case ignored, a leading "/" allowed).
    private static func number(in rawPath: String, prefix: String, suffix: String) -> Int? {
        let path = (rawPath.hasPrefix("/") ? String(rawPath.dropFirst()) : rawPath).lowercased()
        let lowerPrefix = prefix.lowercased()
        let lowerSuffix = suffix.lowercased()
        guard path.hasPrefix(lowerPrefix), path.hasSuffix(lowerSuffix),
              path.count > lowerPrefix.count + lowerSuffix.count else { return nil }
        let digits = path.dropFirst(lowerPrefix.count).dropLast(lowerSuffix.count)
        guard digits.count <= 4, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(digits)
    }
}
