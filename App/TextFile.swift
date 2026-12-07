import Foundation
import CryptoKit
import Darwin
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum PlainTextEncoding: Equatable {
    case utf8
    case utf8BOM
    case utf16LE
    case utf16BE
    case isoLatin1

    var label: String {
        switch self {
        case .utf8: return "UTF-8"
        case .utf8BOM: return "UTF-8 BOM"
        case .utf16LE: return "UTF-16 LE"
        case .utf16BE: return "UTF-16 BE"
        case .isoLatin1: return "Latin-1"
        }
    }
}

enum LineEnding: String, Equatable {
    case lf = "\n"
    case crlf = "\r\n"
    case cr = "\r"

    var label: String {
        switch self {
        case .lf: return "LF"
        case .crlf: return "CRLF"
        case .cr: return "CR"
        }
    }
}

private struct TextFileVersion: Equatable {
    let device: dev_t
    let inode: ino_t
    let birthSeconds: Int
    let birthNanoseconds: Int
    let digest: Data

    init(_ info: stat, bytes: Data) {
        device = info.st_dev
        inode = info.st_ino
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanoseconds = info.st_birthtimespec.tv_nsec
        digest = Data(SHA256.hash(data: bytes))
    }
}

struct PlainTextDocument: Equatable {
    fileprivate var version: TextFileVersion? = nil
    var text: String
    var encoding: PlainTextEncoding
    var lineEnding: LineEnding

    var lineCount: Int {
        guard !text.isEmpty else { return 1 }
        var count = 1
        for byte in text.utf8 where byte == 0x0A { count += 1 }
        return count
    }
}

enum PlainTextFile {
    static let maxBytes = 10 * 1024 * 1024

    private static let viewerExcludedExtensions: Set<String> = [
        "pdf", "rtf", "rtfd", "html", "htm", "svg",
        "doc", "docx", "xls", "xlsx", "ppt", "pptx",
        "pages", "numbers", "key", "7z"
    ]

    private static let editableRenderedExtensions: Set<String> = [
        "html", "htm", "svg", "scad"
    ]

    private static let textExtensions: Set<String> = [
        "txt", "text", "md", "markdown", "mdown", "mkd", "mkdn", "rst", "log",
        "cfg", "conf", "config", "ini", "toml", "yaml", "yml", "env", "properties",
        "json", "jsonl", "ndjson", "geojson", "xml", "plist", "csv", "tsv",
        "gcode", "gco", "g", "nc", "cnc", "tap", "mpf",
        "sql", "sh", "bash", "zsh", "fish", "ps1", "bat", "cmd",
        "py", "js", "mjs", "cjs", "ts", "tsx", "jsx", "swift",
        "c", "h", "cpp", "hpp", "cc", "cxx", "m", "mm",
        "rs", "go", "java", "kt", "kts", "rb", "php", "lua", "pl", "r",
        "css", "scss", "less", "cmake", "gradle", "podspec"
    ]

    private static let exactNames: Set<String> = [
        "makefile", "dockerfile", "readme", "license", "copying", "authors", "changelog",
        ".gitignore", ".gitattributes", ".editorconfig", ".clang-format", ".env"
    ]

    static func handles(_ name: String) -> Bool {
        if DXFDrawing.handles(name) || Model3DFile.handles(name) || SCADDocument.handles(name) || ArchiveTools.isBrowsable(name) { return false }
        let lower = name.lowercased()
        if exactNames.contains(lower) { return true }
        let ext = (lower as NSString).pathExtension
        guard !ext.isEmpty else { return false }
        if viewerExcludedExtensions.contains(ext) { return false }
        if textExtensions.contains(ext) { return true }
        guard let type = UTType(filenameExtension: ext), !type.isDynamic else { return false }
        return type.conforms(to: .plainText) || type.conforms(to: .sourceCode)
            || type.conforms(to: .script) || type.conforms(to: .json) || type.conforms(to: .xml)
    }

    static func canEdit(_ name: String) -> Bool {
        if handles(name) { return true }
        let ext = (name as NSString).pathExtension.lowercased()
        return editableRenderedExtensions.contains(ext)
    }

    static func isMonospaced(_ name: String) -> Bool {
        let lower = name.lowercased()
        if exactNames.contains(lower) { return lower != "readme" && lower != "authors" && lower != "changelog" }
        let ext = (lower as NSString).pathExtension
        return !["txt", "text", "md", "markdown", "mdown", "mkd", "mkdn", "rst"].contains(ext)
    }

    static func load(_ url: URL) throws -> PlainTextDocument {
        try Files.read(url) { item in
            let (bytes, version) = try readVersion(item)
            var document = try decode(bytes)
            document.version = version
            return document
        }
    }

    // Read identity and exact bytes from the same open file, including its original BOM.
    private static func readVersion(_ url: URL) throws -> (Data, TextFileVersion) {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw POSIXError(.EIO) }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw ExplorerError("Only regular text files can be edited.")
        }
        guard info.st_size <= maxBytes else { throw ExplorerError("This file exceeds the 10 MB editor limit.") }
        var bytes = Data()
        while let chunk = try handle.read(upToCount: min(256 * 1024, maxBytes + 1 - bytes.count)), !chunk.isEmpty {
            bytes.append(chunk)
            guard bytes.count <= maxBytes else { throw ExplorerError("This file exceeds the 10 MB editor limit.") }
        }
        return (bytes, TextFileVersion(info, bytes: bytes))
    }

    static func decode(_ data: Data) throws -> PlainTextDocument {
        if data.isEmpty {
            return PlainTextDocument(text: "", encoding: .utf8, lineEnding: .lf)
        }
        if data.starts(with: Data("bplist00".utf8)) {
            throw ExplorerError("This file contains binary data and can’t be edited as plain text.")
        }
        let raw: String
        let encoding: PlainTextEncoding
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            let body = data.dropFirst(3)
            guard !body.contains(0), let decoded = String(data: body, encoding: .utf8) else {
                throw ExplorerError("This file contains binary data and can’t be edited as plain text.")
            }
            raw = decoded
            encoding = .utf8BOM
        } else if data.starts(with: [0xFF, 0xFE]) {
            let body = Data(data.dropFirst(2))
            guard body.count.isMultiple(of: 2), let decoded = String(data: body, encoding: .utf16LittleEndian),
                  !decoded.utf16.contains(0) else {
                throw ExplorerError("This file contains binary data and can’t be edited as plain text.")
            }
            raw = decoded
            encoding = .utf16LE
        } else if data.starts(with: [0xFE, 0xFF]) {
            let body = Data(data.dropFirst(2))
            guard body.count.isMultiple(of: 2), let decoded = String(data: body, encoding: .utf16BigEndian),
                  !decoded.utf16.contains(0) else {
                throw ExplorerError("This file contains binary data and can’t be edited as plain text.")
            }
            raw = decoded
            encoding = .utf16BE
        } else {
            guard !data.contains(0) else {
                throw ExplorerError("This file contains binary data and can’t be edited as plain text.")
            }
            if let decoded = String(data: data, encoding: .utf8) {
                raw = decoded
                encoding = .utf8
            } else if let decoded = String(data: data, encoding: .isoLatin1) {
                raw = decoded
                encoding = .isoLatin1
            } else {
                throw ExplorerError("This file’s text encoding could not be read.")
            }
        }
        let ending = detectLineEnding(in: raw)
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return PlainTextDocument(text: normalized, encoding: encoding, lineEnding: ending)
    }

    private static func detectLineEnding(in text: String) -> LineEnding {
        var crlf = 0, lf = 0, cr = 0
        let scalars = Array(text.unicodeScalars)
        var i = 0
        while i < scalars.count {
            if scalars[i] == "\r" {
                if i + 1 < scalars.count, scalars[i + 1] == "\n" {
                    crlf += 1
                    i += 2
                    continue
                }
                cr += 1
            } else if scalars[i] == "\n" {
                lf += 1
            }
            i += 1
        }
        if crlf > lf && crlf >= cr && crlf > 0 { return .crlf }
        if cr > lf && cr > crlf { return .cr }
        return .lf
    }

    static func encode(_ text: String, for document: PlainTextDocument) throws -> (data: Data, encoding: PlainTextEncoding) {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let restored = document.lineEnding == .lf ? normalized : normalized.replacingOccurrences(of: "\n", with: document.lineEnding.rawValue)
        switch document.encoding {
        case .utf8:
            guard let data = restored.data(using: .utf8) else { throw ExplorerError("Could not encode UTF-8 text.") }
            return (data, .utf8)
        case .utf8BOM:
            guard let body = restored.data(using: .utf8) else { throw ExplorerError("Could not encode UTF-8 text.") }
            return (Data([0xEF, 0xBB, 0xBF]) + body, .utf8BOM)
        case .utf16LE:
            guard let body = restored.data(using: .utf16LittleEndian) else { throw ExplorerError("Could not encode UTF-16 text.") }
            return (Data([0xFF, 0xFE]) + body, .utf16LE)
        case .utf16BE:
            guard let body = restored.data(using: .utf16BigEndian) else { throw ExplorerError("Could not encode UTF-16 text.") }
            return (Data([0xFE, 0xFF]) + body, .utf16BE)
        case .isoLatin1:
            if let data = restored.data(using: .isoLatin1) { return (data, .isoLatin1) }
            // Characters outside Latin-1 upgrade cleanly to UTF-8 rather than failing or losing text.
            guard let utf8 = restored.data(using: .utf8) else { throw ExplorerError("Could not encode text.") }
            return (utf8, .utf8)
        }
    }

    @discardableResult
    static func save(_ text: String, to url: URL, document: PlainTextDocument) throws -> PlainTextDocument {
        let (encoded, usedEncoding) = try encode(text, for: document)
        guard encoded.count <= maxBytes else { throw ExplorerError("The edited file exceeds the 10 MB editor limit.") }
        guard let expected = document.version else { throw ExplorerError("Reopen this file before saving.") }
        let version = try Files.write(url) { target in
            let staged = target.deletingLastPathComponent().appendingPathComponent(".NX-" + UUID().uuidString)
            try encoded.write(to: staged, options: .withoutOverwriting)
            defer { try? Files.fm.removeItem(at: staged) }
            let (_, current) = try readVersion(target)
            guard current == expected else {
                throw ExplorerError("This file changed after opening. Your edits are still here. Reopen the file before saving.")
            }
            // Preserve original POSIX permissions and creation date across atomic replacement.
            var targetStat = stat()
            if lstat(target.path, &targetStat) == 0 {
                _ = Darwin.chmod(staged.path, targetStat.st_mode & 0o7777)
            }
            if let created = try? target.resourceValues(forKeys: [.creationDateKey]).creationDate {
                var attrs = URLResourceValues()
                attrs.creationDate = created
                var stagedURL = staged
                try? stagedURL.setResourceValues(attrs)
            }
            // Collect the next revision before publishing, so a successful commit has no fallible follow-up.
            let (_, next) = try readVersion(staged)
            try Task.checkCancellation()
            // Same-directory rename atomically replaces a regular file and cannot replace a directory.
            guard Darwin.rename(staged.path, target.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return next
        }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return PlainTextDocument(version: version, text: normalized, encoding: usedEncoding, lineEnding: document.lineEnding)
    }

    static func normalizedNewName(_ requested: String) throws -> String {
        let trimmed = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ExplorerError("Enter a file name.") }
        let lower = trimmed.lowercased()
        let final: String
        if trimmed.hasPrefix(".") || !(trimmed as NSString).pathExtension.isEmpty || exactNames.contains(lower) {
            final = trimmed
        } else {
            final = trimmed + ".txt"
        }
        return try safeName(final)
    }

    static func create(named requested: String, in folder: URL) throws -> URL {
        let name = try normalizedNewName(requested)
        return try Files.write(folder) { destination in
            let target = destination.appendingPathComponent(name)
            guard !Files.fm.fileExists(atPath: target.path) else {
                throw ExplorerError("That name already exists.")
            }
            let staging = destination.appendingPathComponent(".NX-" + UUID().uuidString)
            try Files.fm.createDirectory(at: staging, withIntermediateDirectories: false)
            defer { try? Files.fm.removeItem(at: staging) }
            let staged = staging.appendingPathComponent(name)
            try Data().write(to: staged, options: .atomic)
            try Files.place(staged, at: target, replacing: false)
            return target
        }
    }
}

// MARK: - Search & Syntax Highlighting

enum TextSearchEngine {
    static let maxMatches = 50_000

    static func matches(in text: String, query: String, caseSensitive: Bool) -> [NSRange] {
        guard !query.isEmpty, !text.isEmpty else { return [] }
        let ns = text as NSString
        let options: NSString.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
        var result: [NSRange] = []
        var location = 0
        let total = ns.length
        while location < total && result.count < maxMatches {
            let found = ns.range(of: query, options: options, range: NSRange(location: location, length: total - location))
            guard found.location != NSNotFound else { break }
            result.append(found)
            location = found.location + max(found.length, 1)
        }
        return result
    }

    // Returns the UTF-16 range of a 1-based line number in `text`, or nil if `line < 1`.
    static func lineRange(forLine line: Int, in text: String) -> NSRange? {
        guard line >= 1 else { return nil }
        let ns = text as NSString
        let total = ns.length
        if total == 0 { return NSRange(location: 0, length: 0) }
        var currentLine = 1
        var start = 0
        while currentLine < line && start < total {
            let nl = ns.range(of: "\n", options: [], range: NSRange(location: start, length: total - start))
            if nl.location == NSNotFound {
                return NSRange(location: total, length: 0)
            }
            start = nl.location + 1
            currentLine += 1
        }
        let nextNL = ns.range(of: "\n", options: [], range: NSRange(location: start, length: max(0, total - start)))
        let end = nextNL.location == NSNotFound ? total : nextNL.location
        return NSRange(location: start, length: max(0, end - start))
    }

    static func replaceAll(in text: String, query: String, with replacement: String, caseSensitive: Bool) -> (text: String, count: Int) {
        let ranges = matches(in: text, query: query, caseSensitive: caseSensitive)
        guard !ranges.isEmpty else { return (text, 0) }
        let mutable = NSMutableString(string: text)
        for range in ranges.reversed() {
            mutable.replaceCharacters(in: range, with: replacement)
        }
        return (mutable as String, ranges.count)
    }
}

enum TextSyntaxLanguage: Equatable {
    case none
    case scad
    case gcode
    case json
    case config
    case markdown
    case code
}

private struct SendableAttributedString: @unchecked Sendable {
    let attributed: NSAttributedString
    init(_ attributed: NSAttributedString) { self.attributed = attributed }
}

enum TextSyntaxHighlighter {
    static let maxHighlightBytes = 256 * 1024

    static func language(for filename: String) -> TextSyntaxLanguage {
        let lower = filename.lowercased()
        let ext = (lower as NSString).pathExtension
        switch ext {
        case "scad": return .scad
        case "gcode", "gco", "g", "nc", "cnc", "tap", "mpf": return .gcode
        case "json", "jsonl", "ndjson", "geojson": return .json
        case "cfg", "conf", "config", "ini", "toml", "yaml", "yml", "env", "properties": return .config
        case "md", "markdown", "mdown", "mkd", "mkdn": return .markdown
        case "swift", "py", "js", "mjs", "cjs", "ts", "tsx", "jsx", "c", "h", "cpp", "hpp", "cc", "cxx",
             "m", "mm", "rs", "go", "java", "kt", "kts", "rb", "php", "lua", "sh", "bash", "zsh", "fish",
             "sql", "css", "scss", "less", "xml", "plist", "html", "htm", "svg", "cmake", "gradle":
            return .code
        default:
            if ["makefile", "dockerfile", ".env", ".gitignore", ".editorconfig"].contains(lower) { return .config }
            return .none
        }
    }

    private static let regexCacheLock = NSLock()
    private nonisolated(unsafe) static var regexCache: [String: NSRegularExpression] = [:]

    private static func regex(_ pattern: String, options: NSRegularExpression.Options = []) -> NSRegularExpression? {
        let key = "\(options.rawValue)|\(pattern)"
        regexCacheLock.lock()
        if let hit = regexCache[key] {
            regexCacheLock.unlock()
            return hit
        }
        regexCacheLock.unlock()
        guard let built = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
        regexCacheLock.lock()
        regexCache[key] = built
        regexCacheLock.unlock()
        return built
    }

    static func highlight(_ text: String, filename: String, font: UIFont) -> NSAttributedString {
        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: UIColor.label
        ]
        let out = NSMutableAttributedString(string: text, attributes: baseAttrs)
        let lang = language(for: filename)
        guard lang != .none, !text.isEmpty, text.utf8.count <= maxHighlightBytes else { return out }
        let full = NSRange(location: 0, length: out.length)

        func paint(_ pattern: String, color: UIColor, options: NSRegularExpression.Options = [],
                   group: Int = 0, skipping protected: [NSRange] = []) {
            guard let rx = regex(pattern, options: options) else { return }
            rx.enumerateMatches(in: text, options: [], range: full) { match, _, _ in
                guard let match, group < match.numberOfRanges else { return }
                let range = match.range(at: group)
                guard range.location != NSNotFound, range.length > 0 else { return }
                if !protected.isEmpty && protected.contains(where: { NSIntersectionRange($0, range).length > 0 }) {
                    return
                }
                out.addAttribute(.foregroundColor, value: color, range: range)
            }
        }

        func collect(_ pattern: String, options: NSRegularExpression.Options = []) -> [NSRange] {
            guard let rx = regex(pattern, options: options) else { return [] }
            return rx.matches(in: text, options: [], range: full).map(\.range)
        }

        let kwColor = UIColor.systemPurple
        let numColor = UIColor.systemBlue
        let strColor = UIColor.systemOrange
        let cmtColor = UIColor.systemGreen
        let keyColor = UIColor.systemTeal

        switch lang {
        case .none:
            break
        case .scad:
            paint(#"\b(module|function|if|else|for|let|each|true|false|undef|include|use|echo|assert|intersection_for|union|difference|intersection|hull|minkowski|translate|rotate|scale|mirror|multmatrix|color|linear_extrude|rotate_extrude|offset|projection|cube|sphere|cylinder|polyhedron|circle|square|polygon|text|import|surface)\b"#, color: kwColor)
            paint(#"\$[A-Za-z_][A-Za-z0-9_]*"#, color: keyColor)
            paint(#"\b-?\d+(\.\d+)?\b"#, color: numColor)
            let strings = collect(#""([^"\\]|\\.)*""#)
            for r in strings { out.addAttribute(.foregroundColor, value: strColor, range: r) }
            paint(#"/\*[\s\S]*?\*/"#, color: cmtColor, skipping: strings)
            paint(#"//[^\n]*"#, color: cmtColor, skipping: strings)
        case .gcode:
            paint(#"\b[GMgm]\d+(\.\d+)?\b"#, color: kwColor)
            paint(#"\b[XYZEFSIJKRxyzefsijkr]-?\d+(\.\d+)?\b"#, color: numColor)
            paint(#";[^\n]*"#, color: cmtColor)
            paint(#"\([^)\n]*\)"#, color: cmtColor)
        case .json:
            paint(#"\b(true|false|null)\b"#, color: kwColor)
            paint(#"\b-?\d+(\.\d+)?([eE][+-]?\d+)?\b"#, color: numColor)
            paint(#""([^"\\]|\\.)*""#, color: strColor)
            paint(#"("([^"\\]|\\.)*")\s*:"#, color: keyColor, group: 1)
        case .config:
            paint(#"^\[[^\]]+\]"#, color: kwColor, options: [.anchorsMatchLines])
            paint(#"^(\s*[A-Za-z0-9_.-]+)\s*[:=]"#, color: keyColor, options: [.anchorsMatchLines], group: 1)
            paint(#"\b(true|false|yes|no|on|off|null)\b"#, color: kwColor, options: [.caseInsensitive])
            paint(#"\b-?\d+(\.\d+)?\b"#, color: numColor)
            let strings = collect(#""([^"\\]|\\.)*"|'([^'\\]|\\.)*'"#)
            for r in strings { out.addAttribute(.foregroundColor, value: strColor, range: r) }
            paint(#"[#;][^\n]*"#, color: cmtColor, skipping: strings)
        case .markdown:
            paint(#"^#{1,6}\s+[^\n]*"#, color: keyColor, options: [.anchorsMatchLines])
            paint(#"`[^`\n]+`"#, color: strColor)
            paint(#"\*\*[^*\n]+\*\*"#, color: kwColor)
            paint(#"\[[^\]\n]+\]\([^)\n]+\)"#, color: numColor)
            paint(#"^>\s[^\n]*"#, color: cmtColor, options: [.anchorsMatchLines])
        case .code:
            paint(#"\b(func|fn|def|class|struct|enum|protocol|extension|import|from|export|return|if|else|switch|case|default|for|while|repeat|do|break|continue|guard|let|var|const|mut|pub|private|public|internal|static|async|await|try|catch|throw|throws|defer|in|as|is|nil|null|None|true|false|True|False|self|Self|super|new|this|void|int|float|double|bool|string|String|Int|Bool|SELECT|FROM|WHERE|JOIN|INSERT|UPDATE|DELETE|CREATE|TABLE)\b"#, color: kwColor)
            paint(#"\b0x[0-9A-Fa-f]+\b|\b\d+(\.\d+)?\b"#, color: numColor)
            let strings = collect(#""([^"\\]|\\.)*"|'([^'\\]|\\.)*'"#)
            for r in strings { out.addAttribute(.foregroundColor, value: strColor, range: r) }
            paint(#"/\*[\s\S]*?\*/"#, color: cmtColor, skipping: strings)
            paint(#"//[^\n]*"#, color: cmtColor, skipping: strings)
            paint(#"#[^\n]*"#, color: cmtColor, skipping: strings)
        }
        return out
    }
}

final class TextPreviewController: UIViewController {
    private let document: PlainTextDocument
    private let monospaced: Bool
    private let filename: String?
    private let textView = UITextView()
    private let footer = UILabel()

    init(document: PlainTextDocument, monospaced: Bool, filename: String? = nil) {
        self.document = document
        self.monospaced = monospaced
        self.filename = filename
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        textView.translatesAutoresizingMaskIntoConstraints = false
        textView.isEditable = false
        textView.isSelectable = true
        textView.isFindInteractionEnabled = true
        textView.alwaysBounceVertical = true
        textView.backgroundColor = .systemBackground
        textView.textColor = .label
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 16, right: 12)
        let font = monospaced
            ? UIFont.monospacedSystemFont(ofSize: 13.5, weight: .regular)
            : UIFont.preferredFont(forTextStyle: .body)
        textView.font = font
        textView.adjustsFontForContentSizeCategory = true
        if let filename, TextSyntaxHighlighter.language(for: filename) != .none {
            textView.attributedText = TextSyntaxHighlighter.highlight(document.text, filename: filename, font: font)
        } else {
            textView.text = document.text
        }

        let bar = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
        bar.translatesAutoresizingMaskIntoConstraints = false
        footer.translatesAutoresizingMaskIntoConstraints = false
        footer.font = UIFont.preferredFont(forTextStyle: .caption1)
        footer.textColor = .secondaryLabel
        let lines = document.lineCount
        footer.text = "\(lines.formatted()) \(lines == 1 ? "line" : "lines") · \(document.encoding.label) · \(document.lineEnding.label)"
        bar.contentView.addSubview(footer)

        view.addSubview(textView)
        view.addSubview(bar)

        NSLayoutConstraint.activate([
            textView.topAnchor.constraint(equalTo: view.topAnchor),
            textView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            textView.bottomAnchor.constraint(equalTo: bar.topAnchor),

            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),

            footer.topAnchor.constraint(equalTo: bar.contentView.topAnchor, constant: 6),
            footer.bottomAnchor.constraint(equalTo: bar.contentView.bottomAnchor, constant: -6),
            footer.leadingAnchor.constraint(equalTo: bar.contentView.leadingAnchor, constant: 16),
            footer.trailingAnchor.constraint(equalTo: bar.contentView.trailingAnchor, constant: -16)
        ])
    }
}

// MARK: - Line-Number Gutter & Symbol Keyboard Bar

private final class LineNumberGutterView: UIView {
    weak var textView: LineNumberTextView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        isUserInteractionEnabled = false
        backgroundColor = .secondarySystemBackground
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ rect: CGRect) {
        guard let tv = textView else { return }
        let bg = UIColor.secondarySystemBackground.resolvedColor(with: traitCollection)
        bg.setFill()
        UIRectFill(rect)

        let sep = UIColor.separator.resolvedColor(with: traitCollection)
        sep.setFill()
        let px = 1.0 / max(traitCollection.displayScale, 1)
        UIRectFill(CGRect(x: bounds.width - px, y: rect.minY, width: px, height: rect.height))

        let layout = tv.layoutManager
        let container = tv.textContainer
        let text = (tv.text ?? "") as NSString
        let offsetY = tv.contentOffset.y
        let insetTop = tv.textContainerInset.top
        let visible = CGRect(x: 0, y: offsetY - insetTop, width: max(tv.bounds.width, 1), height: tv.bounds.height + insetTop)
        let glyphRange = layout.glyphRange(forBoundingRect: visible, in: container)

        let font = UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let para = NSMutableParagraphStyle()
        para.alignment = .right
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: UIColor.secondaryLabel,
            .paragraphStyle: para
        ]

        // Count newlines before the visible glyph range once.
        let startChar = layout.characterIndexForGlyph(at: glyphRange.location)
        var lineNumber = 1
        if startChar > 0 && startChar <= text.length {
            var idx = 0
            while idx < startChar {
                let r = text.range(of: "\n", options: [], range: NSRange(location: idx, length: startChar - idx))
                if r.location == NSNotFound { break }
                lineNumber += 1
                idx = r.location + 1
            }
        }

        if text.length == 0 {
            let drawRect = CGRect(x: 2, y: insetTop - offsetY + 2, width: bounds.width - 8, height: 16)
            ("1" as NSString).draw(in: drawRect, withAttributes: attrs)
            return
        }

        var lastParaStart = -1
        var glyphIndex = glyphRange.location
        let maxGlyph = NSMaxRange(glyphRange)
        while glyphIndex < maxGlyph {
            var lineGlyphRange = NSRange(location: 0, length: 0)
            let lineRect = layout.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: &lineGlyphRange)
            let charRange = layout.characterRange(forGlyphRange: lineGlyphRange, actualGlyphRange: nil)
            let paraRange = text.paragraphRange(for: NSRange(location: charRange.location, length: 0))
            if paraRange.location != lastParaStart {
                let y = lineRect.minY + insetTop - offsetY + max(0, (lineRect.height - font.lineHeight) / 2)
                let drawRect = CGRect(x: 2, y: y, width: bounds.width - 8, height: font.lineHeight + 2)
                ("\(lineNumber)" as NSString).draw(in: drawRect, withAttributes: attrs)
                lineNumber += 1
                lastParaStart = paraRange.location
            }
            glyphIndex = NSMaxRange(lineGlyphRange)
        }

        // Draw the final empty line number if text ends with a newline.
        if text.length > 0 && text.character(at: text.length - 1) == 0x0A {
            let extra = layout.extraLineFragmentRect
            if extra.height > 0 {
                let y = extra.minY + insetTop - offsetY + max(0, (extra.height - font.lineHeight) / 2)
                if y >= -20 && y <= bounds.height + 20 {
                    let drawRect = CGRect(x: 2, y: y, width: bounds.width - 8, height: font.lineHeight + 2)
                    ("\(lineNumber)" as NSString).draw(in: drawRect, withAttributes: attrs)
                }
            }
        }
    }
}

private final class LineNumberTextView: UITextView {
    let gutter = LineNumberGutterView()
    var showGutter = true {
        didSet {
            gutter.isHidden = !showGutter
            updateInsets()
            gutter.setNeedsDisplay()
        }
    }
    var gutterWidth: CGFloat = 42 {
        didSet {
            if abs(gutterWidth - oldValue) > 0.5 {
                updateInsets()
                setNeedsLayout()
            }
        }
    }

    init() {
        super.init(frame: .zero, textContainer: nil)
        setupGutter()
    }
    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        setupGutter()
    }
    required init?(coder: NSCoder) { fatalError() }

    static func makeTextKit1() -> LineNumberTextView {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        return LineNumberTextView(frame: .zero, textContainer: container)
    }

    private func setupGutter() {
        gutter.textView = self
        addSubview(gutter)
        updateInsets()
    }

    func updateInsets() {
        textContainerInset = UIEdgeInsets(top: 12, left: showGutter ? gutterWidth + 6 : 10, bottom: 16, right: 10)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if showGutter {
            gutter.frame = CGRect(x: 0, y: contentOffset.y, width: gutterWidth, height: bounds.height)
            bringSubviewToFront(gutter)
            gutter.setNeedsDisplay()
        }
    }
}

private struct EditorSelectionCommand: Equatable {
    let token = UUID()
    let range: NSRange
}

// UITextView wrapper that disables iOS Smart Quotes and Smart Dashes so code, JSON, SCAD and config files aren't corrupted.
private struct CodeTextEditor: UIViewRepresentable {
    @Binding var text: String
    let filename: String
    let monospaced: Bool
    let showLineNumbers: Bool
    let syntaxHighlighting: Bool
    let selectionCommand: EditorSelectionCommand?
    let onChanged: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> LineNumberTextView {
        let view = LineNumberTextView.makeTextKit1()
        view.delegate = context.coordinator
        view.backgroundColor = .systemBackground
        view.textColor = .label
        view.alwaysBounceVertical = true
        view.keyboardDismissMode = .interactive
        view.isFindInteractionEnabled = true
        view.autocapitalizationType = .none
        view.autocorrectionType = monospaced ? .no : .default
        view.spellCheckingType = monospaced ? .no : .default
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no
        view.font = editorFont
        view.adjustsFontForContentSizeCategory = true
        view.showGutter = showLineNumbers
        view.accessibilityIdentifier = "text-editor-body"
        view.inputAccessoryView = context.coordinator.makeSymbolBar(for: view)
        context.coordinator.textView = view
        context.coordinator.applyContent(text, to: view, highlight: syntaxHighlighting)
        return view
    }

    private var editorFont: UIFont {
        monospaced
            ? UIFont.monospacedSystemFont(ofSize: 14, weight: .regular)
            : UIFont.preferredFont(forTextStyle: .body)
    }

    func updateUIView(_ view: LineNumberTextView, context: Context) {
        let oldHighlight = context.coordinator.parent.syntaxHighlighting
        context.coordinator.parent = self
        if view.showGutter != showLineNumbers {
            view.showGutter = showLineNumbers
        }
        if !context.coordinator.updating && view.text != text {
            context.coordinator.applyContent(text, to: view, highlight: syntaxHighlighting)
        } else if oldHighlight != syntaxHighlighting {
            context.coordinator.rehighlight(view)
        }
        if let command = selectionCommand, command.token != context.coordinator.lastSelectionToken {
            context.coordinator.lastSelectionToken = command.token
            let len = (view.text as NSString?)?.length ?? 0
            let loc = min(max(0, command.range.location), len)
            let clamped = NSRange(location: loc, length: min(command.range.length, max(0, len - loc)))
            view.selectedRange = clamped
            view.scrollRangeToVisible(clamped)
            view.gutter.setNeedsDisplay()
        }
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: CodeTextEditor
        weak var textView: LineNumberTextView?
        var updating = false
        var lastSelectionToken: UUID?
        private var highlightTask: Task<Void, Never>?

        init(_ parent: CodeTextEditor) { self.parent = parent }

        func makeSymbolBar(for view: LineNumberTextView) -> UIView {
            let bar = UIInputView(frame: CGRect(x: 0, y: 0, width: 320, height: 42), inputViewStyle: .keyboard)
            let scroll = UIScrollView()
            scroll.showsHorizontalScrollIndicator = false
            scroll.translatesAutoresizingMaskIntoConstraints = false
            let stack = UIStackView()
            stack.axis = .horizontal
            stack.spacing = 6
            stack.alignment = .center
            stack.translatesAutoresizingMaskIntoConstraints = false
            scroll.addSubview(stack)

            func makeButton(title: String? = nil, systemImage: String? = nil, accessibility: String, action: @escaping () -> Void) -> UIButton {
                var cfg = UIButton.Configuration.gray()
                cfg.cornerStyle = .medium
                cfg.buttonSize = .small
                cfg.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 9, bottom: 5, trailing: 9)
                if let title {
                    var attr = AttributedString(title)
                    attr.font = .monospacedSystemFont(ofSize: 14, weight: .medium)
                    cfg.attributedTitle = attr
                }
                if let systemImage { cfg.image = UIImage(systemName: systemImage) }
                let button = UIButton(configuration: cfg, primaryAction: UIAction { _ in action() })
                button.accessibilityLabel = accessibility
                return button
            }

            stack.addArrangedSubview(makeButton(systemImage: "arrow.uturn.backward", accessibility: "Undo") { [weak view] in
                view?.undoManager?.undo()
            })
            stack.addArrangedSubview(makeButton(systemImage: "arrow.uturn.forward", accessibility: "Redo") { [weak view] in
                view?.undoManager?.redo()
            })
            stack.addArrangedSubview(makeButton(title: "⇥", accessibility: "Indent") { [weak view] in
                view?.insertText("  ")
            })
            for symbol in ["{", "}", "[", "]", "(", ")", ";", "\"", "'", "=", ":", "#", "/", "\\", "$", "_", "-"] {
                stack.addArrangedSubview(makeButton(title: symbol, accessibility: "Insert \(symbol)") { [weak view] in
                    view?.insertText(symbol)
                })
            }

            let dismissButton = makeButton(systemImage: "keyboard.chevron.compact.down", accessibility: "Hide keyboard") { [weak view] in
                view?.resignFirstResponder()
            }
            dismissButton.translatesAutoresizingMaskIntoConstraints = false

            bar.addSubview(scroll)
            bar.addSubview(dismissButton)
            NSLayoutConstraint.activate([
                scroll.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 6),
                scroll.topAnchor.constraint(equalTo: bar.topAnchor),
                scroll.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
                scroll.trailingAnchor.constraint(equalTo: dismissButton.leadingAnchor, constant: -6),

                stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
                stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
                stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
                stack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),

                dismissButton.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -6),
                dismissButton.centerYAnchor.constraint(equalTo: bar.centerYAnchor)
            ])
            return bar
        }

        func applyContent(_ content: String, to view: LineNumberTextView, highlight: Bool) {
            let selected = view.selectedRange
            let offset = view.contentOffset
            updating = true
            let font = parent.monospaced
                ? UIFont.monospacedSystemFont(ofSize: 14, weight: .regular)
                : UIFont.preferredFont(forTextStyle: .body)
            if highlight && TextSyntaxHighlighter.language(for: parent.filename) != .none {
                view.attributedText = TextSyntaxHighlighter.highlight(content, filename: parent.filename, font: font)
            } else {
                view.font = font
                view.textColor = .label
                view.text = content
            }
            view.typingAttributes = [.font: font, .foregroundColor: UIColor.label]
            let maxLen = (view.text as NSString?)?.length ?? 0
            view.selectedRange = NSRange(location: min(selected.location, maxLen),
                                         length: min(selected.length, max(0, maxLen - min(selected.location, maxLen))))
            view.contentOffset = offset
            updateGutterWidth(for: content, in: view)
            view.gutter.setNeedsDisplay()
            updating = false
        }

        func rehighlight(_ view: LineNumberTextView) {
            applyContent(view.text ?? "", to: view, highlight: parent.syntaxHighlighting)
        }

        private func updateGutterWidth(for text: String, in view: LineNumberTextView) {
            let lines = max(1, text.utf8.reduce(1) { $0 + ($1 == 0x0A ? 1 : 0) })
            let digits = max(3, String(lines).count)
            view.gutterWidth = CGFloat(digits * 8 + 16)
        }

        func textViewDidChange(_ textView: UITextView) {
            guard let tv = textView as? LineNumberTextView else { return }
            updating = true
            let current = tv.text ?? ""
            parent.text = current
            parent.onChanged(current)
            updateGutterWidth(for: current, in: tv)
            tv.gutter.setNeedsDisplay()
            updating = false

            guard parent.syntaxHighlighting,
                  TextSyntaxHighlighter.language(for: parent.filename) != .none,
                  current.utf8.count <= TextSyntaxHighlighter.maxHighlightBytes else { return }
            highlightTask?.cancel()
            let filename = parent.filename
            let font = parent.monospaced
                ? UIFont.monospacedSystemFont(ofSize: 14, weight: .regular)
                : UIFont.preferredFont(forTextStyle: .body)
            highlightTask = Task { [weak self, weak tv] in
                try? await Task.sleep(nanoseconds: 220_000_000)
                guard !Task.isCancelled, let self, let tv, tv.text == current else { return }
                guard tv.markedTextRange == nil else { return }
                let styled = await Task.detached(priority: .utility) {
                    SendableAttributedString(TextSyntaxHighlighter.highlight(current, filename: filename, font: font))
                }.value.attributed
                guard !Task.isCancelled, tv.text == current, tv.markedTextRange == nil else { return }
                let sel = tv.selectedRange
                let off = tv.contentOffset
                self.updating = true
                tv.textStorage.beginEditing()
                tv.textStorage.setAttributedString(styled)
                tv.textStorage.endEditing()
                tv.typingAttributes = [.font: font, .foregroundColor: UIColor.label]
                tv.selectedRange = sel
                tv.contentOffset = off
                tv.gutter.setNeedsDisplay()
                self.updating = false
            }
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard let tv = scrollView as? LineNumberTextView, tv.showGutter else { return }
            tv.gutter.frame = CGRect(x: 0, y: tv.contentOffset.y, width: tv.gutterWidth, height: tv.bounds.height)
            tv.gutter.setNeedsDisplay()
        }
    }
}

struct TextEditorRequest: Identifiable {
    let id = UUID()
    let url: URL
    let keep: AnyObject?
    let displayName: String?
    let remoteSave: ((URL) async throws -> Void)?
    let onSaved: @MainActor () -> Void

    init(url: URL, keep: AnyObject?, displayName: String? = nil,
         remoteSave: ((URL) async throws -> Void)? = nil,
         onSaved: @escaping @MainActor () -> Void) {
        self.url = url
        self.keep = keep
        self.displayName = displayName
        self.remoteSave = remoteSave
        self.onSaved = onSaved
    }
}

struct TextEditorSheet: View {
    let request: TextEditorRequest
    @Environment(\.dismiss) private var dismiss
    @AppStorage("editor.showLineNumbers") private var showLineNumbers = true
    @AppStorage("editor.syntaxHighlighting") private var syntaxHighlighting = true
    @State private var document: PlainTextDocument?
    @State private var text = ""
    @State private var isDirty = false
    @State private var lineCount = 1
    @State private var charCount = 0
    @State private var statsTask: Task<Void, Never>?
    @State private var saving = false
    @State private var failure: String?
    @State private var loadError: String?
    @State private var confirmingDiscard = false

    // Find & Replace + Go to line
    @State private var showFindBar = false
    @State private var findQuery = ""
    @State private var replaceQuery = ""
    @State private var caseSensitive = false
    @State private var matches: [NSRange] = []
    @State private var matchIndex = 0
    @State private var selectionCommand: EditorSelectionCommand?
    @State private var showingGoToLine = false
    @State private var goToLineInput = ""

    private var name: String { request.displayName ?? request.url.lastPathComponent }

    var body: some View {
        NavigationStack {
            Group {
                if let loadError {
                    VStack(spacing: 12) {
                        Text(loadError).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }.padding(24)
                } else if let document {
                    VStack(spacing: 0) {
                        if showFindBar {
                            findReplaceBar
                            Divider()
                        }
                        CodeTextEditor(
                            text: $text,
                            filename: name,
                            monospaced: PlainTextFile.isMonospaced(name),
                            showLineNumbers: showLineNumbers,
                            syntaxHighlighting: syntaxHighlighting,
                            selectionCommand: selectionCommand
                        ) { updated in
                            scheduleStatsUpdate(updated)
                        }
                        Divider()
                        HStack {
                            Text("\(lineCount.formatted()) \(lineCount == 1 ? "line" : "lines") · \(charCount.formatted()) chars")
                            Spacer()
                            Text("\(document.encoding.label) · \(document.lineEnding.label)")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(.bar)
                    }
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if isDirty { confirmingDiscard = true } else { dismiss() }
                    }.disabled(saving).accessibilityIdentifier("text-editor-cancel")
                }
                if document != nil {
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button {
                            showFindBar.toggle()
                            if showFindBar { recomputeMatches(jumpToFirst: false) }
                        } label: {
                            Image(systemName: showFindBar ? "magnifyingglass.circle.fill" : "magnifyingglass")
                        }
                        .accessibilityLabel("Find and replace")
                        .accessibilityIdentifier("text-editor-find")

                        Menu {
                            Button("Go to line…", systemImage: "arrow.down.to.line") {
                                goToLineInput = ""
                                showingGoToLine = true
                            }
                            Toggle("Line numbers", isOn: $showLineNumbers)
                            if TextSyntaxHighlighter.language(for: name) != .none {
                                Toggle("Syntax highlighting", isOn: $syntaxHighlighting)
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .accessibilityLabel("Editor options")

                        Button("Save") { save() }
                            .disabled(saving || !isDirty)
                            .accessibilityIdentifier("text-editor-save")
                    }
                }
            }
        }
        .interactiveDismissDisabled(isDirty || saving)
        .confirmationDialog("Discard unsaved changes?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
            Button("Discard changes", role: .destructive) { dismiss() }
            Button("Keep editing", role: .cancel) {}
        }
        .alert("Go to line", isPresented: $showingGoToLine) {
            TextField("Line number (1–\(lineCount))", text: $goToLineInput)
                .keyboardType(.numberPad)
            Button("Go") {
                if let target = Int(goToLineInput.trimmingCharacters(in: .whitespacesAndNewlines)),
                   let range = TextSearchEngine.lineRange(forLine: target, in: text) {
                    selectionCommand = EditorSelectionCommand(range: range)
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Couldn’t save \(name)", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK") { failure = nil }
        } message: { Text(failure ?? "") }
        .onChange(of: findQuery) { _, _ in recomputeMatches(jumpToFirst: true) }
        .onChange(of: caseSensitive) { _, _ in recomputeMatches(jumpToFirst: true) }
        .onDisappear { statsTask?.cancel() }
        .task {
            let url = request.url
            let keep = request.keep
            do {
                let loaded = try await Task.detached {
                    try withExtendedLifetime(keep) { try PlainTextFile.load(url) }
                }.value
                document = loaded
                text = loaded.text
                isDirty = false
                lineCount = loaded.lineCount
                charCount = loaded.text.count
            } catch {
                loadError = error.localizedDescription
            }
        }
    }

    private var findReplaceBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                TextField("Find", text: $findQuery)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("text-editor-find-field")
                Button {
                    caseSensitive.toggle()
                } label: {
                    Text("Aa")
                        .font(.caption.bold())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .background(caseSensitive ? Color.accentColor : Color.secondary.opacity(0.18), in: RoundedRectangle(cornerRadius: 6))
                        .foregroundStyle(caseSensitive ? .white : .primary)
                }
                .accessibilityLabel("Case sensitive")
                Text(matches.isEmpty ? "0" : "\(matchIndex + 1)/\(matches.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 36)
                Button { stepMatch(-1) } label: { Image(systemName: "chevron.up") }
                    .disabled(matches.isEmpty)
                    .accessibilityLabel("Previous match")
                Button { stepMatch(1) } label: { Image(systemName: "chevron.down") }
                    .disabled(matches.isEmpty)
                    .accessibilityLabel("Next match")
            }
            HStack(spacing: 6) {
                TextField("Replace", text: $replaceQuery)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("text-editor-replace-field")
                Button("Replace") { replaceCurrent() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(matches.isEmpty)
                Button("All") { replaceAll() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(matches.isEmpty)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func recomputeMatches(jumpToFirst: Bool) {
        let found = TextSearchEngine.matches(in: text, query: findQuery, caseSensitive: caseSensitive)
        matches = found
        if found.isEmpty {
            matchIndex = 0
        } else if jumpToFirst || matchIndex >= found.count {
            matchIndex = 0
            selectionCommand = EditorSelectionCommand(range: found[0])
        }
    }

    private func stepMatch(_ delta: Int) {
        guard !matches.isEmpty else { return }
        matchIndex = (matchIndex + delta + matches.count) % matches.count
        selectionCommand = EditorSelectionCommand(range: matches[matchIndex])
    }

    private func replaceCurrent() {
        guard matches.indices.contains(matchIndex) else { return }
        let range = matches[matchIndex]
        let mutable = NSMutableString(string: text)
        guard NSMaxRange(range) <= mutable.length else { recomputeMatches(jumpToFirst: false); return }
        mutable.replaceCharacters(in: range, with: replaceQuery)
        let updated = mutable as String
        text = updated
        scheduleStatsUpdate(updated)
        let nextFound = TextSearchEngine.matches(in: updated, query: findQuery, caseSensitive: caseSensitive)
        matches = nextFound
        if !nextFound.isEmpty {
            matchIndex = min(matchIndex, nextFound.count - 1)
            selectionCommand = EditorSelectionCommand(range: nextFound[matchIndex])
        } else {
            matchIndex = 0
        }
    }

    private func replaceAll() {
        let result = TextSearchEngine.replaceAll(in: text, query: findQuery, with: replaceQuery, caseSensitive: caseSensitive)
        guard result.count > 0 else { return }
        text = result.text
        scheduleStatsUpdate(result.text)
        matches = []
        matchIndex = 0
    }

    private func scheduleStatsUpdate(_ current: String) {
        if let document {
            // Fast mark dirty without scanning entire multi-MB buffer synchronously on every keystroke.
            if !isDirty { isDirty = current != document.text }
        }
        statsTask?.cancel()
        let baseline = document?.text
        statsTask = Task {
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            let computed = await Task.detached(priority: .utility) { () -> (Int, Int, Bool) in
                let lines = max(1, current.isEmpty ? 1 : current.utf8.reduce(1) { $0 + ($1 == 0x0A ? 1 : 0) })
                let chars = current.count
                let dirty = baseline.map { current != $0 } ?? false
                return (lines, chars, dirty)
            }.value
            guard !Task.isCancelled else { return }
            lineCount = computed.0
            charCount = computed.1
            isDirty = computed.2
            if showFindBar && !findQuery.isEmpty {
                matches = TextSearchEngine.matches(in: current, query: findQuery, caseSensitive: caseSensitive)
                if matchIndex >= matches.count { matchIndex = 0 }
            }
        }
    }

    @MainActor private func save() {
        guard let current = document, !saving else { return }
        saving = true
        let edited = text
        let url = request.url
        let keep = request.keep
        let remoteSave = request.remoteSave
        Task {
            defer { saving = false }
            do {
                let saved = try await Task.detached {
                    try withExtendedLifetime(keep) { try PlainTextFile.save(edited, to: url, document: current) }
                }.value
                document = saved
                if let remoteSave {
                    try await remoteSave(url)
                }
                text = saved.text
                isDirty = false
                request.onSaved()
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
