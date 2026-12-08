import Foundation

/// The Windows NewExplorer Companion that ships inside the IPA (CI puts `newexplorer-companion.exe` next to the
/// app's executable). Over the USB cable the phone can hand it to an older Companion on the PC.
struct CompanionBundle: Sendable, Equatable {
    static let fileName = "newexplorer-companion"
    static let markerPrefix = "NewExplorerCompanion/"

    let url: URL
    let version: String

    /// The Companion in this app, checked once: a 64-bit Windows program with a version marker.
    static let bundled: CompanionBundle? = load(from: Bundle.main.url(forResource: fileName, withExtension: "exe"))

    static func load(from url: URL?) -> CompanionBundle? {
        guard let url, let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              isWindowsExe(data), let version = version(inExe: data) else { return nil }
        return CompanionBundle(url: url, version: version)
    }

    /// "MZ" header whose PE header is for x86-64, like the check the Companion makes before installing.
    static func isWindowsExe(_ data: Data) -> Bool {
        let bytes = [UInt8](data.prefix(4096))
        guard bytes.count >= 0x40, bytes[0] == 0x4D, bytes[1] == 0x5A else { return false }
        let peOffset = Int(bytes[0x3C]) | Int(bytes[0x3D]) << 8 | Int(bytes[0x3E]) << 16 | Int(bytes[0x3F]) << 24
        guard peOffset >= 0x40, peOffset + 6 <= bytes.count else { return false }
        guard bytes[peOffset] == 0x50, bytes[peOffset + 1] == 0x45, bytes[peOffset + 2] == 0, bytes[peOffset + 3] == 0 else {
            return false
        }
        let machine = Int(bytes[peOffset + 4]) | Int(bytes[peOffset + 5]) << 8
        return machine == 0x8664
    }

    /// The version in the Companion's "NewExplorerCompanion/<version>" marker.
    static func version(inExe data: Data) -> String? {
        let marker = Data(markerPrefix.utf8)
        var searchStart = data.startIndex
        while let found = data.range(of: marker, in: searchStart..<data.endIndex) {
            var end = found.upperBound
            while end < data.endIndex, data[end] == UInt8(ascii: ".") || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(data[end]) {
                end += 1
            }
            if let text = String(data: data[found.upperBound..<end], encoding: .ascii), numbers(text) != nil {
                return text
            }
            searchStart = found.upperBound
        }
        return nil
    }

    /// True when `candidate` is a higher "1.0.41"-style version than `current`; false when either isn't one.
    static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard let a = numbers(candidate), let b = numbers(current) else { return false }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    private static func numbers(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts.count <= 4 else { return nil }
        var result: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 9, part.allSatisfy(\.isASCII), let n = Int(part), n >= 0 else { return nil }
            result.append(n)
        }
        return result
    }
}
