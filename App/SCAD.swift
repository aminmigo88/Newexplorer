import CoreGraphics
import CoreText
import Foundation

enum SCADExportFormat: String, CaseIterable, Identifiable {
    case step
    case stp
    case stl

    var id: String { rawValue }
    var fileExtension: String { rawValue }
    var menuTitle: String {
        switch self {
        case .step: return "Export STEP (.step)"
        case .stp: return "Export STP (.stp)"
        case .stl: return "Export STL (.stl)"
        }
    }
}

indirect enum SCADValue: Equatable, Sendable {
    case undef
    case bool(Bool)
    case number(Double)
    case string(String)
    case list([SCADValue])
    case range(start: Double, step: Double, end: Double)

    var isTruthy: Bool {
        switch self {
        case .undef: return false
        case let .bool(b): return b
        case let .number(n): return n != 0 && !n.isNaN
        case let .string(s): return !s.isEmpty
        case let .list(items): return !items.isEmpty
        case .range: return true
        }
    }

    var numberValue: Double? {
        if case let .number(n) = self, n.isFinite { return n }
        return nil
    }

    var stringDisplay: String {
        switch self {
        case .undef: return "undef"
        case let .bool(b): return b ? "true" : "false"
        case let .number(n):
            if !n.isFinite { return "undef" }
            if n == n.rounded(), abs(n) < 1e15 { return String(Int64(n)) }
            return String(format: "%g", n)
        case let .string(s): return s
        case let .list(items):
            return "[" + items.map(\.stringDisplay).joined(separator: ", ") + "]"
        case let .range(a, s, b):
            return "[\(SCADValue.number(a).stringDisplay):\(SCADValue.number(s).stringDisplay):\(SCADValue.number(b).stringDisplay)]"
        }
    }

    var literalSource: String {
        switch self {
        case .string(let s):
            let escaped = s
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
                .replacingOccurrences(of: "\t", with: "\\t")
            return "\"\(escaped)\""
        case .list(let items):
            return "[" + items.map(\.literalSource).joined(separator: ", ") + "]"
        default:
            return stringDisplay
        }
    }
}

struct SCADParameterOption: Equatable, Sendable {
    let value: SCADValue
    let label: String
}

enum SCADParameterControl: Equatable, Sendable {
    case toggle
    case number
    case slider(min: Double, step: Double, max: Double)
    case text
    case options([SCADParameterOption])
    case vector(Int)
}

struct SCADParameter: Identifiable, Equatable, Sendable {
    var id: String { name }
    let name: String
    let group: String
    let caption: String?
    let defaultValue: SCADValue
    let control: SCADParameterControl
    fileprivate let valueUTF16Range: NSRange
}

struct SCADRenderOutput: @unchecked Sendable {
    let model: Model3D
    let parameters: [SCADParameter]
    let console: [String]
    fileprivate let source: String
    fileprivate let folder: URL?
    fileprivate let overrides: [String: SCADValue]
}

enum SCADDocument {
    static let maxSourceBytes = 10 * 1024 * 1024

    static func handles(_ name: String) -> Bool {
        (name as NSString).pathExtension.lowercased() == "scad"
    }

    static func parseParameters(in source: String) -> [SCADParameter] {
        SCADCustomizerParser.parse(source)
    }

    static func rewriteSource(_ source: String, parameters: [SCADParameter], overrides: [String: SCADValue]) -> String {
        guard !overrides.isEmpty else { return source }
        let ns = source as NSString
        let applicable = parameters
            .compactMap { param -> (NSRange, String)? in
                guard let val = overrides[param.name], val != param.defaultValue else { return nil }
                guard param.valueUTF16Range.location != NSNotFound,
                      NSMaxRange(param.valueUTF16Range) <= ns.length else { return nil }
                return (param.valueUTF16Range, val.literalSource)
            }
            .sorted { $0.0.location > $1.0.location }
        guard !applicable.isEmpty else { return source }
        let mutable = NSMutableString(string: source)
        for (range, replacement) in applicable {
            mutable.replaceCharacters(in: range, with: replacement)
        }
        return mutable as String
    }

    static func evaluate(url: URL, overrides: [String: SCADValue] = [:],
                         preview: Bool = true,
                         cancellation: CADCancellation? = nil) throws -> SCADRenderOutput {
        let doc = try PlainTextFile.load(url)
        return try evaluate(source: doc.text, folder: url.deletingLastPathComponent(),
                            overrides: overrides, preview: preview, cancellation: cancellation)
    }

    static func evaluate(source: String, folder: URL?, overrides: [String: SCADValue] = [:],
                         preview: Bool = true,
                         cancellation: CADCancellation? = nil) throws -> SCADRenderOutput {
        let parameters = SCADCustomizerParser.parse(source)
        let program = try SCADParser.parse(source)
        let evaluator = SCADEvaluator(backend: SCADManifoldBackend(), folder: folder, overrides: overrides,
                                      isPreview: preview, cancellation: cancellation)
        let builtScene = try evaluator.buildScene(program)
        let meshPtr = withExtendedLifetime((builtScene, cancellation)) {
            SCADFastSceneToMesh(builtScene.rawScene, Model3D.maxTriangles, cancellation?.token)
        }
        let model = try CADReader.decode(meshPtr, unreadableMessage: "This OpenSCAD file could not be rendered.")
        return SCADRenderOutput(
            model: model,
            parameters: parameters,
            console: evaluator.console,
            source: source,
            folder: folder,
            overrides: overrides
        )
    }

    static func export(_ output: SCADRenderOutput, format: SCADExportFormat, to destination: URL,
                       cancellation: CADCancellation? = nil) throws {
        switch format {
        case .step, .stp:
            try exportSTEP(source: output.source, folder: output.folder, overrides: output.overrides,
                           to: destination, cancellation: cancellation)
        case .stl:
            let model: Model3D
            if output.source.contains("$preview") {
                model = try evaluate(source: output.source, folder: output.folder, overrides: output.overrides,
                                     preview: false, cancellation: cancellation).model
            } else {
                model = output.model
            }
            try writeBinarySTL(model, to: destination, cancellation: cancellation)
        }
    }

    private static func exportSTEP(source: String, folder: URL?, overrides: [String: SCADValue],
                                   to destination: URL, cancellation: CADCancellation?) throws {
        let program = try SCADParser.parse(source)
        let evaluator = SCADEvaluator(backend: SCADBRepBackend(), folder: folder, overrides: overrides,
                                      isPreview: false, cancellation: cancellation)
        let brepScene = try evaluator.buildScene(program)
        var errBuf = [CChar](repeating: 0, count: 512)
        let code = withExtendedLifetime((brepScene, cancellation)) {
            SCADSceneExportSTEP(brepScene.rawScene, destination.path, cancellation?.token, &errBuf, Int32(errBuf.count))
        }
        if code == 5 { throw CancellationError() }
        if code != 0 {
            let message = String(cString: errBuf)
            throw ExplorerError(message.isEmpty ? "Could not export the STEP file." : message)
        }
    }

    // Atomic export next to a local file (preserving existing files via unique naming and .NX- staging).
    static func exportBeside(sourceURL: URL, keep: AnyObject?, output: SCADRenderOutput? = nil,
                             overrides: [String: SCADValue] = [:], format: SCADExportFormat,
                             cancellation: CADCancellation? = nil) throws -> URL {
        let folder = sourceURL.deletingLastPathComponent()
        let stem = sourceURL.deletingPathExtension().lastPathComponent
        let desired = "\(stem).\(format.fileExtension)"
        return try withExtendedLifetime(keep) {
            let preparedSource: String?
            let preparedOutput: SCADRenderOutput?
            if let output {
                preparedOutput = output
                preparedSource = nil
            } else if format == .stl {
                preparedOutput = try evaluate(url: sourceURL, overrides: overrides, preview: false, cancellation: cancellation)
                preparedSource = nil
            } else {
                preparedOutput = nil
                preparedSource = try PlainTextFile.load(sourceURL).text
            }
            return try Files.write(folder) { dir in
                let existing = Set((try? Files.fm.contentsOfDirectory(atPath: dir.path)) ?? [])
                let finalName = Files.uniqueName(desired) { existing.contains($0) }
                let staging = dir.appendingPathComponent(".NX-scad-" + UUID().uuidString + "." + format.fileExtension)
                defer { try? Files.fm.removeItem(at: staging) }
                if let preparedOutput {
                    try export(preparedOutput, format: format, to: staging, cancellation: cancellation)
                } else if let preparedSource {
                    try exportSTEP(source: preparedSource, folder: folder, overrides: overrides,
                                   to: staging, cancellation: cancellation)
                }
                let finalURL = dir.appendingPathComponent(finalName)
                try Files.place(staging, at: finalURL, replacing: false)
                return finalURL
            }
        }
    }

    static func writeBinarySTL(_ model: Model3D, to url: URL, cancellation: CADCancellation? = nil) throws {
        func isCancelled() -> Bool {
            Task.isCancelled || CADCancelIsRequested(cancellation?.token) != 0
        }
        if isCancelled() { throw CancellationError() }
        let totalTriangles = model.triangleCount
        guard totalTriangles > 0 else {
            throw ExplorerError("This OpenSCAD model has no 3D triangles to export as STL.")
        }
        guard totalTriangles <= Int(UInt32.max) else {
            throw ExplorerError("This model has too many triangles for binary STL.")
        }
        guard Files.fm.createFile(atPath: url.path, contents: nil) else {
            throw ExplorerError("Couldn’t create “\(url.lastPathComponent)”.")
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }

        var header = Data("NewExplorer OpenSCAD Binary STL".utf8)
        if header.count < 80 { header.append(Data(repeating: 0, count: 80 - header.count)) }
        else { header = header.prefix(80) }
        var countLE = UInt32(totalTriangles).littleEndian
        withUnsafeBytes(of: &countLE) { header.append(contentsOf: $0) }
        try handle.write(contentsOf: header)

        var chunk = Data()
        chunk.reserveCapacity(50 * 2048)

        func appendFloat(_ v: Float, to data: inout Data) {
            var bits = v.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
        }

        for surface in model.surfaces {
            var cancelled = false
            var writeError: Error?
            surface.positions.withFloats { floats in
                var i = 0
                var triIndex = 0
                while i + 8 < floats.count {
                    if (triIndex & 1023) == 0 && isCancelled() {
                        cancelled = true
                        break
                    }
                    let ax = floats[i], ay = floats[i + 1], az = floats[i + 2]
                    let bx = floats[i + 3], by = floats[i + 4], bz = floats[i + 5]
                    let cx = floats[i + 6], cy = floats[i + 7], cz = floats[i + 8]
                    let ux = bx - ax, uy = by - ay, uz = bz - az
                    let vx = cx - ax, vy = cy - ay, vz = cz - az
                    var nx = uy * vz - uz * vy
                    var ny = uz * vx - ux * vz
                    var nz = ux * vy - uy * vx
                    let len = (nx * nx + ny * ny + nz * nz).squareRoot()
                    if len > 0 { nx /= len; ny /= len; nz /= len }
                    appendFloat(nx, to: &chunk)
                    appendFloat(ny, to: &chunk)
                    appendFloat(nz, to: &chunk)
                    for k in 0..<9 { appendFloat(floats[i + k], to: &chunk) }
                    chunk.append(0)
                    chunk.append(0)
                    if chunk.count >= 50 * 2048 {
                        do {
                            try handle.write(contentsOf: chunk)
                            chunk.removeAll(keepingCapacity: true)
                        } catch {
                            writeError = error
                            break
                        }
                    }
                    i += 9
                    triIndex += 1
                }
            }
            if let writeError { throw writeError }
            if cancelled || isCancelled() { throw CancellationError() }
        }
        if !chunk.isEmpty {
            try handle.write(contentsOf: chunk)
        }
    }
}

// MARK: - OpenSCAD Customizer Presets (<model>.json)

enum SCADPresetStore {
    static func presetsURL(for scadURL: URL) -> URL {
        scadURL.deletingPathExtension().appendingPathExtension("json")
    }

    static func load(from url: URL) throws -> [String: [String: SCADValue]] {
        guard Files.fm.fileExists(atPath: url.path) else { return [:] }
        let data = try Files.read(url) { try Data(contentsOf: $0) }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        let sets = (root["parameterSets"] as? [String: Any]) ?? [:]
        var out: [String: [String: SCADValue]] = [:]
        for (setName, rawValues) in sets {
            guard let dict = rawValues as? [String: Any] else { continue }
            var mapped: [String: SCADValue] = [:]
            for (k, v) in dict {
                if let val = decodeValue(v) { mapped[k] = val }
            }
            out[setName] = mapped
        }
        return out
    }

    static func save(_ presets: [String: [String: SCADValue]], to url: URL) throws {
        var sets: [String: [String: Any]] = [:]
        for (name, params) in presets {
            var dict: [String: Any] = [:]
            for (k, v) in params {
                if let encoded = encodeValue(v) { dict[k] = encoded }
            }
            sets[name] = dict
        }
        let root: [String: Any] = [
            "fileFormatVersion": "1",
            "parameterSets": sets
        ]
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        let folder = url.deletingLastPathComponent()
        try Files.write(folder) { dir in
            let target = dir.appendingPathComponent(url.lastPathComponent)
            let staged = dir.appendingPathComponent(".NX-preset-" + UUID().uuidString)
            try data.write(to: staged, options: .withoutOverwriting)
            defer { try? Files.fm.removeItem(at: staged) }
            try Files.place(staged, at: target, replacing: true)
        }
    }

    static func coerce(_ value: SCADValue, for parameter: SCADParameter) -> SCADValue {
        switch (parameter.defaultValue, value) {
        case (.number, .string(let s)):
            if let num = Double(s.trimmingCharacters(in: .whitespaces)), num.isFinite {
                return .number(num)
            }
            return value
        case (.bool, .string(let s)):
            let lower = s.trimmingCharacters(in: .whitespaces).lowercased()
            if lower == "true" { return .bool(true) }
            if lower == "false" { return .bool(false) }
            return value
        case (.list, .string(let s)):
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
                let parts = trimmed.dropFirst().dropLast().split(separator: ",").compactMap {
                    Double($0.trimmingCharacters(in: .whitespaces))
                }
                if !parts.isEmpty { return .list(parts.map(SCADValue.number)) }
            }
            return value
        default:
            return value
        }
    }

    private static func decodeValue(_ raw: Any) -> SCADValue? {
        if let num = raw as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return .bool(num.boolValue)
            }
            let d = num.doubleValue
            return d.isFinite ? .number(d) : nil
        }
        if let s = raw as? String { return .string(s) }
        if let arr = raw as? [Any] {
            let items = arr.compactMap(decodeValue)
            return .list(items)
        }
        return nil
    }

    private static func encodeValue(_ value: SCADValue) -> Any? {
        switch value {
        case let .bool(b): return b
        case let .number(n): return n.isFinite ? n : nil
        case let .string(s): return s
        case let .list(items): return items.compactMap(encodeValue)
        case .undef, .range: return nil
        }
    }
}

// MARK: - Customizer Parameter Discovery

private enum SCADCustomizerParser {
    static func parse(_ source: String) -> [SCADParameter] {
        let lines = source.components(separatedBy: "\n")
        var group = "Parameters"
        var pendingComment: String?
        var parameters: [SCADParameter] = []
        var utf16Offset = 0
        var inBlockComment = false

        for rawLine in lines {
            let lineLen = (rawLine as NSString).length
            defer { utf16Offset += lineLen + 1 }
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)

            if inBlockComment {
                if let endRange = trimmed.range(of: "*/") {
                    inBlockComment = false
                    let rest = trimmed[endRange.upperBound...].trimmingCharacters(in: .whitespaces)
                    if rest.isEmpty { continue }
                } else {
                    continue
                }
            }

            if trimmed.isEmpty {
                pendingComment = nil
                continue
            }

            // Section comment: /* [Section Name] */
            if trimmed.hasPrefix("/*"), trimmed.hasSuffix("*/") {
                let inner = trimmed.dropFirst(2).dropLast(2).trimmingCharacters(in: .whitespaces)
                if inner.hasPrefix("["), inner.hasSuffix("]") {
                    group = String(inner.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                    pendingComment = nil
                    continue
                }
            }
            if trimmed.hasPrefix("/*") && !trimmed.contains("*/") {
                inBlockComment = true
                continue
            }
            if trimmed.hasPrefix("//") {
                let note = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                if !note.isEmpty { pendingComment = note }
                continue
            }
            if trimmed.hasPrefix("include") || trimmed.hasPrefix("use") {
                pendingComment = nil
                continue
            }
            if trimmed.hasPrefix("module ") || trimmed.hasPrefix("function ") {
                // OpenSCAD stops Customizer parameter scanning at the first module/function definition or geometry call.
                break
            }

            // Look for top-level assignment: identifier = literal ; // optional comment
            guard let assign = parseSimpleAssignment(rawLine, lineUTF16Start: utf16Offset) else {
                // Non-literal top-level assignments (e.g. `half = width / 2;`) do not end the Customizer header;
                // only module instantiations or non-assignment statements do.
                if isTopLevelAssignmentLine(rawLine) {
                    pendingComment = nil
                    continue
                }
                break
            }
            if group.caseInsensitiveCompare("Hidden") != .orderedSame && !assign.name.hasPrefix("$") {
                let control = inferControl(defaultValue: assign.value, trailingComment: assign.trailingComment)
                let caption = cleanCaption(trailing: assign.trailingComment, preceding: pendingComment, hasSpec: control != defaultControl(for: assign.value))
                let entry = SCADParameter(
                    name: assign.name,
                    group: group,
                    caption: caption,
                    defaultValue: assign.value,
                    control: control,
                    valueUTF16Range: assign.valueUTF16Range
                )
                if let existingIndex = parameters.firstIndex(where: { $0.name == assign.name }) {
                    parameters[existingIndex] = entry
                } else {
                    parameters.append(entry)
                }
            }
            pendingComment = nil
        }
        return parameters
    }

    private static func isTopLevelAssignmentLine(_ line: String) -> Bool {
        let ns = line as NSString
        var i = 0
        let n = ns.length
        func isSpace(_ c: unichar) -> Bool { c == 32 || c == 9 || c == 13 }
        while i < n && isSpace(ns.character(at: i)) { i += 1 }
        guard i < n else { return false }
        let first = ns.character(at: i)
        guard (first >= 65 && first <= 90) || (first >= 97 && first <= 122) || first == 95 || first == 36 else { return false }
        let nameStart = i
        i += 1
        while i < n {
            let c = ns.character(at: i)
            if (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c == 95 { i += 1 }
            else { break }
        }
        let name = ns.substring(with: NSRange(location: nameStart, length: i - nameStart))
        if ["module", "function", "include", "use", "for", "if", "let"].contains(name) { return false }
        while i < n && isSpace(ns.character(at: i)) { i += 1 }
        guard i < n, ns.character(at: i) == 61 else { return false }
        if i + 1 < n && ns.character(at: i + 1) == 61 { return false }
        return true
    }

    private struct ParsedLineAssignment {
        let name: String
        let value: SCADValue
        let valueUTF16Range: NSRange
        let trailingComment: String?
    }

    private static func parseSimpleAssignment(_ line: String, lineUTF16Start: Int) -> ParsedLineAssignment? {
        let ns = line as NSString
        var i = 0
        let n = ns.length
        func isSpace(_ c: unichar) -> Bool { c == 32 || c == 9 || c == 13 }
        while i < n && isSpace(ns.character(at: i)) { i += 1 }
        guard i < n else { return nil }
        let first = ns.character(at: i)
        guard (first >= 65 && first <= 90) || (first >= 97 && first <= 122) || first == 95 || first == 36 else { return nil }
        let nameStart = i
        i += 1
        while i < n {
            let c = ns.character(at: i)
            if (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c == 95 { i += 1 }
            else { break }
        }
        let name = ns.substring(with: NSRange(location: nameStart, length: i - nameStart))
        if ["module", "function", "include", "use", "for", "if", "let"].contains(name) { return nil }
        while i < n && isSpace(ns.character(at: i)) { i += 1 }
        guard i < n, ns.character(at: i) == 61 else { return nil } // '='
        if i + 1 < n && ns.character(at: i + 1) == 61 { return nil } // '=='
        i += 1
        while i < n && isSpace(ns.character(at: i)) { i += 1 }

        // Scan up to ';' outside strings.
        let valStart = i
        var inString = false
        var escaped = false
        var semiIndex: Int?
        while i < n {
            let c = ns.character(at: i)
            if inString {
                if escaped { escaped = false }
                else if c == 92 { escaped = true }
                else if c == 34 { inString = false }
            } else {
                if c == 34 { inString = true }
                else if c == 59 { semiIndex = i; break }
            }
            i += 1
        }
        guard let semi = semiIndex, semi > valStart else { return nil }
        var valEnd = semi
        while valEnd > valStart && isSpace(ns.character(at: valEnd - 1)) { valEnd -= 1 }
        let rawVal = ns.substring(with: NSRange(location: valStart, length: valEnd - valStart))
        guard let literal = parseCustomizerLiteral(rawVal) else { return nil }

        var after = semi + 1
        while after < n && isSpace(ns.character(at: after)) { after += 1 }
        var trailing: String?
        if after + 1 < n && ns.character(at: after) == 47 && ns.character(at: after + 1) == 47 {
            trailing = ns.substring(from: after + 2).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if after + 1 < n && ns.character(at: after) == 47 && ns.character(at: after + 1) == 42 {
            let rest = ns.substring(from: after + 2)
            if let end = rest.range(of: "*/") {
                trailing = String(rest[..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        } else if after < n {
            // Multiple statements on one line: stop Customizer scan.
            return nil
        }

        return ParsedLineAssignment(
            name: name,
            value: literal,
            valueUTF16Range: NSRange(location: lineUTF16Start + valStart, length: valEnd - valStart),
            trailingComment: trailing
        )
    }

    private static func parseCustomizerLiteral(_ text: String) -> SCADValue? {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if s == "true" { return .bool(true) }
        if s == "false" { return .bool(false) }
        if let num = Double(s), num.isFinite { return .number(num) }
        if s.hasPrefix("\""), s.hasSuffix("\""), s.count >= 2 {
            guard let expr = try? SCADParser.parseExpression(s),
                  case let .literal(val) = expr else { return nil }
            return val
        }
        if s.hasPrefix("["), s.hasSuffix("]") {
            let inner = s.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
            if inner.isEmpty { return nil }
            let parts = inner.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            if (2...4).contains(parts.count) {
                var nums: [SCADValue] = []
                for p in parts {
                    guard let d = Double(p), d.isFinite else { return nil }
                    nums.append(.number(d))
                }
                return .list(nums)
            }
        }
        return nil
    }

    private static func defaultControl(for value: SCADValue) -> SCADParameterControl {
        switch value {
        case .bool: return .toggle
        case .number: return .number
        case .string: return .text
        case let .list(items): return .vector(items.count)
        default: return .text
        }
    }

    private static func inferControl(defaultValue: SCADValue, trailingComment: String?) -> SCADParameterControl {
        let fallback = defaultControl(for: defaultValue)
        guard let comment = trailingComment,
              let open = comment.firstIndex(of: "["),
              let close = comment.lastIndex(of: "]"),
              open < close else { return fallback }
        let spec = String(comment[comment.index(after: open)..<close]).trimmingCharacters(in: .whitespaces)
        guard !spec.isEmpty else { return fallback }

        // Slider range: [min:max] or [min:step:max] or [:max]
        if !spec.contains(","), case let .number(defNum) = defaultValue {
            let colonParts = spec.split(separator: ":", omittingEmptySubsequences: false).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            if colonParts.count == 2, let hi = Double(colonParts[1]), hi.isFinite {
                let lo = colonParts[0].isEmpty ? min(0, defNum) : (Double(colonParts[0]) ?? .nan)
                if lo.isFinite && lo < hi {
                    let step = defaultStep(min: lo, max: hi, current: defNum)
                    if step.isFinite && step > 0 {
                        return .slider(min: lo, step: step, max: hi)
                    }
                }
            } else if colonParts.count == 3,
                      let lo = Double(colonParts[0]),
                      let step = Double(colonParts[1]),
                      let hi = Double(colonParts[2]),
                      lo.isFinite, step.isFinite, hi.isFinite,
                      lo < hi, step > 0 {
                return .slider(min: lo, step: step, max: hi)
            }
        }

        // Options list: [a, b, c] or [10:Small, 20:Medium]
        let rawItems = spec.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if rawItems.count >= 2 {
            var opts: [SCADParameterOption] = []
            for item in rawItems {
                if let colon = item.firstIndex(of: ":") {
                    let rawVal = String(item[..<colon]).trimmingCharacters(in: .whitespaces)
                    let label = String(item[item.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                    let val: SCADValue
                    if case .number = defaultValue, let d = Double(rawVal), d.isFinite {
                        val = .number(d)
                    } else {
                        val = .string(rawVal.trimmingCharacters(in: CharacterSet(charactersIn: "\"")))
                    }
                    opts.append(SCADParameterOption(value: val, label: label.isEmpty ? val.stringDisplay : label))
                } else {
                    let clean = item.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                    let val: SCADValue
                    if case .number = defaultValue, let d = Double(clean), d.isFinite {
                        val = .number(d)
                    } else {
                        val = .string(clean)
                    }
                    opts.append(SCADParameterOption(value: val, label: clean))
                }
            }
            if !opts.isEmpty { return .options(opts) }
        }
        return fallback
    }

    private static func defaultStep(min: Double, max: Double, current: Double) -> Double {
        if current != current.rounded() || min != min.rounded() || max != max.rounded() {
            return (max - min) <= 5 ? 0.05 : 0.1
        }
        return 1
    }

    private static func cleanCaption(trailing: String?, preceding: String?, hasSpec: Bool) -> String? {
        if let trailing, !trailing.isEmpty {
            if hasSpec, let open = trailing.firstIndex(of: "["), let close = trailing.lastIndex(of: "]"), open < close {
                let before = trailing[..<open].trimmingCharacters(in: .whitespaces)
                let after = trailing[trailing.index(after: close)...].trimmingCharacters(in: .whitespaces)
                let combined = [before, after].filter { !$0.isEmpty }.joined(separator: " ")
                if !combined.isEmpty { return combined }
                return preceding
            }
            return trailing
        }
        return preceding
    }
}

// MARK: - Lexer & Parser

private enum SCADToken: Equatable {
    case ident(String)
    case number(Double)
    case string(String)
    case includeFile(String)
    case useFile(String)
    case lparen, rparen, lbracket, rbracket, lbrace, rbrace
    case comma, semi, colon, question, dot, assign
    case plus, minus, star, slash, percent, caret, bang, hash
    case eq, neq, lt, lte, gt, gte, andAnd, orOr
    case eof
}

private struct SCADPositionedToken {
    let token: SCADToken
    let line: Int
}

private enum SCADLexer {
    static func tokenize(_ source: String) throws -> [SCADPositionedToken] {
        let chars = Array(source.unicodeScalars)
        let n = chars.count
        var i = 0
        var line = 1
        var out: [SCADPositionedToken] = []

        func peek(_ offset: Int = 0) -> UnicodeScalar? {
            let idx = i + offset
            return idx < n ? chars[idx] : nil
        }

        while i < n {
            let c = chars[i]
            if c == "\n" { line += 1; i += 1; continue }
            if c == " " || c == "\t" || c == "\r" { i += 1; continue }

            // Line comment
            if c == "/", peek(1) == "/" {
                i += 2
                while i < n && chars[i] != "\n" { i += 1 }
                continue
            }
            // Block comment
            if c == "/", peek(1) == "*" {
                let startLine = line
                i += 2
                var closed = false
                while i + 1 < n {
                    if chars[i] == "\n" { line += 1 }
                    if chars[i] == "*", chars[i + 1] == "/" {
                        i += 2
                        closed = true
                        break
                    }
                    i += 1
                }
                if !closed { throw ExplorerError("OpenSCAD syntax error on line \(startLine): unclosed /* comment.") }
                continue
            }

            let tokLine = line

            // Strings
            if c == "\"" {
                i += 1
                var str = ""
                var closed = false
                while i < n {
                    let sc = chars[i]
                    if sc == "\n" { line += 1 }
                    if sc == "\"" { i += 1; closed = true; break }
                    if sc == "\\", i + 1 < n {
                        let next = chars[i + 1]
                        switch next {
                        case "n": str.append("\n"); i += 2
                        case "t": str.append("\t"); i += 2
                        case "r": str.append("\r"); i += 2
                        case "\"": str.append("\""); i += 2
                        case "\\": str.append("\\"); i += 2
                        case "u" where i + 5 < n:
                            let hex = String(String.UnicodeScalarView(chars[(i + 2)..<(i + 6)]))
                            if let code = UInt32(hex, radix: 16), let scalar = UnicodeScalar(code) {
                                str.unicodeScalars.append(scalar)
                                i += 6
                            } else {
                                str.unicodeScalars.append(next)
                                i += 2
                            }
                        default:
                            str.unicodeScalars.append(next)
                            i += 2
                        }
                    } else {
                        str.unicodeScalars.append(sc)
                        i += 1
                    }
                }
                if !closed { throw ExplorerError("OpenSCAD syntax error on line \(tokLine): unterminated string literal.") }
                out.append(.init(token: .string(str), line: tokLine))
                continue
            }

            // Numbers (including .5)
            if (c >= "0" && c <= "9") || (c == "." && peek(1).map({ $0 >= "0" && $0 <= "9" }) == true) {
                let start = i
                var sawDot = (c == ".")
                i += 1
                while i < n {
                    let d = chars[i]
                    if d >= "0" && d <= "9" { i += 1 }
                    else if d == "." && !sawDot { sawDot = true; i += 1 }
                    else if d == "e" || d == "E" {
                        i += 1
                        if i < n && (chars[i] == "+" || chars[i] == "-") { i += 1 }
                        while i < n && chars[i] >= "0" && chars[i] <= "9" { i += 1 }
                        break
                    } else { break }
                }
                let raw = String(String.UnicodeScalarView(chars[start..<i]))
                guard let val = Double(raw) else {
                    throw ExplorerError("OpenSCAD syntax error on line \(tokLine): invalid number ‘\(raw)’.")
                }
                out.append(.init(token: .number(val), line: tokLine))
                continue
            }

            // Identifiers & include/use <...>
            if (c >= "a" && c <= "z") || (c >= "A" && c <= "Z") || c == "_" || c == "$" {
                let start = i
                i += 1
                while i < n {
                    let d = chars[i]
                    if (d >= "a" && d <= "z") || (d >= "A" && d <= "Z") || (d >= "0" && d <= "9") || d == "_" {
                        i += 1
                    } else { break }
                }
                let word = String(String.UnicodeScalarView(chars[start..<i]))
                if word == "include" || word == "use" {
                    var j = i
                    while j < n && (chars[j] == " " || chars[j] == "\t" || chars[j] == "\r") { j += 1 }
                    if j < n && chars[j] == "<" {
                        j += 1
                        let pathStart = j
                        while j < n && chars[j] != ">" && chars[j] != "\n" { j += 1 }
                        if j < n && chars[j] == ">" {
                            let file = String(String.UnicodeScalarView(chars[pathStart..<j])).trimmingCharacters(in: .whitespaces)
                            i = j + 1
                            // Optional trailing semicolon after include/use
                            while i < n && (chars[i] == " " || chars[i] == "\t") { i += 1 }
                            if i < n && chars[i] == ";" { i += 1 }
                            out.append(.init(token: word == "include" ? .includeFile(file) : .useFile(file), line: tokLine))
                            continue
                        }
                    }
                }
                out.append(.init(token: .ident(word), line: tokLine))
                continue
            }

            // Two-character operators
            if c == "=", peek(1) == "=" { out.append(.init(token: .eq, line: tokLine)); i += 2; continue }
            if c == "!", peek(1) == "=" { out.append(.init(token: .neq, line: tokLine)); i += 2; continue }
            if c == "<", peek(1) == "=" { out.append(.init(token: .lte, line: tokLine)); i += 2; continue }
            if c == ">", peek(1) == "=" { out.append(.init(token: .gte, line: tokLine)); i += 2; continue }
            if c == "&", peek(1) == "&" { out.append(.init(token: .andAnd, line: tokLine)); i += 2; continue }
            if c == "|", peek(1) == "|" { out.append(.init(token: .orOr, line: tokLine)); i += 2; continue }

            // Single-character tokens
            i += 1
            switch c {
            case "(": out.append(.init(token: .lparen, line: tokLine))
            case ")": out.append(.init(token: .rparen, line: tokLine))
            case "[": out.append(.init(token: .lbracket, line: tokLine))
            case "]": out.append(.init(token: .rbracket, line: tokLine))
            case "{": out.append(.init(token: .lbrace, line: tokLine))
            case "}": out.append(.init(token: .rbrace, line: tokLine))
            case ",": out.append(.init(token: .comma, line: tokLine))
            case ";": out.append(.init(token: .semi, line: tokLine))
            case ":": out.append(.init(token: .colon, line: tokLine))
            case "?": out.append(.init(token: .question, line: tokLine))
            case ".": out.append(.init(token: .dot, line: tokLine))
            case "=": out.append(.init(token: .assign, line: tokLine))
            case "+": out.append(.init(token: .plus, line: tokLine))
            case "-": out.append(.init(token: .minus, line: tokLine))
            case "*": out.append(.init(token: .star, line: tokLine))
            case "/": out.append(.init(token: .slash, line: tokLine))
            case "%": out.append(.init(token: .percent, line: tokLine))
            case "^": out.append(.init(token: .caret, line: tokLine))
            case "!": out.append(.init(token: .bang, line: tokLine))
            case "#": out.append(.init(token: .hash, line: tokLine))
            case "<": out.append(.init(token: .lt, line: tokLine))
            case ">": out.append(.init(token: .gt, line: tokLine))
            default:
                throw ExplorerError("OpenSCAD syntax error on line \(tokLine): unexpected character ‘\(c)’.")
            }
        }
        out.append(.init(token: .eof, line: line))
        return out
    }
}

private struct SCADArg {
    let name: String?
    let expr: SCADExpr
}

private struct SCADParamDecl {
    let name: String
    let defaultExpr: SCADExpr?
}

private indirect enum SCADListItem {
    case expr(SCADExpr)
    case each(SCADExpr)
    case forLoop(bindings: [(String, SCADExpr)], body: SCADListItem)
    case cForLoop(initBindings: [(String, SCADExpr)], condition: SCADExpr, stepBindings: [(String, SCADExpr)], body: SCADListItem)
    case ifItem(cond: SCADExpr, thenItem: SCADListItem, elseItem: SCADListItem?)
    case letItem(bindings: [(String, SCADExpr)], body: SCADListItem)
}

private indirect enum SCADExpr {
    case literal(SCADValue)
    case variable(String)
    case unary(SCADUnaryOp, SCADExpr)
    case binary(SCADBinaryOp, SCADExpr, SCADExpr)
    case ternary(SCADExpr, SCADExpr, SCADExpr)
    case index(SCADExpr, SCADExpr)
    case member(SCADExpr, String)
    case range(start: SCADExpr, step: SCADExpr?, end: SCADExpr)
    case list([SCADListItem])
    case call(String, [SCADArg])
    case letExpr(bindings: [(String, SCADExpr)], body: SCADExpr)
    case echoExpr(args: [SCADArg], body: SCADExpr?)
    case assertExpr(args: [SCADArg], body: SCADExpr?)
}

private enum SCADUnaryOp { case negate, plus, not }
private enum SCADBinaryOp {
    case add, sub, mul, div, mod, pow
    case eq, neq, lt, lte, gt, gte
    case and, or
}

private enum SCADModifier: Equatable {
    case disable    // *
    case root       // !
    case highlight  // #
    case background // %
}

private indirect enum SCADStmt {
    case empty
    case includeFile(String)
    case useFile(String)
    case assignment(String, SCADExpr)
    case functionDef(name: String, params: [SCADParamDecl], body: SCADExpr)
    case moduleDef(name: String, params: [SCADParamDecl], body: SCADStmt)
    case block([SCADStmt])
    case ifStmt(cond: SCADExpr, thenBranch: SCADStmt, elseBranch: SCADStmt?)
    case forStmt(intersection: Bool, bindings: [(String, SCADExpr)], body: SCADStmt)
    case letStmt(bindings: [(String, SCADExpr)], body: SCADStmt)
    case moduleCall(modifiers: Set<SCADModifier>, name: String, args: [SCADArg], children: [SCADStmt], line: Int)
}

private final class SCADParser {
    private let tokens: [SCADPositionedToken]
    private var pos = 0

    private init(_ tokens: [SCADPositionedToken]) { self.tokens = tokens }

    static func parse(_ source: String) throws -> [SCADStmt] {
        let parser = SCADParser(try SCADLexer.tokenize(source))
        var stmts: [SCADStmt] = []
        while parser.current != .eof {
            stmts.append(try parser.parseStmt())
        }
        return stmts
    }

    static func parseExpression(_ source: String) throws -> SCADExpr {
        let parser = SCADParser(try SCADLexer.tokenize(source))
        let expr = try parser.parseExpr()
        guard parser.current == .eof else { throw ExplorerError("Unexpected trailing tokens.") }
        return expr
    }

    private var current: SCADToken { tokens[pos].token }
    private var line: Int { tokens[pos].line }
    private func peek(_ offset: Int = 1) -> SCADToken {
        let idx = pos + offset
        return idx < tokens.count ? tokens[idx].token : .eof
    }

    @discardableResult
    private func advance() -> SCADToken {
        let tok = tokens[pos].token
        if pos + 1 < tokens.count { pos += 1 }
        return tok
    }

    private func match(_ expected: SCADToken) -> Bool {
        if current == expected { advance(); return true }
        return false
    }

    private func expect(_ expected: SCADToken, _ what: String) throws {
        guard match(expected) else {
            throw ExplorerError("OpenSCAD syntax error on line \(line): expected \(what).")
        }
    }

    private func expectIdent(_ what: String) throws -> String {
        if case let .ident(name) = current {
            advance()
            return name
        }
        throw ExplorerError("OpenSCAD syntax error on line \(line): expected \(what).")
    }

    private func parseStmt() throws -> SCADStmt {
        if match(.semi) { return .empty }
        if case let .includeFile(path) = current { advance(); return .includeFile(path) }
        if case let .useFile(path) = current { advance(); return .useFile(path) }
        if match(.lbrace) {
            var body: [SCADStmt] = []
            while current != .rbrace && current != .eof {
                body.append(try parseStmt())
            }
            try expect(.rbrace, "‘}’")
            return .block(body)
        }

        // Modifiers (!, #, %, *)
        var modifiers = Set<SCADModifier>()
        while true {
            switch current {
            case .star: advance(); modifiers.insert(.disable)
            case .bang: advance(); modifiers.insert(.root)
            case .hash: advance(); modifiers.insert(.highlight)
            case .percent: advance(); modifiers.insert(.background)
            default: break
            }
            if current != .star && current != .bang && current != .hash && current != .percent { break }
        }

        if modifiers.isEmpty, case let .ident(kw) = current {
            if kw == "module" {
                advance()
                let name = try expectIdent("module name")
                let params = try parseParamDecls()
                let body = try parseStmt()
                return .moduleDef(name: name, params: params, body: body)
            }
            if kw == "function" {
                advance()
                let name = try expectIdent("function name")
                let params = try parseParamDecls()
                try expect(.assign, "‘=’ in function definition")
                let expr = try parseExpr()
                try expect(.semi, "‘;’ after function definition")
                return .functionDef(name: name, params: params, body: expr)
            }
            if peek() == .assign {
                advance()
                advance()
                let expr = try parseExpr()
                try expect(.semi, "‘;’ after assignment")
                return .assignment(kw, expr)
            }
        }

        if case let .ident(kw) = current {
            if kw == "if" {
                advance()
                try expect(.lparen, "‘(’ after if")
                let cond = try parseExpr()
                try expect(.rparen, "‘)’ after if condition")
                let thenBranch = wrapModifiers(modifiers, try parseStmt())
                var elseBranch: SCADStmt?
                if case .ident("else") = current {
                    advance()
                    elseBranch = wrapModifiers(modifiers, try parseStmt())
                }
                return .ifStmt(cond: cond, thenBranch: thenBranch, elseBranch: elseBranch)
            }
            if kw == "for" || kw == "intersection_for" {
                let isInter = (kw == "intersection_for")
                advance()
                let bindings = try parseAssignmentsInParens()
                let body = try parseStmt()
                return wrapModifiers(modifiers, .forStmt(intersection: isInter, bindings: bindings, body: body))
            }
            if kw == "let" || kw == "assign" {
                advance()
                let bindings = try parseAssignmentsInParens()
                let body = try parseStmt()
                return wrapModifiers(modifiers, .letStmt(bindings: bindings, body: body))
            }
        }

        let callLine = line
        let name = try expectIdent("module or statement")
        let args = try parseCallArgs()
        let children = try parseModuleChildren()
        return .moduleCall(modifiers: modifiers, name: name, args: args, children: children, line: callLine)
    }

    private func wrapModifiers(_ modifiers: Set<SCADModifier>, _ stmt: SCADStmt) -> SCADStmt {
        guard !modifiers.isEmpty else { return stmt }
        return .moduleCall(modifiers: modifiers, name: "union", args: [], children: [stmt], line: line)
    }

    private func parseModuleChildren() throws -> [SCADStmt] {
        if match(.semi) { return [] }
        if match(.lbrace) {
            var list: [SCADStmt] = []
            while current != .rbrace && current != .eof {
                list.append(try parseStmt())
            }
            try expect(.rbrace, "‘}’")
            return list
        }
        return [try parseStmt()]
    }

    private func parseParamDecls() throws -> [SCADParamDecl] {
        try expect(.lparen, "‘(’")
        var list: [SCADParamDecl] = []
        while current != .rparen && current != .eof {
            let name = try expectIdent("parameter name")
            let defExpr = match(.assign) ? try parseExpr() : nil
            list.append(SCADParamDecl(name: name, defaultExpr: defExpr))
            if !match(.comma) { break }
        }
        try expect(.rparen, "‘)’")
        return list
    }

    private func parseAssignmentsInParens() throws -> [(String, SCADExpr)] {
        try expect(.lparen, "‘(’")
        var list: [(String, SCADExpr)] = []
        while current != .rparen && current != .eof {
            let name = try expectIdent("variable name")
            try expect(.assign, "‘=’")
            let expr = try parseExpr()
            list.append((name, expr))
            if !match(.comma) { break }
        }
        try expect(.rparen, "‘)’")
        return list
    }

    private func parseCallArgs() throws -> [SCADArg] {
        try expect(.lparen, "‘(’")
        var args: [SCADArg] = []
        while current != .rparen && current != .eof {
            if case let .ident(argName) = current, peek() == .assign {
                advance()
                advance()
                args.append(SCADArg(name: argName, expr: try parseExpr()))
            } else {
                args.append(SCADArg(name: nil, expr: try parseExpr()))
            }
            if !match(.comma) { break }
        }
        try expect(.rparen, "‘)’")
        return args
    }

    // MARK: Expression Precedence

    private func parseExpr() throws -> SCADExpr {
        if case .ident("let") = current, peek() == .lparen {
            advance()
            let bindings = try parseAssignmentsInParens()
            let body = try parseExpr()
            return .letExpr(bindings: bindings, body: body)
        }
        if case .ident("echo") = current, peek() == .lparen {
            advance()
            let args = try parseCallArgs()
            let body = (current == .rparen || current == .comma || current == .semi || current == .rbracket || current == .eof) ? nil : try parseExpr()
            return .echoExpr(args: args, body: body)
        }
        if case .ident("assert") = current, peek() == .lparen {
            advance()
            let args = try parseCallArgs()
            let body = (current == .rparen || current == .comma || current == .semi || current == .rbracket || current == .eof) ? nil : try parseExpr()
            return .assertExpr(args: args, body: body)
        }
        let cond = try parseOr()
        if match(.question) {
            let thenExpr = try parseExpr()
            try expect(.colon, "‘:’ in conditional expression")
            let elseExpr = try parseExpr()
            return .ternary(cond, thenExpr, elseExpr)
        }
        return cond
    }

    private func parseOr() throws -> SCADExpr {
        var lhs = try parseAnd()
        while match(.orOr) { lhs = .binary(.or, lhs, try parseAnd()) }
        return lhs
    }

    private func parseAnd() throws -> SCADExpr {
        var lhs = try parseEquality()
        while match(.andAnd) { lhs = .binary(.and, lhs, try parseEquality()) }
        return lhs
    }

    private func parseEquality() throws -> SCADExpr {
        var lhs = try parseComparison()
        while true {
            if match(.eq) { lhs = .binary(.eq, lhs, try parseComparison()) }
            else if match(.neq) { lhs = .binary(.neq, lhs, try parseComparison()) }
            else { break }
        }
        return lhs
    }

    private func parseComparison() throws -> SCADExpr {
        var lhs = try parseAdditive()
        while true {
            if match(.lt) { lhs = .binary(.lt, lhs, try parseAdditive()) }
            else if match(.lte) { lhs = .binary(.lte, lhs, try parseAdditive()) }
            else if match(.gt) { lhs = .binary(.gt, lhs, try parseAdditive()) }
            else if match(.gte) { lhs = .binary(.gte, lhs, try parseAdditive()) }
            else { break }
        }
        return lhs
    }

    private func parseAdditive() throws -> SCADExpr {
        var lhs = try parseMultiplicative()
        while true {
            if match(.plus) { lhs = .binary(.add, lhs, try parseMultiplicative()) }
            else if match(.minus) { lhs = .binary(.sub, lhs, try parseMultiplicative()) }
            else { break }
        }
        return lhs
    }

    private func parseMultiplicative() throws -> SCADExpr {
        var lhs = try parseUnary()
        while true {
            if match(.star) { lhs = .binary(.mul, lhs, try parseUnary()) }
            else if match(.slash) { lhs = .binary(.div, lhs, try parseUnary()) }
            else if match(.percent) { lhs = .binary(.mod, lhs, try parseUnary()) }
            else { break }
        }
        return lhs
    }

    private func parseUnary() throws -> SCADExpr {
        if match(.minus) { return .unary(.negate, try parseUnary()) }
        if match(.plus) { return .unary(.plus, try parseUnary()) }
        if match(.bang) { return .unary(.not, try parseUnary()) }
        return try parsePower()
    }

    private func parsePower() throws -> SCADExpr {
        let base = try parsePostfix()
        if match(.caret) { return .binary(.pow, base, try parseUnary()) }
        return base
    }

    private func parsePostfix() throws -> SCADExpr {
        var expr = try parsePrimary()
        while true {
            if match(.lbracket) {
                let idx = try parseExpr()
                try expect(.rbracket, "‘]’")
                expr = .index(expr, idx)
            } else if match(.dot) {
                let field = try expectIdent("member name (.x, .y, .z)")
                expr = .member(expr, field)
            } else {
                break
            }
        }
        return expr
    }

    private func parsePrimary() throws -> SCADExpr {
        switch current {
        case let .number(n):
            advance()
            return .literal(.number(n))
        case let .string(s):
            advance()
            return .literal(.string(s))
        case let .ident(name):
            advance()
            if name == "true" { return .literal(.bool(true)) }
            if name == "false" { return .literal(.bool(false)) }
            if name == "undef" { return .literal(.undef) }
            if current == .lparen {
                return .call(name, try parseCallArgs())
            }
            return .variable(name)
        case .lparen:
            advance()
            let inner = try parseExpr()
            try expect(.rparen, "‘)’")
            return inner
        case .lbracket:
            return try parseBracketExpr()
        default:
            throw ExplorerError("OpenSCAD syntax error on line \(line): unexpected token in expression.")
        }
    }

    private func parseBracketExpr() throws -> SCADExpr {
        try expect(.lbracket, "‘[’")
        if match(.rbracket) { return .list([]) }

        // Check for list comprehension starter before parsing first expr.
        if isComprehensionStarter() {
            var items: [SCADListItem] = []
            while current != .rbracket && current != .eof {
                items.append(try parseListItem())
                if !match(.comma) { break }
            }
            try expect(.rbracket, "‘]’")
            return .list(items)
        }

        let first = try parseExpr()
        if match(.colon) {
            let second = try parseExpr()
            if match(.colon) {
                let third = try parseExpr()
                try expect(.rbracket, "‘]’ after range")
                return .range(start: first, step: second, end: third)
            }
            try expect(.rbracket, "‘]’ after range")
            return .range(start: first, step: nil, end: second)
        }

        var items: [SCADListItem] = [.expr(first)]
        while match(.comma) {
            if current == .rbracket { break }
            items.append(try parseListItem())
        }
        try expect(.rbracket, "‘]’")
        return .list(items)
    }

    private func isComprehensionStarter(at offset: Int = 0) -> Bool {
        if case let .ident(w) = peek(offset) {
            if w == "each" { return true }
            if (w == "for" || w == "if" || w == "let") && peek(offset + 1) == .lparen { return true }
        }
        return false
    }

    private func parseListItem() throws -> SCADListItem {
        if case let .ident(kw) = current {
            if kw == "each" {
                advance()
                return .each(try parseListItemExprOrSub())
            }
            if kw == "let" && peek() == .lparen {
                advance()
                let bindings = try parseAssignmentsInParens()
                return .letItem(bindings: bindings, body: try parseListItem())
            }
            if kw == "if" && peek() == .lparen {
                advance()
                try expect(.lparen, "‘(’")
                let cond = try parseExpr()
                try expect(.rparen, "‘)’")
                let thenItem = try parseListItem()
                var elseItem: SCADListItem?
                if case .ident("else") = current {
                    advance()
                    elseItem = try parseListItem()
                }
                return .ifItem(cond: cond, thenItem: thenItem, elseItem: elseItem)
            }
            if kw == "for" && peek() == .lparen {
                advance()
                try expect(.lparen, "‘(’")
                var initBinds: [(String, SCADExpr)] = []
                while current != .semi && current != .rparen && current != .eof {
                    let v = try expectIdent("loop variable")
                    try expect(.assign, "‘=’")
                    initBinds.append((v, try parseExpr()))
                    if !match(.comma) { break }
                }
                if match(.semi) {
                    let cond = try parseExpr()
                    try expect(.semi, "‘;’ in C-style for comprehension")
                    var stepBinds: [(String, SCADExpr)] = []
                    while current != .rparen && current != .eof {
                        let v = try expectIdent("loop variable")
                        try expect(.assign, "‘=’")
                        stepBinds.append((v, try parseExpr()))
                        if !match(.comma) { break }
                    }
                    try expect(.rparen, "‘)’")
                    return .cForLoop(initBindings: initBinds, condition: cond, stepBindings: stepBinds, body: try parseListItem())
                }
                try expect(.rparen, "‘)’")
                return .forLoop(bindings: initBinds, body: try parseListItem())
            }
        }
        if current == .lparen && isComprehensionStarter(at: 1) {
            advance()
            let inner = try parseListItem()
            try expect(.rparen, "‘)’")
            return inner
        }
        return .expr(try parseExpr())
    }

    private func parseListItemExprOrSub() throws -> SCADExpr {
        if isComprehensionStarter() {
            let sub = try parseListItem()
            return .list([sub])
        }
        return try parseExpr()
    }
}

// MARK: - Geometry Kernel Abstraction (Manifold Fast Preview/STL + OCCT B-Rep STEP/STP)

private protocol SCADGeometryBackend: AnyObject {
    var usesAnalyticalCurvedBRep: Bool { get }
    func makeBox(dx: Double, dy: Double, dz: Double, centered: Bool) -> OpaquePointer?
    func makeSphere(r: Double, segments: Int32) -> OpaquePointer?
    func makeCylinder(h: Double, r1: Double, r2: Double, centered: Bool, segments: Int32) -> OpaquePointer?
    func makePolyhedron(points: [Double], pointCount: Int32, indices: [Int32], counts: [Int32], faceCount: Int32) -> OpaquePointer?
    func fromTriangles(_ positions: UnsafeBufferPointer<Float>) -> OpaquePointer?
    func makeCircle2D(r: Double, segments: Int32) -> OpaquePointer?
    func makeSquare2D(dx: Double, dy: Double, centered: Bool) -> OpaquePointer?
    func makePolygon2D(points: [Double], pointCount: Int32, indices: [Int32]?, counts: [Int32]?, ringCount: Int32, nonZeroFill: Bool) -> OpaquePointer?
    func linearExtrude(_ shape2D: OpaquePointer, height: Double, centered: Bool, twist: Double,
                       scaleX: Double, scaleY: Double, slices: Int32, token: OpaquePointer?) -> OpaquePointer?
    func rotateExtrude(_ shape2D: OpaquePointer, angle: Double, segments: Int32, token: OpaquePointer?) -> OpaquePointer?
    func projection2D(_ shape3D: OpaquePointer, cut: Bool, token: OpaquePointer?) -> OpaquePointer?
    func offset2D(_ shape2D: OpaquePointer, delta: Double, roundJoin: Bool, segments: Int32, token: OpaquePointer?) -> OpaquePointer?
    func transform(_ shape: OpaquePointer, matrix: [Double]) -> OpaquePointer?
    func boolean(op: Int32, shapes: [SCADShapeBox], token: OpaquePointer?) throws -> OpaquePointer?
    func hull(shapes: [SCADShapeBox], token: OpaquePointer?) throws -> OpaquePointer?
    func minkowski(_ a: OpaquePointer, _ b: OpaquePointer, token: OpaquePointer?) -> OpaquePointer?
    func shapeIsEmpty(_ shape: OpaquePointer) -> Bool
    func shapeIs2D(_ shape: OpaquePointer) -> Bool
    func freeShape(_ shape: OpaquePointer)
    func sceneCreate() -> OpaquePointer?
    func sceneAddPart(_ scene: OpaquePointer, parent: Int32, name: String, color: Int32, leaf: OpaquePointer?) -> Int32
    func sceneFree(_ scene: OpaquePointer)
}

private final class SCADManifoldBackend: SCADGeometryBackend {
    var usesAnalyticalCurvedBRep: Bool { false }
    func makeBox(dx: Double, dy: Double, dz: Double, centered: Bool) -> OpaquePointer? {
        SCADFastMakeBox(dx, dy, dz, centered ? 1 : 0)
    }
    func makeSphere(r: Double, segments: Int32) -> OpaquePointer? {
        SCADFastMakeSphere(r, segments)
    }
    func makeCylinder(h: Double, r1: Double, r2: Double, centered: Bool, segments: Int32) -> OpaquePointer? {
        SCADFastMakeCylinder(h, r1, r2, centered ? 1 : 0, segments)
    }
    func makePolyhedron(points: [Double], pointCount: Int32, indices: [Int32], counts: [Int32], faceCount: Int32) -> OpaquePointer? {
        SCADFastMakePolyhedron(points, pointCount, indices, counts, faceCount)
    }
    func fromTriangles(_ positions: UnsafeBufferPointer<Float>) -> OpaquePointer? {
        SCADFastFromTriangles(positions.baseAddress, positions.count)
    }
    func makeCircle2D(r: Double, segments: Int32) -> OpaquePointer? {
        SCADFastMakeCircle2D(r, segments)
    }
    func makeSquare2D(dx: Double, dy: Double, centered: Bool) -> OpaquePointer? {
        SCADFastMakeSquare2D(dx, dy, centered ? 1 : 0)
    }
    func makePolygon2D(points: [Double], pointCount: Int32, indices: [Int32]?, counts: [Int32]?, ringCount: Int32, nonZeroFill: Bool) -> OpaquePointer? {
        let fill: Int32 = nonZeroFill ? 1 : 0
        if let indices, let counts {
            return SCADFastMakePolygon2D(points, pointCount, indices, counts, ringCount, fill)
        }
        return SCADFastMakePolygon2D(points, pointCount, nil, nil, 0, fill)
    }
    func linearExtrude(_ shape2D: OpaquePointer, height: Double, centered: Bool, twist: Double,
                       scaleX: Double, scaleY: Double, slices: Int32, token: OpaquePointer?) -> OpaquePointer? {
        SCADFastLinearExtrude(shape2D, height, centered ? 1 : 0, twist, scaleX, scaleY, slices, token)
    }
    func rotateExtrude(_ shape2D: OpaquePointer, angle: Double, segments: Int32, token: OpaquePointer?) -> OpaquePointer? {
        SCADFastRotateExtrude(shape2D, angle, segments, token)
    }
    func projection2D(_ shape3D: OpaquePointer, cut: Bool, token: OpaquePointer?) -> OpaquePointer? {
        SCADFastProjection2D(shape3D, cut ? 1 : 0, token)
    }
    func offset2D(_ shape2D: OpaquePointer, delta: Double, roundJoin: Bool, segments: Int32, token: OpaquePointer?) -> OpaquePointer? {
        SCADFastOffset2D(shape2D, delta, roundJoin ? 1 : 0, segments, token)
    }
    func transform(_ shape: OpaquePointer, matrix: [Double]) -> OpaquePointer? {
        SCADFastTransform(shape, matrix)
    }
    func boolean(op: Int32, shapes: [SCADShapeBox], token: OpaquePointer?) throws -> OpaquePointer? {
        guard let list = SCADFastListCreate() else { throw ExplorerError("Not enough memory for boolean operation.") }
        defer { SCADFastListFree(list) }
        for s in shapes { SCADFastListAdd(list, s.ptr) }
        return withExtendedLifetime(shapes) { SCADFastBoolean(op, list, token) }
    }
    func hull(shapes: [SCADShapeBox], token: OpaquePointer?) throws -> OpaquePointer? {
        guard let list = SCADFastListCreate() else { throw ExplorerError("Not enough memory for hull.") }
        defer { SCADFastListFree(list) }
        for s in shapes { SCADFastListAdd(list, s.ptr) }
        return withExtendedLifetime(shapes) { SCADFastHull(list, token) }
    }
    func minkowski(_ a: OpaquePointer, _ b: OpaquePointer, token: OpaquePointer?) -> OpaquePointer? {
        SCADFastMinkowski(a, b, token)
    }
    func shapeIsEmpty(_ shape: OpaquePointer) -> Bool { SCADFastShapeIsEmpty(shape) != 0 }
    func shapeIs2D(_ shape: OpaquePointer) -> Bool { SCADFastShapeIs2D(shape) != 0 }
    func freeShape(_ shape: OpaquePointer) { SCADFastFreeShape(shape) }
    func sceneCreate() -> OpaquePointer? { SCADFastSceneCreate() }
    func sceneAddPart(_ scene: OpaquePointer, parent: Int32, name: String, color: Int32, leaf: OpaquePointer?) -> Int32 {
        SCADFastSceneAddPart(scene, parent, name, color, leaf)
    }
    func sceneFree(_ scene: OpaquePointer) { SCADFastSceneFree(scene) }
}

private final class SCADBRepBackend: SCADGeometryBackend {
    var usesAnalyticalCurvedBRep: Bool { true }
    func makeBox(dx: Double, dy: Double, dz: Double, centered: Bool) -> OpaquePointer? {
        SCADMakeBox(dx, dy, dz, centered ? 1 : 0)
    }
    func makeSphere(r: Double, segments: Int32) -> OpaquePointer? {
        SCADMakeSphere(r, segments)
    }
    func makeCylinder(h: Double, r1: Double, r2: Double, centered: Bool, segments: Int32) -> OpaquePointer? {
        SCADMakeCylinder(h, r1, r2, centered ? 1 : 0, segments)
    }
    func makePolyhedron(points: [Double], pointCount: Int32, indices: [Int32], counts: [Int32], faceCount: Int32) -> OpaquePointer? {
        SCADMakePolyhedron(points, pointCount, indices, counts, faceCount)
    }
    func fromTriangles(_ positions: UnsafeBufferPointer<Float>) -> OpaquePointer? {
        SCADFromTriangles(positions.baseAddress, positions.count)
    }
    func makeCircle2D(r: Double, segments: Int32) -> OpaquePointer? {
        SCADMakeCircle2D(r, segments)
    }
    func makeSquare2D(dx: Double, dy: Double, centered: Bool) -> OpaquePointer? {
        SCADMakeSquare2D(dx, dy, centered ? 1 : 0)
    }
    func makePolygon2D(points: [Double], pointCount: Int32, indices: [Int32]?, counts: [Int32]?, ringCount: Int32, nonZeroFill: Bool) -> OpaquePointer? {
        let fill: Int32 = nonZeroFill ? 1 : 0
        if let indices, let counts {
            return SCADMakePolygon2D(points, pointCount, indices, counts, ringCount, fill)
        }
        return SCADMakePolygon2D(points, pointCount, nil, nil, 0, fill)
    }
    func linearExtrude(_ shape2D: OpaquePointer, height: Double, centered: Bool, twist: Double,
                       scaleX: Double, scaleY: Double, slices: Int32, token: OpaquePointer?) -> OpaquePointer? {
        SCADLinearExtrude(shape2D, height, centered ? 1 : 0, twist, scaleX, scaleY, slices, token)
    }
    func rotateExtrude(_ shape2D: OpaquePointer, angle: Double, segments: Int32, token: OpaquePointer?) -> OpaquePointer? {
        SCADRotateExtrude(shape2D, angle, segments, token)
    }
    func projection2D(_ shape3D: OpaquePointer, cut: Bool, token: OpaquePointer?) -> OpaquePointer? {
        SCADProjection2D(shape3D, cut ? 1 : 0, token)
    }
    func offset2D(_ shape2D: OpaquePointer, delta: Double, roundJoin: Bool, segments: Int32, token: OpaquePointer?) -> OpaquePointer? {
        SCADOffset2D(shape2D, delta, roundJoin ? 1 : 0, segments, token)
    }
    func transform(_ shape: OpaquePointer, matrix: [Double]) -> OpaquePointer? {
        SCADTransform(shape, matrix)
    }
    func boolean(op: Int32, shapes: [SCADShapeBox], token: OpaquePointer?) throws -> OpaquePointer? {
        guard let list = SCADListCreate() else { throw ExplorerError("Not enough memory for boolean operation.") }
        defer { SCADListFree(list) }
        for s in shapes { SCADListAdd(list, s.ptr) }
        return withExtendedLifetime(shapes) { SCADBoolean(op, list, token) }
    }
    func hull(shapes: [SCADShapeBox], token: OpaquePointer?) throws -> OpaquePointer? {
        guard let list = SCADListCreate() else { throw ExplorerError("Not enough memory for hull.") }
        defer { SCADListFree(list) }
        for s in shapes { SCADListAdd(list, s.ptr) }
        return withExtendedLifetime(shapes) { SCADHull(list, token) }
    }
    func minkowski(_ a: OpaquePointer, _ b: OpaquePointer, token: OpaquePointer?) -> OpaquePointer? {
        SCADMinkowski(a, b, token)
    }
    func shapeIsEmpty(_ shape: OpaquePointer) -> Bool { SCADShapeIsEmpty(shape) != 0 }
    func shapeIs2D(_ shape: OpaquePointer) -> Bool { SCADShapeIs2D(shape) != 0 }
    func freeShape(_ shape: OpaquePointer) { SCADFreeShape(shape) }
    func sceneCreate() -> OpaquePointer? { SCADSceneCreate() }
    func sceneAddPart(_ scene: OpaquePointer, parent: Int32, name: String, color: Int32, leaf: OpaquePointer?) -> Int32 {
        SCADSceneAddPart(scene, parent, name, color, leaf)
    }
    func sceneFree(_ scene: OpaquePointer) { SCADSceneFree(scene) }
}

private final class SCADEvaluatedScene {
    let rawScene: OpaquePointer
    private let backend: any SCADGeometryBackend
    init(_ rawScene: OpaquePointer, backend: any SCADGeometryBackend) {
        self.rawScene = rawScene
        self.backend = backend
    }
    deinit { backend.sceneFree(rawScene) }
}

private final class SCADShapeBox {
    let ptr: OpaquePointer
    private let backend: any SCADGeometryBackend
    init(_ ptr: OpaquePointer?, backend: any SCADGeometryBackend) throws {
        guard let ptr else { throw ExplorerError("Not enough memory to build OpenSCAD geometry.") }
        self.ptr = ptr
        self.backend = backend
    }
    var isEmpty: Bool { backend.shapeIsEmpty(ptr) }
    var is2D: Bool { backend.shapeIs2D(ptr) }
    deinit { backend.freeShape(ptr) }
}

private struct SCADNodeResult {
    let shape: SCADShapeBox?
    let color: Int?
    let name: String
    let isRoot: Bool
    let isBackground: Bool
    let children: [SCADNodeResult]
}

private struct SCADFunctionClosure {
    let params: [SCADParamDecl]
    let body: SCADExpr
    let lexicalEnv: SCADEnv
}

private struct SCADModuleClosure {
    let params: [SCADParamDecl]
    let body: SCADStmt
    let lexicalEnv: SCADEnv
}

private struct SCADChildContext {
    let stmts: [SCADStmt]
    let env: SCADEnv
}

private final class SCADEnvArena {
    private var cyclicEnvs: [SCADEnv] = []
    private var trackedIDs = Set<ObjectIdentifier>()

    func track(_ env: SCADEnv) {
        if trackedIDs.insert(ObjectIdentifier(env)).inserted {
            cyclicEnvs.append(env)
        }
    }

    func clearAll() {
        for env in cyclicEnvs {
            env.vars.removeAll(keepingCapacity: false)
            env.functions.removeAll(keepingCapacity: false)
            env.modules.removeAll(keepingCapacity: false)
            env.childContext = nil
        }
        cyclicEnvs.removeAll(keepingCapacity: false)
        trackedIDs.removeAll(keepingCapacity: false)
    }
}

private final class SCADEnv {
    private static let countLock = NSLock()
    private static var liveCount = 0

    static var activeCount: Int {
        countLock.lock()
        defer { countLock.unlock() }
        return liveCount
    }

    var vars: [String: SCADValue]
    var functions: [String: SCADFunctionClosure]
    var modules: [String: SCADModuleClosure]
    var childContext: SCADChildContext?

    init(vars: [String: SCADValue] = [:],
         functions: [String: SCADFunctionClosure] = [:],
         modules: [String: SCADModuleClosure] = [:],
         childContext: SCADChildContext? = nil) {
        self.vars = vars
        self.functions = functions
        self.modules = modules
        self.childContext = childContext
        Self.countLock.lock()
        Self.liveCount += 1
        Self.countLock.unlock()
    }

    deinit {
        Self.countLock.lock()
        Self.liveCount -= 1
        Self.countLock.unlock()
    }

    func childScope() -> SCADEnv {
        SCADEnv(vars: vars, functions: functions, modules: modules, childContext: childContext)
    }

    func dynamicCallScope(from caller: SCADEnv) -> SCADEnv {
        var merged = vars
        for (k, v) in caller.vars where k.hasPrefix("$") {
            merged[k] = v
        }
        return SCADEnv(vars: merged, functions: functions, modules: modules, childContext: childContext)
    }
}

extension SCADDocument {
    // Regression-test hook for verifying that SCADEnv ↔ closure retain cycles are broken after evaluation.
    static var liveEnvCountForTesting: Int { SCADEnv.activeCount }
}

private final class SCADEvaluator {
    private let backend: any SCADGeometryBackend
    private let folder: URL?
    private let overrides: [String: SCADValue]
    private let isPreview: Bool
    private let cancellation: CADCancellation?
    private let envArena = SCADEnvArena()
    private var includedPaths = Set<String>()
    private var steps = 0
    private var expressionSteps = 0
    private var depth = 0
    // Keep geometry, statement and iteration work bounded independently of coordinate arithmetic.
    private let maxSteps = 300_000
    private let maxExpressionSteps = 2_000_000
    private let maxDepth = 80
    private(set) var console: [String] = []
    private var rngState: UInt64 = 0x9E37_79B9_7F4A_7C15

    init(backend: any SCADGeometryBackend, folder: URL?, overrides: [String: SCADValue],
         isPreview: Bool, cancellation: CADCancellation?) {
        self.backend = backend
        self.folder = folder
        self.overrides = overrides
        self.isPreview = isPreview
        self.cancellation = cancellation
    }

    private func tick() throws {
        steps += 1
        if (steps & 255) == 0 {
            try checkCancellation()
        }
        if steps > maxSteps {
            throw ExplorerError("This OpenSCAD script exceeded the evaluation step limit (possible infinite loop).")
        }
    }

    private func checkCancellation() throws {
        if Task.isCancelled || CADCancelIsRequested(cancellation?.token) != 0 {
            throw CancellationError()
        }
    }

    func buildScene(_ stmts: [SCADStmt]) throws -> SCADEvaluatedScene {
        defer { envArena.clearAll() }
        try checkCancellation()
        let rootEnv = SCADEnv(vars: [
            "PI": .number(.pi),
            "$fn": .number(0),
            "$fa": .number(12),
            "$fs": .number(2),
            "$t": .number(0),
            "$preview": .bool(isPreview),
            "$children": .number(0)
        ])
        envArena.track(rootEnv)
        let expanded = try expandIncludes(stmts, in: folder, into: rootEnv, isTopLevel: true)
        let nodes = try evalBlock(expanded, env: rootEnv, applyTopOverrides: true)

        // If any node (or descendant) used the '!' root modifier, render only those subtrees.
        let rootsOnly = collectRootMarked(nodes)
        let finalNodes = rootsOnly.isEmpty ? nodes : rootsOnly

        guard let rawScene = backend.sceneCreate() else {
            throw ExplorerError("Not enough memory to assemble the OpenSCAD scene.")
        }
        let wrapped = SCADEvaluatedScene(rawScene, backend: backend)
        for node in finalNodes {
            emitSceneParts(node, parent: -1, inheritedColor: nil, into: rawScene)
        }
        return wrapped
    }

    private func collectRootMarked(_ nodes: [SCADNodeResult]) -> [SCADNodeResult] {
        var found: [SCADNodeResult] = []
        for node in nodes {
            if node.isRoot {
                found.append(node)
            } else if !node.children.isEmpty {
                found.append(contentsOf: collectRootMarked(node.children))
            }
        }
        return found
    }

    private func hasRenderableGeometry(_ node: SCADNodeResult) -> Bool {
        if let shape = node.shape, !shape.isEmpty { return true }
        return node.children.contains(where: hasRenderableGeometry)
    }

    private func emitSceneParts(_ node: SCADNodeResult, parent: Int32, inheritedColor: Int?, into rawScene: OpaquePointer) {
        let color = node.color ?? inheritedColor
        if !node.children.isEmpty {
            guard hasRenderableGeometry(node) else { return }
            let groupID = backend.sceneAddPart(rawScene, parent: parent, name: node.name, color: Int32(color ?? -1), leaf: nil)
            for child in node.children {
                emitSceneParts(child, parent: groupID, inheritedColor: color, into: rawScene)
            }
        } else if let shape = node.shape, !shape.isEmpty {
            _ = backend.sceneAddPart(rawScene, parent: parent, name: node.name, color: Int32(color ?? -1), leaf: shape.ptr)
        }
    }

    private func resolveSibling(_ relativePath: String, in baseFolder: URL?) throws -> URL {
        guard let baseFolder else {
            throw ExplorerError("Cannot load “\(relativePath)” without access to the containing folder.")
        }
        let target = baseFolder.appendingPathComponent(relativePath).standardizedFileURL
        guard Files.samePath(target, baseFolder) || Files.isInside(target, baseFolder) else {
            throw ExplorerError("OpenSCAD files cannot reference paths outside their folder (“\(relativePath)”).")
        }
        guard Files.fm.fileExists(atPath: target.path) else {
            throw ExplorerError("Referenced file “\(relativePath)” was not found next to this OpenSCAD file.")
        }
        return target
    }

    private func expandIncludes(_ stmts: [SCADStmt], in currentFolder: URL?, into env: SCADEnv, isTopLevel: Bool) throws -> [SCADStmt] {
        var result: [SCADStmt] = []
        for stmt in stmts {
            switch stmt {
            case let .includeFile(rel):
                let fileURL = try resolveSibling(rel, in: currentFolder)
                let canon = fileURL.resolvingSymlinksInPath().path
                guard !includedPaths.contains(canon) else { continue }
                includedPaths.insert(canon)
                defer { includedPaths.remove(canon) }
                let doc = try PlainTextFile.load(fileURL)
                let parsed = try SCADParser.parse(doc.text)
                let sub = try expandIncludes(parsed, in: fileURL.deletingLastPathComponent(), into: env, isTopLevel: false)
                result.append(contentsOf: sub)
            case let .useFile(rel):
                let fileURL = try resolveSibling(rel, in: currentFolder)
                let canon = "use:" + fileURL.resolvingSymlinksInPath().path
                guard !includedPaths.contains(canon) else { continue }
                includedPaths.insert(canon)
                defer { includedPaths.remove(canon) }
                let doc = try PlainTextFile.load(fileURL)
                let parsed = try SCADParser.parse(doc.text)
                let useEnv = SCADEnv(vars: env.vars)
                envArena.track(useEnv)
                let sub = try expandIncludes(parsed, in: fileURL.deletingLastPathComponent(), into: useEnv, isTopLevel: false)
                try registerDefinitionsAndVars(sub, env: useEnv, applyOverrides: false)
                for (k, fn) in useEnv.functions { env.functions[k] = fn }
                for (k, mod) in useEnv.modules { env.modules[k] = mod }
            default:
                result.append(stmt)
            }
        }
        _ = isTopLevel
        return result
    }

    private func registerDefinitionsAndVars(_ stmts: [SCADStmt], env: SCADEnv, applyOverrides: Bool) throws {
        // Pre-register functions and modules so forward references inside the same scope work.
        var definedClosure = false
        for stmt in stmts {
            switch stmt {
            case let .functionDef(name, params, body):
                env.functions[name] = SCADFunctionClosure(params: params, body: body, lexicalEnv: env)
                definedClosure = true
            case let .moduleDef(name, params, body):
                env.modules[name] = SCADModuleClosure(params: params, body: body, lexicalEnv: env)
                definedClosure = true
            default:
                break
            }
        }
        if definedClosure { envArena.track(env) }
        // Evaluate all assignments in this scope in order (so later assignments and Customizer overrides win).
        for stmt in stmts {
            if case let .assignment(name, expr) = stmt {
                if applyOverrides, let forced = overrides[name] {
                    env.vars[name] = forced
                } else {
                    env.vars[name] = try evalExpr(expr, env: env)
                }
            }
        }
        if applyOverrides {
            for (k, v) in overrides where env.vars[k] == nil {
                env.vars[k] = v
            }
        }
    }

    private func evalBlock(_ stmts: [SCADStmt], env: SCADEnv, applyTopOverrides: Bool = false) throws -> [SCADNodeResult] {
        try tick()
        let local = applyTopOverrides ? env : env.childScope()
        try registerDefinitionsAndVars(stmts, env: local, applyOverrides: applyTopOverrides)
        var out: [SCADNodeResult] = []
        for stmt in stmts {
            out.append(contentsOf: try evalStmt(stmt, env: local))
        }
        return out
    }

    private func groupIfMultiple(_ nodes: [SCADNodeResult], name: String) -> [SCADNodeResult] {
        guard nodes.count > 1 else { return nodes }
        let active = nodes.filter { !$0.isBackground }
        let bg = nodes.filter(\.isBackground)
        guard active.count > 1 else { return active + bg }
        let group = SCADNodeResult(
            shape: nil,
            color: nil,
            name: name,
            isRoot: active.contains(where: \.isRoot),
            isBackground: false,
            children: active
        )
        return [group] + bg
    }

    private func evalStmt(_ stmt: SCADStmt, env: SCADEnv) throws -> [SCADNodeResult] {
        try tick()
        switch stmt {
        case .empty, .assignment, .functionDef, .moduleDef, .includeFile, .useFile:
            return []
        case let .block(list):
            // A `{ ... }` block is an implicit union group so `difference()`/`intersection()` treat it as one child.
            let nodes = try evalBlock(list, env: env)
            return groupIfMultiple(nodes, name: "group")
        case let .ifStmt(cond, thenBranch, elseBranch):
            if try evalExpr(cond, env: env).isTruthy {
                return try evalStmt(thenBranch, env: env.childScope())
            } else if let elseBranch {
                return try evalStmt(elseBranch, env: env.childScope())
            }
            return []
        case let .letStmt(bindings, body):
            let sub = env.childScope()
            for (name, expr) in bindings {
                sub.vars[name] = try evalExpr(expr, env: sub)
            }
            return try evalStmt(body, env: sub)
        case let .forStmt(intersection, bindings, body):
            var iterations: [[SCADNodeResult]] = []
            try runForBindings(bindings, index: 0, env: env.childScope()) { loopEnv in
                let stepNodes = try evalStmt(body, env: loopEnv)
                if !stepNodes.isEmpty { iterations.append(stepNodes) }
            }
            if !intersection {
                // OpenSCAD `for(...)` produces a single implicit union group when used as a child of `difference()`/`intersection()`.
                return groupIfMultiple(iterations.flatMap { $0 }, name: "for")
            }
            guard !iterations.isEmpty else { return [] }
            var shapes: [SCADShapeBox] = []
            for group in iterations {
                let u = try combineNodes(group, op: 0)
                shapes.append(u)
            }
            let inter = try booleanBox(op: 2, shapes: shapes)
            return inter.isEmpty ? [] : [SCADNodeResult(shape: inter, color: nil, name: "intersection_for", isRoot: false, isBackground: false, children: [])]
        case let .moduleCall(modifiers, name, args, children, callLine):
            if modifiers.contains(.disable) { return [] }
            var results = try evalModuleCall(name: name, args: args, children: children, env: env, line: callLine)
            let isRoot = modifiers.contains(.root)
            let isBg = modifiers.contains(.background)
            let highlight = modifiers.contains(.highlight) ? 0xFF5577 : nil
            if isRoot || isBg || highlight != nil {
                results = results.map { node in
                    SCADNodeResult(
                        shape: node.shape,
                        color: node.color ?? highlight,
                        name: node.name,
                        isRoot: node.isRoot || isRoot,
                        isBackground: node.isBackground || isBg,
                        children: node.children
                    )
                }
            }
            return results
        }
    }

    private func runForBindings(_ bindings: [(String, SCADExpr)], index: Int, env: SCADEnv,
                                body: (SCADEnv) throws -> Void) throws {
        try tick()
        if index >= bindings.count {
            try body(env)
            return
        }
        let (varName, expr) = bindings[index]
        let sequence = try iterableValues(from: try evalExpr(expr, env: env))
        for item in sequence {
            try tick()
            let next = env.childScope()
            next.vars[varName] = item
            try runForBindings(bindings, index: index + 1, env: next, body: body)
        }
    }

    private func iterableValues(from val: SCADValue) throws -> [SCADValue] {
        switch val {
        case let .list(items):
            return items
        case let .range(start, step, end):
            guard step != 0, start.isFinite, step.isFinite, end.isFinite else { return [] }
            var out: [SCADValue] = []
            var v = start
            let limit = 10_000
            if step > 0 {
                while v <= end + abs(step) * 1e-9 && out.count < limit {
                    out.append(.number(v))
                    v += step
                }
            } else {
                while v >= end - abs(step) * 1e-9 && out.count < limit {
                    out.append(.number(v))
                    v += step
                }
            }
            return out
        case let .string(s):
            return s.map { .string(String($0)) }
        default:
            return []
        }
    }

    // MARK: Argument Binding Helpers

    private struct BoundArgs {
        let positional: [SCADValue]
        let named: [String: SCADValue]

        func get(_ index: Int, _ names: String...) -> SCADValue? {
            for n in names {
                if let v = named[n], v != .undef { return v }
            }
            if index >= 0 && index < positional.count {
                let v = positional[index]
                if v != .undef { return v }
            }
            return nil
        }

        func bool(_ index: Int, _ name: String, default def: Bool = false) -> Bool {
            get(index, name)?.isTruthy ?? def
        }

        func double(_ index: Int, _ names: String..., default def: Double) -> Double {
            for n in names {
                if let v = named[n]?.numberValue { return v }
            }
            if index >= 0, index < positional.count, let v = positional[index].numberValue { return v }
            return def
        }
    }

    private func evaluateCallArgs(_ args: [SCADArg], env: SCADEnv, into scope: SCADEnv? = nil) throws -> BoundArgs {
        var pos: [SCADValue] = []
        var named: [String: SCADValue] = [:]
        for arg in args {
            let v = try evalExpr(arg.expr, env: env)
            if let n = arg.name {
                named[n] = v
                if n.hasPrefix("$") { scope?.vars[n] = v }
            } else {
                pos.append(v)
            }
        }
        return BoundArgs(positional: pos, named: named)
    }

    private func explicitSegments(_ env: SCADEnv) -> Int32 {
        if let fn = env.vars["$fn"]?.numberValue, fn >= 3 {
            let clamped = Int(min(max(fn.rounded(), 3), 360))
            return Int32(clamped)
        }
        return 0
    }

    private func curvedSegments(radius: Double, env: SCADEnv) -> Int32 {
        let explicit = explicitSegments(env)
        if explicit > 0 || backend.usesAnalyticalCurvedBRep {
            return explicit
        }
        let r = abs(radius)
        guard r > 1e-8, r.isFinite else { return 24 }
        let fa = max(env.vars["$fa"]?.numberValue ?? 12.0, 0.5)
        let fs = max(env.vars["$fs"]?.numberValue ?? 2.0, 0.05)
        let byAngle = 360.0 / fa
        let bySize = (r * 2.0 * .pi) / fs
        let segs = Int(ceil(min(byAngle, bySize)))
        return Int32(min(max(segs, 24), 256))
    }

    // MARK: Module Evaluation

    private func evalModuleCall(name: String, args: [SCADArg], children: [SCADStmt],
                                env: SCADEnv, line: Int) throws -> [SCADNodeResult] {
        guard depth < maxDepth else {
            throw ExplorerError("OpenSCAD recursion limit exceeded at ‘\(name)’ (line \(line)).")
        }
        depth += 1
        defer { depth -= 1 }

        // User-defined module takes precedence over built-ins (except children()).
        if name != "children", let userMod = env.modules[name] {
            let callEnv = userMod.lexicalEnv.dynamicCallScope(from: env)
            let bound = try evaluateCallArgs(args, env: env, into: callEnv)
            for (idx, param) in userMod.params.enumerated() {
                if let val = bound.named[param.name] {
                    callEnv.vars[param.name] = val
                } else if idx < bound.positional.count {
                    callEnv.vars[param.name] = bound.positional[idx]
                } else if let def = param.defaultExpr {
                    callEnv.vars[param.name] = try evalExpr(def, env: callEnv)
                } else {
                    callEnv.vars[param.name] = .undef
                }
            }
            callEnv.vars["$children"] = .number(Double(children.count))
            callEnv.childContext = SCADChildContext(stmts: children, env: env)
            let innerNodes: [SCADNodeResult]
            if case let .block(bodyStmts) = userMod.body {
                innerNodes = try evalBlock(bodyStmts, env: callEnv)
            } else {
                innerNodes = try evalStmt(userMod.body, env: callEnv)
            }
            guard !innerNodes.isEmpty else { return [] }
            if innerNodes.count == 1 && innerNodes[0].children.isEmpty {
                let single = innerNodes[0]
                return [SCADNodeResult(shape: single.shape, color: single.color, name: name,
                                       isRoot: single.isRoot, isBackground: single.isBackground, children: [])]
            }
            // Keep multi-part module results as a lazy group node without eager boolean fusion.
            return [SCADNodeResult(shape: nil, color: nil, name: name,
                                   isRoot: innerNodes.contains(where: \.isRoot),
                                   isBackground: innerNodes.allSatisfy(\.isBackground),
                                   children: innerNodes)]
        }

        let callScope = env.childScope()
        let bound = try evaluateCallArgs(args, env: env, into: callScope)

        switch name {
        case "children":
            guard let ctx = env.childContext, !ctx.stmts.isEmpty else { return [] }
            if let sel = bound.get(0) {
                var indices: [Int] = []
                switch sel {
                case let .number(n): indices = [Int(n.rounded())]
                case let .list(items): indices = items.compactMap { $0.numberValue.map { Int($0.rounded()) } }
                case let .range(a, s, b):
                    indices = (try? iterableValues(from: .range(start: a, step: s, end: b)))?.compactMap { $0.numberValue.map { Int($0.rounded()) } } ?? []
                default: break
                }
                var picked: [SCADNodeResult] = []
                for idx in indices where idx >= 0 && idx < ctx.stmts.count {
                    picked.append(contentsOf: try evalStmt(ctx.stmts[idx], env: ctx.env.dynamicCallScope(from: callScope)))
                }
                return picked
            }
            var all: [SCADNodeResult] = []
            for s in ctx.stmts {
                all.append(contentsOf: try evalStmt(s, env: ctx.env.dynamicCallScope(from: callScope)))
            }
            return all

        case "echo":
            recordEcho(args: args, env: env)
            return try evalChildren(children, env: callScope)

        case "assert":
            try checkAssert(bound, line: line)
            return try evalChildren(children, env: callScope)

        // 3D Primitives
        case "cube":
            let centered = bound.bool(1, "center", default: false)
            var dx = 1.0, dy = 1.0, dz = 1.0
            if let sz = bound.get(0, "size") {
                if let n = sz.numberValue { dx = n; dy = n; dz = n }
                else if case let .list(v) = sz {
                    dx = v.indices.contains(0) ? (v[0].numberValue ?? 1) : 1
                    dy = v.indices.contains(1) ? (v[1].numberValue ?? 1) : 1
                    dz = v.indices.contains(2) ? (v[2].numberValue ?? 1) : 1
                }
            }
            let box = try SCADShapeBox(backend.makeBox(dx: dx, dy: dy, dz: dz, centered: centered), backend: backend)
            return box.isEmpty ? [] : [leafNode(box, name: "cube")]

        case "sphere":
            let r: Double
            if let d = bound.named["d"]?.numberValue { r = d * 0.5 }
            else { r = bound.double(0, "r", default: 1.0) }
            let box = try SCADShapeBox(backend.makeSphere(r: r, segments: curvedSegments(radius: r, env: callScope)), backend: backend)
            return box.isEmpty ? [] : [leafNode(box, name: "sphere")]

        case "cylinder":
            let h = bound.double(0, "h", default: 1.0)
            // OpenSCAD accepts both cylinder(h, r1, r2, center) and cylinder(h, r, center).
            let thirdIsBool: Bool = {
                guard bound.positional.count == 3, case .bool = bound.positional[2] else { return false }
                return true
            }()
            let baseR: Double = {
                if let d = bound.named["d"]?.numberValue { return d * 0.5 }
                if let r = bound.named["r"]?.numberValue { return r }
                if bound.positional.count >= 2, (bound.positional.count < 3 || thirdIsBool),
                   let r = bound.positional[1].numberValue { return r }
                return 1.0
            }()
            let r1: Double = {
                if let d1 = bound.named["d1"]?.numberValue { return d1 * 0.5 }
                if let r1 = bound.named["r1"]?.numberValue { return r1 }
                if bound.positional.count >= 3, !thirdIsBool, let p1 = bound.positional[1].numberValue { return p1 }
                return baseR
            }()
            let r2: Double = {
                if let d2 = bound.named["d2"]?.numberValue { return d2 * 0.5 }
                if let r2 = bound.named["r2"]?.numberValue { return r2 }
                if bound.positional.count >= 3, !thirdIsBool, let p2 = bound.positional[2].numberValue { return p2 }
                return baseR
            }()
            let centered = bound.named["center"]?.isTruthy
                ?? (thirdIsBool ? bound.positional[2].isTruthy : (bound.positional.count >= 4 ? bound.positional[3].isTruthy : false))
            let segs = curvedSegments(radius: max(r1, r2), env: callScope)
            let box = try SCADShapeBox(backend.makeCylinder(h: h, r1: r1, r2: r2, centered: centered, segments: segs), backend: backend)
            return box.isEmpty ? [] : [leafNode(box, name: "cylinder")]

        case "polyhedron":
            guard case let .list(rawPts)? = bound.get(0, "points"),
                  case let .list(rawFaces)? = bound.get(1, "faces", "triangles") else { return [] }
            var pts: [Double] = []
            pts.reserveCapacity(rawPts.count * 3)
            for item in rawPts {
                guard case let .list(coords) = item, coords.count >= 3 else { return [] }
                pts.append(coords[0].numberValue ?? 0)
                pts.append(coords[1].numberValue ?? 0)
                pts.append(coords[2].numberValue ?? 0)
            }
            var indices: [Int32] = []
            var counts: [Int32] = []
            for face in rawFaces {
                guard case let .list(ring) = face, ring.count >= 3 else { continue }
                counts.append(Int32(ring.count))
                for v in ring { indices.append(Int32((v.numberValue ?? 0).rounded())) }
            }
            let box = try SCADShapeBox(
                backend.makePolyhedron(points: pts, pointCount: Int32(rawPts.count), indices: indices, counts: counts, faceCount: Int32(counts.count)),
                backend: backend
            )
            return box.isEmpty ? [] : [leafNode(box, name: "polyhedron")]

        // 2D Primitives
        case "circle":
            let r: Double
            if let d = bound.named["d"]?.numberValue { r = d * 0.5 }
            else { r = bound.double(0, "r", default: 1.0) }
            let box = try SCADShapeBox(backend.makeCircle2D(r: r, segments: curvedSegments(radius: r, env: callScope)), backend: backend)
            return box.isEmpty ? [] : [leafNode(box, name: "circle")]

        case "square":
            let centered = bound.bool(1, "center", default: false)
            var dx = 1.0, dy = 1.0
            if let sz = bound.get(0, "size") {
                if let n = sz.numberValue { dx = n; dy = n }
                else if case let .list(v) = sz {
                    dx = v.indices.contains(0) ? (v[0].numberValue ?? 1) : 1
                    dy = v.indices.contains(1) ? (v[1].numberValue ?? 1) : 1
                }
            }
            let box = try SCADShapeBox(backend.makeSquare2D(dx: dx, dy: dy, centered: centered), backend: backend)
            return box.isEmpty ? [] : [leafNode(box, name: "square")]

        case "polygon":
            guard case let .list(rawPts)? = bound.get(0, "points") else { return [] }
            var pts: [Double] = []
            pts.reserveCapacity(rawPts.count * 2)
            for item in rawPts {
                guard case let .list(coords) = item, coords.count >= 2 else { return [] }
                pts.append(coords[0].numberValue ?? 0)
                pts.append(coords[1].numberValue ?? 0)
            }
            if case let .list(rawPaths)? = bound.get(1, "paths"), !rawPaths.isEmpty {
                var indices: [Int32] = []
                var counts: [Int32] = []
                if case .list = rawPaths[0] {
                    for ringVal in rawPaths {
                        guard case let .list(ring) = ringVal, ring.count >= 3 else { continue }
                        counts.append(Int32(ring.count))
                        for v in ring { indices.append(Int32((v.numberValue ?? 0).rounded())) }
                    }
                } else {
                    counts.append(Int32(rawPaths.count))
                    for v in rawPaths { indices.append(Int32((v.numberValue ?? 0).rounded())) }
                }
                let box = try SCADShapeBox(
                    backend.makePolygon2D(points: pts, pointCount: Int32(rawPts.count), indices: indices, counts: counts, ringCount: Int32(counts.count), nonZeroFill: false),
                    backend: backend
                )
                return box.isEmpty ? [] : [leafNode(box, name: "polygon")]
            }
            let box = try SCADShapeBox(
                backend.makePolygon2D(points: pts, pointCount: Int32(rawPts.count), indices: nil, counts: nil, ringCount: 0, nonZeroFill: false),
                backend: backend
            )
            return box.isEmpty ? [] : [leafNode(box, name: "polygon")]

        case "text":
            let content: String = {
                if case let .string(s)? = bound.get(0, "text", "t") { return s }
                return bound.get(0, "text", "t")?.stringDisplay ?? ""
            }()
            let size = bound.double(1, "size", default: 10.0)
            let fontName: String? = {
                if case let .string(f)? = bound.get(2, "font") { return f }
                return nil
            }()
            let halign: String = {
                if case let .string(h)? = bound.get(3, "halign") { return h }
                return "left"
            }()
            let valign: String = {
                if case let .string(v)? = bound.get(4, "valign") { return v }
                return "baseline"
            }()
            let spacing = bound.double(5, "spacing", default: 1.0)
            guard let box = try buildText2D(content, size: size, fontSpec: fontName,
                                            halign: halign, valign: valign, spacing: spacing) else { return [] }
            return box.isEmpty ? [] : [leafNode(box, name: "text")]

        case "import":
            guard case let .string(rel)? = bound.get(0, "file"), !rel.isEmpty else { return [] }
            let fileURL = try resolveSibling(rel, in: folder)
            let box = try importGeometry(fileURL)
            return box.isEmpty ? [] : [leafNode(box, name: fileURL.deletingPathExtension().lastPathComponent)]

        // Extrusions, Offset & Projection
        case "linear_extrude":
            let childNodes = try evalChildren(children, env: callScope)
            guard !childNodes.isEmpty else { return [] }
            let base2D = try combineNodes(childNodes, op: 0)
            let h = bound.double(0, "height", default: 100.0)
            let centered = bound.bool(1, "center", default: false)
            let twist = bound.double(3, "twist", default: 0.0)
            let slices = Int32((bound.double(4, "slices", default: 0.0)).rounded())
            var sx = 1.0, sy = 1.0
            if let sc = bound.get(5, "scale") {
                if let n = sc.numberValue { sx = n; sy = n }
                else if case let .list(v) = sc {
                    sx = v.indices.contains(0) ? (v[0].numberValue ?? 1) : 1
                    sy = v.indices.contains(1) ? (v[1].numberValue ?? sx) : sx
                }
            }
            let ptr = withExtendedLifetime((base2D, cancellation)) {
                backend.linearExtrude(base2D.ptr, height: h, centered: centered, twist: twist,
                                      scaleX: sx, scaleY: sy, slices: slices, token: cancellation?.token)
            }
            let box = try SCADShapeBox(ptr, backend: backend)
            try checkCancellation()
            return box.isEmpty ? [] : [leafNode(box, name: "linear_extrude", color: firstColor(childNodes))]

        case "rotate_extrude":
            let childNodes = try evalChildren(children, env: callScope)
            guard !childNodes.isEmpty else { return [] }
            let base2D = try combineNodes(childNodes, op: 0)
            let angle = bound.double(0, "angle", default: 360.0)
            let ptr = withExtendedLifetime((base2D, cancellation)) {
                backend.rotateExtrude(base2D.ptr, angle: angle, segments: explicitSegments(callScope), token: cancellation?.token)
            }
            let box = try SCADShapeBox(ptr, backend: backend)
            try checkCancellation()
            return box.isEmpty ? [] : [leafNode(box, name: "rotate_extrude", color: firstColor(childNodes))]

        case "offset":
            let childNodes = try evalChildren(children, env: callScope)
            guard !childNodes.isEmpty else { return [] }
            let base2D = try combineNodes(childNodes, op: 0)
            let roundJoin: Bool
            let delta: Double
            if let r = bound.named["r"]?.numberValue {
                delta = r
                roundJoin = true
            } else if let d = bound.named["delta"]?.numberValue {
                delta = d
                roundJoin = false
            } else {
                delta = bound.double(0, "r", default: 0)
                roundJoin = true
            }
            let segs = roundJoin ? curvedSegments(radius: abs(delta), env: callScope) : 0
            let ptr = withExtendedLifetime((base2D, cancellation)) {
                backend.offset2D(base2D.ptr, delta: delta, roundJoin: roundJoin, segments: segs, token: cancellation?.token)
            }
            let box = try SCADShapeBox(ptr, backend: backend)
            try checkCancellation()
            return box.isEmpty ? [] : [leafNode(box, name: "offset", color: firstColor(childNodes))]

        case "projection":
            let childNodes = try evalChildren(children, env: callScope)
            guard !childNodes.isEmpty else { return [] }
            let base3D = try combineNodes(childNodes, op: 0)
            let cut = bound.bool(0, "cut", default: false)
            let ptr = withExtendedLifetime((base3D, cancellation)) {
                backend.projection2D(base3D.ptr, cut: cut, token: cancellation?.token)
            }
            let box = try SCADShapeBox(ptr, backend: backend)
            try checkCancellation()
            return box.isEmpty ? [] : [leafNode(box, name: "projection", color: firstColor(childNodes))]

        // Transforms & Color
        case "translate":
            let childNodes = try evalChildren(children, env: callScope)
            let v = vector3(bound.get(0, "v"), default: (0, 0, 0))
            let m: [Double] = [1, 0, 0, v.0,
                               0, 1, 0, v.1,
                               0, 0, 1, v.2,
                               0, 0, 0, 1]
            return try transformNodes(childNodes, matrix: m)

        case "scale":
            let childNodes = try evalChildren(children, env: callScope)
            let s: (Double, Double, Double) = {
                if let val = bound.get(0, "v") {
                    if let n = val.numberValue { return (n, n, n) }
                    return vector3(val, default: (1, 1, 1))
                }
                return (1, 1, 1)
            }()
            let m: [Double] = [s.0, 0, 0, 0,
                               0, s.1, 0, 0,
                               0, 0, s.2, 0,
                               0, 0, 0, 1]
            return try transformNodes(childNodes, matrix: m)

        case "mirror":
            let childNodes = try evalChildren(children, env: callScope)
            let v = vector3(bound.get(0, "v"), default: (1, 0, 0))
            let len2 = v.0 * v.0 + v.1 * v.1 + v.2 * v.2
            guard len2 > 1e-12 else { return childNodes }
            let nx = v.0 / len2.squareRoot(), ny = v.1 / len2.squareRoot(), nz = v.2 / len2.squareRoot()
            let m: [Double] = [
                1 - 2 * nx * nx, -2 * nx * ny, -2 * nx * nz, 0,
                -2 * ny * nx, 1 - 2 * ny * ny, -2 * ny * nz, 0,
                -2 * nz * nx, -2 * nz * ny, 1 - 2 * nz * nz, 0,
                0, 0, 0, 1
            ]
            return try transformNodes(childNodes, matrix: m)

        case "rotate":
            let childNodes = try evalChildren(children, env: callScope)
            let m = rotationMatrix(bound)
            return try transformNodes(childNodes, matrix: m)

        case "multmatrix":
            let childNodes = try evalChildren(children, env: callScope)
            guard case let .list(rows)? = bound.get(0, "m"), rows.count >= 3 else { return childNodes }
            var m: [Double] = [1, 0, 0, 0,
                               0, 1, 0, 0,
                               0, 0, 1, 0,
                               0, 0, 0, 1]
            for r in 0..<min(rows.count, 3) {
                if case let .list(cols) = rows[r] {
                    for c in 0..<min(cols.count, 4) {
                        m[r * 4 + c] = cols[c].numberValue ?? m[r * 4 + c]
                    }
                }
            }
            return try transformNodes(childNodes, matrix: m)

        case "color":
            let childNodes = try evalChildren(children, env: callScope)
            let parsedColor = parseColor(bound)
            guard let parsedColor else { return childNodes }
            return childNodes.map { applyColor(parsedColor, to: $0) }

        // CSG Booleans, Hull & Minkowski
        case "union":
            let childNodes = try evalChildren(children, env: callScope)
            let active = childNodes.filter { !$0.isBackground }
            let bg = childNodes.filter(\.isBackground)
            guard !active.isEmpty else { return bg }
            if active.count == 1 { return active + bg }
            let group = SCADNodeResult(
                shape: nil,
                color: nil,
                name: "union",
                isRoot: active.contains(where: \.isRoot),
                isBackground: false,
                children: active
            )
            return [group] + bg

        case "render":
            let childNodes = try evalChildren(children, env: callScope)
            let active = childNodes.filter { !$0.isBackground }
            let bg = childNodes.filter(\.isBackground)
            guard !active.isEmpty else { return bg }
            let box = try combineNodes(active, op: 0)
            let out = box.isEmpty ? [] : [leafNode(box, name: "render", color: firstColor(active))]
            return out + bg

        case "difference":
            let childNodes = try evalChildren(children, env: callScope)
            let active = childNodes.filter { !$0.isBackground }
            let bg = collectBackgroundNodes(childNodes)
            guard let first = active.first else { return bg }
            if active.count == 1 { return [first] + bg }
            let base = try combineNodes([first], op: 0)
            guard !base.isEmpty else { return bg }
            let tools = collectLeafShapes(Array(active.dropFirst()))
            if tools.isEmpty {
                return [leafNode(base, name: "difference", color: first.color ?? firstColor([first]))] + bg
            }
            let box = try booleanBox(op: 1, shapes: [base] + tools)
            let out = box.isEmpty ? [] : [leafNode(box, name: "difference", color: first.color ?? firstColor([first]))]
            return out + bg

        case "intersection":
            let childNodes = try evalChildren(children, env: callScope)
            let active = childNodes.filter { !$0.isBackground }
            let bg = collectBackgroundNodes(childNodes)
            guard !active.isEmpty else { return bg }
            var shapes: [SCADShapeBox] = []
            for n in active {
                let s = try combineNodes([n], op: 0)
                if s.isEmpty { return bg }
                shapes.append(s)
            }
            let box = try booleanBox(op: 2, shapes: shapes)
            let out = box.isEmpty ? [] : [leafNode(box, name: "intersection", color: firstColor(active))]
            return out + bg

        case "hull":
            let childNodes = try evalChildren(children, env: callScope)
            let active = childNodes.filter { !$0.isBackground }
            let leaves = collectLeafShapes(active)
            guard !leaves.isEmpty else { return [] }
            let ptr = try withExtendedLifetime(cancellation) {
                try backend.hull(shapes: leaves, token: cancellation?.token)
            }
            let box = try SCADShapeBox(ptr, backend: backend)
            try checkCancellation()
            return box.isEmpty ? [] : [leafNode(box, name: "hull", color: firstColor(active))]

        case "minkowski":
            let childNodes = try evalChildren(children, env: callScope).filter { !$0.isBackground }
            guard let first = childNodes.first else { return [] }
            var acc = try combineNodes([first], op: 0)
            for next in childNodes.dropFirst() {
                let rhs = try combineNodes([next], op: 0)
                let ptr = withExtendedLifetime((acc, rhs, cancellation)) {
                    backend.minkowski(acc.ptr, rhs.ptr, token: cancellation?.token)
                }
                acc = try SCADShapeBox(ptr, backend: backend)
                try checkCancellation()
            }
            return acc.isEmpty ? [] : [leafNode(acc, name: "minkowski", color: firstColor(childNodes))]

        default:
            // Unknown module: evaluate its children rather than failing hard so decorative helper calls degrade gracefully.
            return try evalChildren(children, env: callScope)
        }
    }

    private func evalChildren(_ stmts: [SCADStmt], env: SCADEnv) throws -> [SCADNodeResult] {
        var out: [SCADNodeResult] = []
        for s in stmts {
            out.append(contentsOf: try evalStmt(s, env: env.childScope()))
        }
        return out
    }

    private func leafNode(_ shape: SCADShapeBox, name: String, color: Int? = nil) -> SCADNodeResult {
        SCADNodeResult(shape: shape, color: color, name: name, isRoot: false, isBackground: false, children: [])
    }

    private func firstColor(_ nodes: [SCADNodeResult]) -> Int? {
        for n in nodes {
            if let c = n.color { return c }
            if let sub = firstColor(n.children) { return sub }
        }
        return nil
    }

    private func applyColor(_ color: Int, to node: SCADNodeResult) -> SCADNodeResult {
        SCADNodeResult(
            shape: node.shape,
            color: color,
            name: node.name,
            isRoot: node.isRoot,
            isBackground: node.isBackground,
            children: node.children.map { applyColor(color, to: $0) }
        )
    }

    private func collectLeafShapes(_ nodes: [SCADNodeResult]) -> [SCADShapeBox] {
        var out: [SCADShapeBox] = []
        func visit(_ node: SCADNodeResult) {
            if node.isBackground { return }
            if !node.children.isEmpty {
                for c in node.children { visit(c) }
            } else if let s = node.shape, !s.isEmpty {
                out.append(s)
            }
        }
        for n in nodes { visit(n) }
        return out
    }

    private func collectBackgroundNodes(_ nodes: [SCADNodeResult]) -> [SCADNodeResult] {
        var out: [SCADNodeResult] = []
        func visit(_ node: SCADNodeResult) {
            if node.isBackground {
                out.append(node)
            } else {
                for c in node.children { visit(c) }
            }
        }
        for n in nodes { visit(n) }
        return out
    }

    private func combineNodes(_ nodes: [SCADNodeResult], op: Int32) throws -> SCADShapeBox {
        let shapes = collectLeafShapes(nodes)
        if shapes.count == 1 && op == 0 { return shapes[0] }
        return try booleanBox(op: op, shapes: shapes)
    }

    private func booleanBox(op: Int32, shapes: [SCADShapeBox]) throws -> SCADShapeBox {
        guard !shapes.isEmpty else {
            return try SCADShapeBox(backend.makeBox(dx: 0, dy: 0, dz: 0, centered: false), backend: backend)
        }
        let ptr = try withExtendedLifetime(cancellation) {
            try backend.boolean(op: op, shapes: shapes, token: cancellation?.token)
        }
        let box = try SCADShapeBox(ptr, backend: backend)
        try checkCancellation()
        return box
    }

    private func transformNodes(_ nodes: [SCADNodeResult], matrix: [Double]) throws -> [SCADNodeResult] {
        try nodes.map { try transformSingle($0, matrix: matrix) }
    }

    private func transformSingle(_ node: SCADNodeResult, matrix: [Double]) throws -> SCADNodeResult {
        let transformedShape: SCADShapeBox?
        if let s = node.shape, !s.isEmpty {
            let ptr = withExtendedLifetime(s) { backend.transform(s.ptr, matrix: matrix) }
            transformedShape = try SCADShapeBox(ptr, backend: backend)
        } else {
            transformedShape = nil
        }
        let transformedChildren = try node.children.map { try transformSingle($0, matrix: matrix) }
        return SCADNodeResult(
            shape: transformedShape,
            color: node.color,
            name: node.name,
            isRoot: node.isRoot,
            isBackground: node.isBackground,
            children: transformedChildren
        )
    }

    private func vector3(_ val: SCADValue?, default def: (Double, Double, Double)) -> (Double, Double, Double) {
        guard case let .list(items)? = val else { return def }
        let x = items.indices.contains(0) ? (items[0].numberValue ?? def.0) : def.0
        let y = items.indices.contains(1) ? (items[1].numberValue ?? def.1) : def.1
        let z = items.indices.contains(2) ? (items[2].numberValue ?? def.2) : def.2
        return (x, y, z)
    }

    private func rotationMatrix(_ bound: BoundArgs) -> [Double] {
        let deg2rad = Double.pi / 180.0
        if let aVal = bound.get(0, "a") {
            if case let .list(euler) = aVal {
                let rx = (euler.indices.contains(0) ? (euler[0].numberValue ?? 0) : 0) * deg2rad
                let ry = (euler.indices.contains(1) ? (euler[1].numberValue ?? 0) : 0) * deg2rad
                let rz = (euler.indices.contains(2) ? (euler[2].numberValue ?? 0) : 0) * deg2rad
                let cx = cos(rx), sx = sin(rx)
                let cy = cos(ry), sy = sin(ry)
                let cz = cos(rz), sz = sin(rz)
                // OpenSCAD Euler order: Rz(rz) * Ry(ry) * Rx(rx)
                return [
                    cz * cy, cz * sy * sx - sz * cx, cz * sy * cx + sz * sx, 0,
                    sz * cy, sz * sy * sx + cz * cx, sz * sy * cx - cz * sx, 0,
                    -sy,     cy * sx,                cy * cx,                0,
                    0,       0,                      0,                      1
                ]
            }
            if let deg = aVal.numberValue {
                let axis = vector3(bound.get(1, "v"), default: (0, 0, 1))
                let len = (axis.0 * axis.0 + axis.1 * axis.1 + axis.2 * axis.2).squareRoot()
                guard len > 1e-12 else { return [1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1] }
                let ux = axis.0 / len, uy = axis.1 / len, uz = axis.2 / len
                let rad = deg * deg2rad
                let c = cos(rad), s = sin(rad), t = 1 - c
                return [
                    t * ux * ux + c,      t * ux * uy - s * uz, t * ux * uz + s * uy, 0,
                    t * uy * ux + s * uz, t * uy * uy + c,      t * uy * uz - s * ux, 0,
                    t * uz * ux - s * uy, t * uz * uy + s * ux, t * uz * uz + c,      0,
                    0,                    0,                    0,                    1
                ]
            }
        }
        return [1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1]
    }

    private func parseColor(_ bound: BoundArgs) -> Int? {
        guard let c = bound.get(0, "c") else { return nil }
        switch c {
        case let .list(rgb) where rgb.count >= 3:
            let r = Int((min(max(rgb[0].numberValue ?? 0, 0), 1) * 255).rounded())
            let g = Int((min(max(rgb[1].numberValue ?? 0, 0), 1) * 255).rounded())
            let b = Int((min(max(rgb[2].numberValue ?? 0, 0), 1) * 255).rounded())
            return (r << 16) | (g << 8) | b
        case let .string(raw):
            let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if s.hasPrefix("#") {
                let hex = String(s.dropFirst())
                if hex.count == 6 || hex.count == 8, let v = Int(hex.prefix(6), radix: 16) {
                    return v
                }
                if hex.count == 3, let v = Int(hex, radix: 16) {
                    let r = ((v >> 8) & 0xF) * 17
                    let g = ((v >> 4) & 0xF) * 17
                    let b = (v & 0xF) * 17
                    return (r << 16) | (g << 8) | b
                }
            }
            return Self.namedColors[s]
        default:
            return nil
        }
    }

    private static let namedColors: [String: Int] = [
        "red": 0xFF0000, "green": 0x008000, "lime": 0x00FF00, "blue": 0x0000FF,
        "yellow": 0xFFFF00, "cyan": 0x00FFFF, "aqua": 0x00FFFF, "magenta": 0xFF00FF, "fuchsia": 0xFF00FF,
        "orange": 0xFFA500, "darkorange": 0xFF8C00, "coral": 0xFF7F50, "tomato": 0xFF6347, "salmon": 0xFA8072,
        "purple": 0x800080, "violet": 0xEE82EE, "indigo": 0x4B0082, "pink": 0xFFC0CB, "hotpink": 0xFF69B4,
        "white": 0xFFFFFF, "black": 0x1A1A1A, "gray": 0x808080, "grey": 0x808080,
        "lightgray": 0xD3D3D3, "lightgrey": 0xD3D3D3, "darkgray": 0xA9A9A9, "darkgrey": 0xA9A9A9,
        "dimgray": 0x696969, "dimgrey": 0x696969, "silver": 0xC0C0C0, "gold": 0xFFD700,
        "steelblue": 0x4682B4, "royalblue": 0x4169E1, "dodgerblue": 0x1E90FF, "skyblue": 0x87CEEB,
        "navy": 0x000080, "teal": 0x008080, "turquoise": 0x40E0D0, "forestgreen": 0x228B22,
        "darkgreen": 0x006400, "olive": 0x808000, "brown": 0xA52A2A, "saddlebrown": 0x8B4513,
        "sienna": 0xA0522D, "tan": 0xD2B48C, "maroon": 0x800000, "crimson": 0xDC143C
    ]

    private func importGeometry(_ url: URL) throws -> SCADShapeBox {
        let ext = url.pathExtension.lowercased()
        if ext == "stl" {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let positions = try STLReader.read(data)
            let ptr = positions.withUnsafeBufferPointer { backend.fromTriangles($0) }
            return try SCADShapeBox(ptr, backend: backend)
        }
        if ext == "3mf" {
            let surfaces = try ThreeMFReader.read(url)
            var all: [Float] = []
            for s in surfaces {
                s.positions.withFloats { all.append(contentsOf: $0) }
            }
            let ptr = all.withUnsafeBufferPointer { backend.fromTriangles($0) }
            return try SCADShapeBox(ptr, backend: backend)
        }
        if CADReader.handles(url.lastPathComponent) {
            let cad = try CADReader.read(url, cancellation: cancellation)
            var all: [Float] = []
            for s in cad.surfaces {
                s.positions.withFloats { all.append(contentsOf: $0) }
            }
            let ptr = all.withUnsafeBufferPointer { backend.fromTriangles($0) }
            return try SCADShapeBox(ptr, backend: backend)
        }
        throw ExplorerError("OpenSCAD import() supports STL, 3MF, STEP and IGES files (“\(url.lastPathComponent)”).")
    }

    // CoreText 2D outline extraction for OpenSCAD text(...)
    private func buildText2D(_ string: String, size: Double, fontSpec: String?,
                             halign: String, valign: String, spacing: Double) throws -> SCADShapeBox? {
        guard !string.isEmpty, size > 1e-6, size.isFinite else { return nil }
        // In OpenSCAD, 'size' is roughly cap/ascent height in mm; CoreText point size ~ size * 1.32 matches well.
        let ptSize = CGFloat(size * 1.32)
        let family = fontSpec?.split(separator: ":").first.map(String.init)?.trimmingCharacters(in: .whitespaces)
        let isBold = fontSpec?.lowercased().contains("bold") == true
        var ctFont: CTFont
        if let family, !family.isEmpty {
            ctFont = CTFontCreateWithName(family as CFString, ptSize, nil)
        } else {
            ctFont = CTFontCreateUIFontForLanguage(.system, ptSize, nil) ?? CTFontCreateWithName("Helvetica" as CFString, ptSize, nil)
        }
        if isBold, let bolded = CTFontCreateCopyWithSymbolicTraits(ctFont, ptSize, nil, .traitBold, .traitBold) {
            ctFont = bolded
        }

        let attrStr = NSAttributedString(string: string, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): ctFont
        ])
        let line = CTLineCreateWithAttributedString(attrStr)
        let runs = CTLineGetGlyphRuns(line) as? [CTRun] ?? []

        let combined = CGMutablePath()
        var extraAdvance: CGFloat = 0
        let extraFactor = CGFloat(max(spacing, 0.1) - 1.0)

        for run in runs {
            let attributes = CTRunGetAttributes(run) as NSDictionary
            guard let value = attributes[kCTFontAttributeName as String] else { continue }
            let runFont = value as! CTFont
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            var glyphs = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            var advances = [CGSize](repeating: .zero, count: count)
            CTRunGetGlyphs(run, CFRangeMake(0, count), &glyphs)
            CTRunGetPositions(run, CFRangeMake(0, count), &positions)
            CTRunGetAdvances(run, CFRangeMake(0, count), &advances)
            for idx in 0..<count {
                if let glyphPath = CTFontCreatePathForGlyph(runFont, glyphs[idx], nil) {
                    let transform = CGAffineTransform(translationX: positions[idx].x + extraAdvance, y: positions[idx].y)
                    combined.addPath(glyphPath, transform: transform)
                }
                extraAdvance += advances[idx].width * extraFactor
            }
        }

        let bounds = combined.boundingBoxOfPath
        guard !bounds.isNull, !bounds.isEmpty, bounds.width.isFinite, bounds.height.isFinite else { return nil }

        let dx: CGFloat
        switch halign.lowercased() {
        case "center": dx = -(bounds.minX + bounds.width * 0.5)
        case "right": dx = -bounds.maxX
        default: dx = 0
        }
        let dy: CGFloat
        switch valign.lowercased() {
        case "top": dy = -bounds.maxY
        case "center": dy = -(bounds.minY + bounds.height * 0.5)
        case "bottom": dy = -bounds.minY
        default: dy = 0 // baseline
        }

        var rings: [[(Double, Double)]] = []
        var currentRing: [(Double, Double)] = []
        var currentPt = CGPoint.zero
        var startPt = CGPoint.zero

        combined.applyWithBlock { elemPtr in
            let elem = elemPtr.pointee
            let pts = elem.points
            switch elem.type {
            case .moveToPoint:
                if currentRing.count >= 3 { rings.append(currentRing) }
                currentRing.removeAll(keepingCapacity: true)
                currentPt = pts[0]
                startPt = currentPt
                currentRing.append((Double(currentPt.x + dx), Double(currentPt.y + dy)))
            case .addLineToPoint:
                currentPt = pts[0]
                currentRing.append((Double(currentPt.x + dx), Double(currentPt.y + dy)))
            case .addQuadCurveToPoint:
                let c = pts[0], end = pts[1]
                let steps = 8
                for s in 1...steps {
                    let t = CGFloat(s) / CGFloat(steps)
                    let mt = 1 - t
                    let x = mt * mt * currentPt.x + 2 * mt * t * c.x + t * t * end.x
                    let y = mt * mt * currentPt.y + 2 * mt * t * c.y + t * t * end.y
                    currentRing.append((Double(x + dx), Double(y + dy)))
                }
                currentPt = end
            case .addCurveToPoint:
                let c1 = pts[0], c2 = pts[1], end = pts[2]
                let steps = 10
                for s in 1...steps {
                    let t = CGFloat(s) / CGFloat(steps)
                    let mt = 1 - t
                    let x = mt*mt*mt*currentPt.x + 3*mt*mt*t*c1.x + 3*mt*t*t*c2.x + t*t*t*end.x
                    let y = mt*mt*mt*currentPt.y + 3*mt*mt*t*c1.y + 3*mt*t*t*c2.y + t*t*t*end.y
                    currentRing.append((Double(x + dx), Double(y + dy)))
                }
                currentPt = end
            case .closeSubpath:
                if currentRing.count >= 3 { rings.append(currentRing) }
                currentRing.removeAll(keepingCapacity: true)
                currentPt = startPt
            @unknown default:
                break
            }
        }
        if currentRing.count >= 3 { rings.append(currentRing) }
        guard !rings.isEmpty else { return nil }

        var flatPts: [Double] = []
        var indices: [Int32] = []
        var counts: [Int32] = []
        var totalPts = 0
        for ring in rings {
            counts.append(Int32(ring.count))
            for (x, y) in ring {
                flatPts.append(x)
                flatPts.append(y)
                indices.append(Int32(totalPts))
                totalPts += 1
            }
        }
        let ptr = backend.makePolygon2D(points: flatPts, pointCount: Int32(totalPts), indices: indices, counts: counts, ringCount: Int32(counts.count), nonZeroFill: true)
        return try SCADShapeBox(ptr, backend: backend)
    }

    // MARK: Expression Evaluation

    private func evalExpr(_ expr: SCADExpr, env: SCADEnv) throws -> SCADValue {
        expressionSteps += 1
        if (expressionSteps & 255) == 0 { try checkCancellation() }
        if expressionSteps > maxExpressionSteps {
            throw ExplorerError("This OpenSCAD script exceeded the expression evaluation limit.")
        }
        switch expr {
        case let .literal(v):
            return v
        case let .variable(name):
            return env.vars[name] ?? .undef
        case let .unary(op, sub):
            let v = try evalExpr(sub, env: env)
            switch op {
            case .plus: return v.numberValue.map(SCADValue.number) ?? .undef
            case .negate:
                if let n = v.numberValue { return .number(-n) }
                if case let .list(items) = v {
                    let neg = items.map { $0.numberValue.map { SCADValue.number(-$0) } ?? .undef }
                    return .list(neg)
                }
                return .undef
            case .not:
                return .bool(!v.isTruthy)
            }
        case let .ternary(cond, a, b):
            return try evalExpr(cond, env: env).isTruthy ? try evalExpr(a, env: env) : try evalExpr(b, env: env)
        case let .binary(op, lhsExpr, rhsExpr):
            if op == .and {
                let l = try evalExpr(lhsExpr, env: env)
                if !l.isTruthy { return .bool(false) }
                return .bool(try evalExpr(rhsExpr, env: env).isTruthy)
            }
            if op == .or {
                let l = try evalExpr(lhsExpr, env: env)
                if l.isTruthy { return .bool(true) }
                return .bool(try evalExpr(rhsExpr, env: env).isTruthy)
            }
            let l = try evalExpr(lhsExpr, env: env)
            let r = try evalExpr(rhsExpr, env: env)
            return evalBinary(op, l, r)
        case let .index(baseExpr, idxExpr):
            let base = try evalExpr(baseExpr, env: env)
            guard let idx = try evalExpr(idxExpr, env: env).numberValue.map({ Int($0.rounded()) }), idx >= 0 else {
                return .undef
            }
            switch base {
            case let .list(items):
                return idx < items.count ? items[idx] : .undef
            case let .string(s):
                guard idx < s.count else { return .undef }
                let ch = s[s.index(s.startIndex, offsetBy: idx)]
                return .string(String(ch))
            case let .range(a, step, b):
                return [0: .number(a), 1: .number(step), 2: .number(b)][idx] ?? .undef
            default:
                return .undef
            }
        case let .member(baseExpr, field):
            let base = try evalExpr(baseExpr, env: env)
            guard case let .list(items) = base else { return .undef }
            switch field {
            case "x": return items.count > 0 ? items[0] : .undef
            case "y": return items.count > 1 ? items[1] : .undef
            case "z": return items.count > 2 ? items[2] : .undef
            default: return .undef
            }
        case let .range(start, step, end):
            guard let a = try evalExpr(start, env: env).numberValue,
                  let b = try evalExpr(end, env: env).numberValue else { return .undef }
            let s: Double
            if let step {
                guard let sv = try evalExpr(step, env: env).numberValue else { return .undef }
                s = sv
            } else {
                s = 1.0
            }
            return .range(start: a, step: s, end: b)
        case let .list(items):
            var out: [SCADValue] = []
            for item in items {
                try evalListItem(item, env: env, into: &out)
            }
            return .list(out)
        case let .letExpr(bindings, body):
            let sub = env.childScope()
            for (k, ex) in bindings {
                sub.vars[k] = try evalExpr(ex, env: sub)
            }
            return try evalExpr(body, env: sub)
        case let .echoExpr(args, body):
            recordEcho(args: args, env: env)
            return try body.map { try evalExpr($0, env: env) } ?? .undef
        case let .assertExpr(args, body):
            let bound = try evaluateCallArgs(args, env: env)
            try checkAssert(bound, line: 0)
            return try body.map { try evalExpr($0, env: env) } ?? .undef
        case let .call(name, args):
            return try evalFunctionCall(name: name, args: args, env: env)
        }
    }

    private func evalListItem(_ item: SCADListItem, env: SCADEnv, into out: inout [SCADValue]) throws {
        try tick()
        switch item {
        case let .expr(e):
            out.append(try evalExpr(e, env: env))
        case let .each(e):
            let v = try evalExpr(e, env: env)
            if case .undef = v { return }
            let expanded = try iterableValues(from: v)
            if !expanded.isEmpty { out.append(contentsOf: expanded) }
            else if case .list = v {}
            else { out.append(v) }
        case let .letItem(bindings, body):
            let sub = env.childScope()
            for (k, ex) in bindings { sub.vars[k] = try evalExpr(ex, env: sub) }
            try evalListItem(body, env: sub, into: &out)
        case let .ifItem(cond, thenItem, elseItem):
            if try evalExpr(cond, env: env).isTruthy {
                try evalListItem(thenItem, env: env.childScope(), into: &out)
            } else if let elseItem {
                try evalListItem(elseItem, env: env.childScope(), into: &out)
            }
        case let .forLoop(bindings, body):
            try runForBindings(bindings, index: 0, env: env.childScope()) { loopEnv in
                try self.evalListItem(body, env: loopEnv, into: &out)
            }
        case let .cForLoop(initBindings, condition, stepBindings, body):
            let loopEnv = env.childScope()
            for (k, ex) in initBindings { loopEnv.vars[k] = try evalExpr(ex, env: loopEnv) }
            var guardCount = 0
            while try evalExpr(condition, env: loopEnv).isTruthy {
                try tick()
                guardCount += 1
                if guardCount > 10_000 { break }
                try evalListItem(body, env: loopEnv, into: &out)
                var nextVals: [(String, SCADValue)] = []
                for (k, ex) in stepBindings { nextVals.append((k, try evalExpr(ex, env: loopEnv))) }
                for (k, v) in nextVals { loopEnv.vars[k] = v }
            }
        }
    }

    private func evalBinary(_ op: SCADBinaryOp, _ l: SCADValue, _ r: SCADValue) -> SCADValue {
        switch op {
        case .eq: return .bool(l == r)
        case .neq: return .bool(l != r)
        case .lt: return compare(l, r).map { .bool($0 < 0) } ?? .bool(false)
        case .lte: return compare(l, r).map { .bool($0 <= 0) } ?? .bool(false)
        case .gt: return compare(l, r).map { .bool($0 > 0) } ?? .bool(false)
        case .gte: return compare(l, r).map { .bool($0 >= 0) } ?? .bool(false)
        case .add:
            if let a = l.numberValue, let b = r.numberValue { return .number(a + b) }
            if case let .list(la) = l, case let .list(lb) = r {
                let c = min(la.count, lb.count)
                return .list((0..<c).map { evalBinary(.add, la[$0], lb[$0]) })
            }
            return .undef
        case .sub:
            if let a = l.numberValue, let b = r.numberValue { return .number(a - b) }
            if case let .list(la) = l, case let .list(lb) = r {
                let c = min(la.count, lb.count)
                return .list((0..<c).map { evalBinary(.sub, la[$0], lb[$0]) })
            }
            return .undef
        case .mul:
            if let a = l.numberValue, let b = r.numberValue { return .number(a * b) }
            if let a = l.numberValue, case let .list(lb) = r {
                return .list(lb.map { evalBinary(.mul, .number(a), $0) })
            }
            if case let .list(la) = l, let b = r.numberValue {
                return .list(la.map { evalBinary(.mul, $0, .number(b)) })
            }
            if case let .list(la) = l, case let .list(lb) = r, !la.isEmpty, !lb.isEmpty {
                // Vector dot product if both are 1D numeric vectors of equal length.
                if la.count == lb.count, la.allSatisfy({ $0.numberValue != nil }), lb.allSatisfy({ $0.numberValue != nil }) {
                    let sum = zip(la, lb).reduce(0.0) { $0 + ($1.0.numberValue ?? 0) * ($1.1.numberValue ?? 0) }
                    return .number(sum)
                }
                // Matrix * Vector
                if case .list = la[0], lb.allSatisfy({ $0.numberValue != nil }) {
                    var res: [SCADValue] = []
                    for row in la {
                        guard case let .list(rItems) = row, rItems.count == lb.count else { return .undef }
                        let s = zip(rItems, lb).reduce(0.0) { $0 + ($1.0.numberValue ?? 0) * ($1.1.numberValue ?? 0) }
                        res.append(.number(s))
                    }
                    return .list(res)
                }
            }
            return .undef
        case .div:
            if let a = l.numberValue, let b = r.numberValue { return b == 0 ? .undef : .number(a / b) }
            if case let .list(la) = l, let b = r.numberValue, b != 0 {
                return .list(la.map { evalBinary(.div, $0, .number(b)) })
            }
            return .undef
        case .mod:
            if let a = l.numberValue, let b = r.numberValue, b != 0 {
                return .number(a.truncatingRemainder(dividingBy: b))
            }
            return .undef
        case .pow:
            if let a = l.numberValue, let b = r.numberValue {
                let p = Foundation.pow(a, b)
                return p.isFinite ? .number(p) : .undef
            }
            return .undef
        case .and, .or:
            return .undef
        }
    }

    private func compare(_ l: SCADValue, _ r: SCADValue) -> Int? {
        if let a = l.numberValue, let b = r.numberValue {
            return a < b ? -1 : (a > b ? 1 : 0)
        }
        if case let .string(a) = l, case let .string(b) = r {
            return a < b ? -1 : (a > b ? 1 : 0)
        }
        if case let .bool(a) = l, case let .bool(b) = r {
            let ia = a ? 1 : 0, ib = b ? 1 : 0
            return ia < ib ? -1 : (ia > ib ? 1 : 0)
        }
        return nil
    }

    private func evalFunctionCall(name: String, args: [SCADArg], env: SCADEnv) throws -> SCADValue {
        guard depth < maxDepth else {
            throw ExplorerError("OpenSCAD function recursion limit exceeded at ‘\(name)’.")
        }
        depth += 1
        defer { depth -= 1 }

        if let userFn = env.functions[name] {
            let callEnv = userFn.lexicalEnv.dynamicCallScope(from: env)
            let bound = try evaluateCallArgs(args, env: env, into: callEnv)
            for (idx, param) in userFn.params.enumerated() {
                if let val = bound.named[param.name] {
                    callEnv.vars[param.name] = val
                } else if idx < bound.positional.count {
                    callEnv.vars[param.name] = bound.positional[idx]
                } else if let def = param.defaultExpr {
                    callEnv.vars[param.name] = try evalExpr(def, env: callEnv)
                } else {
                    callEnv.vars[param.name] = .undef
                }
            }
            return try evalExpr(userFn.body, env: callEnv)
        }

        let bound = try evaluateCallArgs(args, env: env)
        let deg2rad = Double.pi / 180.0
        let rad2deg = 180.0 / Double.pi

        switch name {
        case "sin": return bound.get(0)?.numberValue.map { .number(Foundation.sin($0 * deg2rad)) } ?? .undef
        case "cos": return bound.get(0)?.numberValue.map { .number(Foundation.cos($0 * deg2rad)) } ?? .undef
        case "tan": return bound.get(0)?.numberValue.map { .number(Foundation.tan($0 * deg2rad)) } ?? .undef
        case "asin":
            guard let x = bound.get(0)?.numberValue, x >= -1, x <= 1 else { return .undef }
            return .number(Foundation.asin(x) * rad2deg)
        case "acos":
            guard let x = bound.get(0)?.numberValue, x >= -1, x <= 1 else { return .undef }
            return .number(Foundation.acos(x) * rad2deg)
        case "atan":
            return bound.get(0)?.numberValue.map { .number(Foundation.atan($0) * rad2deg) } ?? .undef
        case "atan2":
            guard let y = bound.get(0)?.numberValue, let x = bound.get(1)?.numberValue else { return .undef }
            return .number(Foundation.atan2(y, x) * rad2deg)
        case "abs": return bound.get(0)?.numberValue.map { .number(Swift.abs($0)) } ?? .undef
        case "sign":
            guard let x = bound.get(0)?.numberValue else { return .undef }
            return .number(x > 0 ? 1 : (x < 0 ? -1 : 0))
        case "ceil": return bound.get(0)?.numberValue.map { .number(Foundation.ceil($0)) } ?? .undef
        case "floor": return bound.get(0)?.numberValue.map { .number(Foundation.floor($0)) } ?? .undef
        case "round": return bound.get(0)?.numberValue.map { .number(Foundation.round($0)) } ?? .undef
        case "sqrt":
            guard let x = bound.get(0)?.numberValue, x >= 0 else { return .undef }
            return .number(x.squareRoot())
        case "exp": return bound.get(0)?.numberValue.map { .number(Foundation.exp($0)) } ?? .undef
        case "ln":
            guard let x = bound.get(0)?.numberValue, x > 0 else { return .undef }
            return .number(Foundation.log(x))
        case "log":
            if let base = bound.get(0)?.numberValue, let val = bound.get(1)?.numberValue, base > 0, val > 0 {
                return .number(Foundation.log(val) / Foundation.log(base))
            }
            guard let x = bound.get(0)?.numberValue, x > 0 else { return .undef }
            return .number(Foundation.log10(x))
        case "pow":
            guard let a = bound.get(0)?.numberValue, let b = bound.get(1)?.numberValue else { return .undef }
            let p = Foundation.pow(a, b)
            return p.isFinite ? .number(p) : .undef
        case "min":
            let nums = numericListArgs(bound)
            return nums.min().map(SCADValue.number) ?? .undef
        case "max":
            let nums = numericListArgs(bound)
            return nums.max().map(SCADValue.number) ?? .undef
        case "norm":
            guard case let .list(v)? = bound.get(0) else { return .undef }
            var sum = 0.0
            for item in v {
                guard let d = item.numberValue else { return .undef }
                sum += d * d
            }
            return .number(sum.squareRoot())
        case "cross":
            guard case let .list(a)? = bound.get(0), case let .list(b)? = bound.get(1) else { return .undef }
            if a.count == 3 && b.count == 3,
               let ax = a[0].numberValue, let ay = a[1].numberValue, let az = a[2].numberValue,
               let bx = b[0].numberValue, let by = b[1].numberValue, let bz = b[2].numberValue {
                return .list([.number(ay * bz - az * by), .number(az * bx - ax * bz), .number(ax * by - ay * bx)])
            }
            if a.count == 2 && b.count == 2,
               let ax = a[0].numberValue, let ay = a[1].numberValue,
               let bx = b[0].numberValue, let by = b[1].numberValue {
                return .number(ax * by - ay * bx)
            }
            return .undef
        case "len":
            switch bound.get(0) {
            case let .list(v)?: return .number(Double(v.count))
            case let .string(s)?: return .number(Double(s.count))
            default: return .undef
            }
        case "concat":
            var out: [SCADValue] = []
            for arg in bound.positional {
                if case let .list(items) = arg { out.append(contentsOf: items) }
                else { out.append(arg) }
            }
            return .list(out)
        case "str":
            return .string(bound.positional.map(\.stringDisplay).joined())
        case "chr":
            var str = ""
            for arg in bound.positional {
                if let n = arg.numberValue, n >= 0, let sc = UnicodeScalar(UInt32(n.rounded())) {
                    str.unicodeScalars.append(sc)
                } else if case let .list(items) = arg {
                    for it in items {
                        if let n = it.numberValue, n >= 0, let sc = UnicodeScalar(UInt32(n.rounded())) {
                            str.unicodeScalars.append(sc)
                        }
                    }
                }
            }
            return .string(str)
        case "ord":
            if case let .string(s)? = bound.get(0), let first = s.unicodeScalars.first {
                return .number(Double(first.value))
            }
            return .undef
        case "lookup":
            guard let key = bound.get(0)?.numberValue, case let .list(rows)? = bound.get(1) else { return .undef }
            var pairs: [(Double, Double)] = []
            for r in rows {
                if case let .list(kv) = r, kv.count >= 2, let k = kv[0].numberValue, let v = kv[1].numberValue {
                    pairs.append((k, v))
                }
            }
            pairs.sort { $0.0 < $1.0 }
            guard let first = pairs.first, let last = pairs.last else { return .undef }
            if key <= first.0 { return .number(first.1) }
            if key >= last.0 { return .number(last.1) }
            for i in 0..<(pairs.count - 1) {
                let (k0, v0) = pairs[i], (k1, v1) = pairs[i + 1]
                if key >= k0 && key <= k1 {
                    let t = (k1 == k0) ? 0 : (key - k0) / (k1 - k0)
                    return .number(v0 + t * (v1 - v0))
                }
            }
            return .undef
        case "rands":
            guard let lo = bound.get(0)?.numberValue,
                  let hi = bound.get(1)?.numberValue,
                  let cnt = bound.get(2)?.numberValue else { return .undef }
            if let seed = bound.get(3)?.numberValue {
                rngState = UInt64(bitPattern: Int64(seed * 1000)) ^ 0x9E37_79B9_7F4A_7C15
                if rngState == 0 { rngState = 1 }
            }
            let count = min(max(Int(cnt.rounded()), 0), 10_000)
            var out: [SCADValue] = []
            out.reserveCapacity(count)
            for _ in 0..<count {
                rngState ^= rngState << 13
                rngState ^= rngState >> 7
                rngState ^= rngState << 17
                let u = Double(rngState & 0x1F_FFFF_FFFF_FFFF) / Double(0x1F_FFFF_FFFF_FFFF)
                out.append(.number(lo + u * (hi - lo)))
            }
            return .list(out)
        case "is_undef":
            return .bool((bound.positional.first ?? .undef) == .undef)
        case "is_bool":
            if case .bool? = bound.get(0) { return .bool(true) }
            return .bool(false)
        case "is_num":
            return .bool(bound.get(0)?.numberValue != nil)
        case "is_string":
            if case .string? = bound.get(0) { return .bool(true) }
            return .bool(false)
        case "is_list":
            if case .list? = bound.get(0) { return .bool(true) }
            return .bool(false)
        case "version":
            return .list([.number(2024), .number(1), .number(0)])
        case "version_num":
            return .number(20240100)
        default:
            return .undef
        }
    }

    private func numericListArgs(_ bound: BoundArgs) -> [Double] {
        if bound.positional.count == 1, case let .list(items) = bound.positional[0] {
            return items.compactMap(\.numberValue)
        }
        return bound.positional.compactMap(\.numberValue)
    }

    private func recordEcho(args: [SCADArg], env: SCADEnv) {
        guard console.count < 200 else { return }
        var parts: [String] = []
        for arg in args {
            let v = (try? evalExpr(arg.expr, env: env)) ?? .undef
            if let name = arg.name {
                parts.append("\(name) = \(v.literalSource)")
            } else {
                parts.append(v.literalSource)
            }
        }
        console.append("ECHO: " + parts.joined(separator: ", "))
    }

    private func checkAssert(_ bound: BoundArgs, line: Int) throws {
        let cond = bound.get(0, "condition") ?? .bool(false)
        if !cond.isTruthy {
            let msg = bound.get(1, "message")?.stringDisplay ?? "Assertion failed"
            let loc = line > 0 ? " (line \(line))" : ""
            throw ExplorerError("OpenSCAD assert\(loc): \(msg)")
        }
    }
}
