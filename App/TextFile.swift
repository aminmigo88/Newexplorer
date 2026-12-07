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

final class TextPreviewController: UIViewController {
    private let document: PlainTextDocument
    private let monospaced: Bool
    private let textView = UITextView()
    private let footer = UILabel()

    init(document: PlainTextDocument, monospaced: Bool) {
        self.document = document
        self.monospaced = monospaced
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
        textView.font = monospaced
            ? UIFont.monospacedSystemFont(ofSize: 13.5, weight: .regular)
            : UIFont.preferredFont(forTextStyle: .body)
        textView.adjustsFontForContentSizeCategory = true
        textView.text = document.text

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

// UITextView wrapper that disables iOS Smart Quotes and Smart Dashes so code, JSON, SCAD and config files aren't corrupted.
private struct CodeTextEditor: UIViewRepresentable {
    @Binding var text: String
    let monospaced: Bool
    let onChanged: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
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
        view.textContainerInset = UIEdgeInsets(top: 12, left: 10, bottom: 16, right: 10)
        view.font = monospaced
            ? UIFont.monospacedSystemFont(ofSize: 14, weight: .regular)
            : UIFont.preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.accessibilityIdentifier = "text-editor-body"
        view.text = text
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.parent = self
        if !context.coordinator.updating && view.text != text {
            view.text = text
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: CodeTextEditor
        var updating = false
        init(_ parent: CodeTextEditor) { self.parent = parent }
        func textViewDidChange(_ textView: UITextView) {
            updating = true
            let current = textView.text ?? ""
            parent.text = current
            parent.onChanged(current)
            updating = false
        }
    }
}

struct TextEditorRequest: Identifiable {
    let id = UUID()
    let url: URL
    let keep: AnyObject?
    let onSaved: @MainActor () -> Void
}

struct TextEditorSheet: View {
    let request: TextEditorRequest
    @Environment(\.dismiss) private var dismiss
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

    private var name: String { request.url.lastPathComponent }

    var body: some View {
        NavigationStack {
            Group {
                if let loadError {
                    VStack(spacing: 12) {
                        Text(loadError).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }.padding(24)
                } else if let document {
                    VStack(spacing: 0) {
                        CodeTextEditor(text: $text, monospaced: PlainTextFile.isMonospaced(name)) { updated in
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
                    ToolbarItem(placement: .confirmationAction) {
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
        .alert("Couldn’t save \(name)", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK") { failure = nil }
        } message: { Text(failure ?? "") }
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
        }
    }

    @MainActor private func save() {
        guard let current = document, !saving else { return }
        saving = true
        let edited = text
        let url = request.url
        let keep = request.keep
        Task {
            defer { saving = false }
            do {
                let saved = try await Task.detached {
                    try withExtendedLifetime(keep) { try PlainTextFile.save(edited, to: url, document: current) }
                }.value
                document = saved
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
