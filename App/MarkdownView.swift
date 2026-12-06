import Foundation
import UIKit
import WebKit

// Renders Markdown (.md, .markdown, etc.) as clean, offline, XSS-safe HTML with full GFM table,
// task-list, fenced-code, callout, heading, list, blockquote, and YAML frontmatter support.
enum MarkdownDocument {
    static let extensions: Set<String> = ["md", "markdown", "mdown", "mkd", "mkdn"]

    private static let maxInlineImageBytes = 4 * 1024 * 1024
    private static let inlineImageMIME: [String: String] = [
        "png": "image/png",
        "jpg": "image/jpeg",
        "jpeg": "image/jpeg",
        "gif": "image/gif",
        "webp": "image/webp"
    ]

    static func handles(_ name: String) -> Bool {
        extensions.contains((name as NSString).pathExtension.lowercased())
    }

    static func renderHTML(_ markdown: String, sourceFolder: URL? = nil) -> String {
        let body = renderBodyHTML(markdown, sourceFolder: sourceFolder)
        return """
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0, viewport-fit=cover">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src data:; base-uri 'none'; form-action 'none';">
        <style>
        \(stylesheet)
        </style>
        </head>
        <body>
        <article class="markdown-body">
        \(body)
        </article>
        </body>
        </html>
        """
    }

    static func renderBodyHTML(_ markdown: String, sourceFolder: URL? = nil) -> String {
        var text = markdown
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let rawLines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var parser = Parser(sourceFolder: sourceFolder)
        let lines = parser.extractReferenceDefinitions(from: rawLines)
        return parser.parseBlocks(lines, allowFrontmatter: true)
    }

    // MARK: - Parser

    private enum TableAlign {
        case none, left, center, right
        var css: String {
            switch self {
            case .none: return ""
            case .left: return " style=\"text-align:left\""
            case .center: return " style=\"text-align:center\""
            case .right: return " style=\"text-align:right\""
            }
        }
    }

    private struct RefLink {
        let url: String
        let title: String?
    }

    private struct ListMarker {
        let indent: Int
        let ordered: Bool
        let startNumber: Int
        let content: String
        let contentColumn: Int
    }

    private struct Parser {
        let sourceFolder: URL?
        var references: [String: RefLink] = [:]
        var usedSlugs: [String: Int] = [:]

        init(sourceFolder: URL?) {
            self.sourceFolder = sourceFolder?.standardizedFileURL.resolvingSymlinksInPath()
        }

        // First pass: collect [id]: url "title" definitions outside fenced code blocks.
        mutating func extractReferenceDefinitions(from lines: [String]) -> [String] {
            var kept: [String] = []
            kept.reserveCapacity(lines.count)
            var activeFence: (char: Character, count: Int)? = nil

            for line in lines {
                if let fence = activeFence {
                    kept.append(line)
                    if isClosingFence(line, char: fence.char, minCount: fence.count) {
                        activeFence = nil
                    }
                    continue
                }
                if let open = openingFence(line) {
                    activeFence = (open.char, open.count)
                    kept.append(line)
                    continue
                }
                if let def = parseReferenceDefinition(line) {
                    if references[def.key] == nil {
                        references[def.key] = RefLink(url: def.url, title: def.title)
                    }
                    continue
                }
                kept.append(line)
            }
            return kept
        }

        private func parseReferenceDefinition(_ line: String) -> (key: String, url: String, title: String?)? {
            guard !line.hasPrefix("    "), !line.hasPrefix("\t") else { return nil }
            let trimmed = stripLeadingSpaces(line, max: 3)
            guard trimmed.hasPrefix("[") else { return nil }
            let chars = Array(trimmed)
            var i = 1
            var labelChars: [Character] = []
            while i < chars.count {
                if chars[i] == "\\", i + 1 < chars.count {
                    labelChars.append(chars[i + 1])
                    i += 2
                    continue
                }
                if chars[i] == "]" { break }
                if chars[i] == "[" || chars[i] == "|" { return nil }
                labelChars.append(chars[i])
                i += 1
            }
            guard i + 1 < chars.count, chars[i] == "]", chars[i + 1] == ":" else { return nil }
            let key = normalizeRefKey(String(labelChars))
            guard !key.isEmpty else { return nil }

            i += 2
            while i < chars.count && (chars[i] == " " || chars[i] == "\t") { i += 1 }
            guard i < chars.count else { return nil }

            let url: String
            if chars[i] == "<" {
                i += 1
                let start = i
                while i < chars.count && chars[i] != ">" && chars[i] != "\n" { i += 1 }
                guard i < chars.count, chars[i] == ">" else { return nil }
                url = String(chars[start..<i])
                i += 1
            } else {
                let start = i
                while i < chars.count && chars[i] != " " && chars[i] != "\t" { i += 1 }
                url = String(chars[start..<i])
            }
            guard !url.isEmpty else { return nil }

            while i < chars.count && (chars[i] == " " || chars[i] == "\t") { i += 1 }
            var title: String? = nil
            if i < chars.count {
                let quote = chars[i]
                let close: Character? = quote == "\"" ? "\"" : (quote == "'" ? "'" : (quote == "(" ? ")" : nil))
                guard let closer = close else { return nil }
                i += 1
                let tStart = i
                while i < chars.count && chars[i] != closer { i += 1 }
                guard i < chars.count, chars[i] == closer else { return nil }
                title = String(chars[tStart..<i])
                i += 1
                while i < chars.count && (chars[i] == " " || chars[i] == "\t") { i += 1 }
                guard i == chars.count else { return nil }
            }
            return (key, url, title)
        }

        // MARK: - Block Parsing

        mutating func parseBlocks(_ lines: [String], allowFrontmatter: Bool = false) -> String {
            var out: [String] = []
            var i = 0

            if allowFrontmatter, let fm = parseFrontmatter(lines) {
                out.append(fm.html)
                i = fm.nextIndex
            }

            while i < lines.count {
                let line = lines[i]

                if line.trimmingCharacters(in: .whitespaces).isEmpty {
                    i += 1
                    continue
                }

                // 1. Fenced code block (``` or ~~~)
                if let fence = openingFence(line) {
                    var body: [String] = []
                    i += 1
                    while i < lines.count {
                        if isClosingFence(lines[i], char: fence.char, minCount: fence.count) {
                            i += 1
                            break
                        }
                        body.append(lines[i])
                        i += 1
                    }
                    out.append(renderCodeBlock(body.joined(separator: "\n"), language: fence.language))
                    continue
                }

                // 2. ATX heading (# ... ######)
                if let heading = parseATXHeading(line) {
                    let slug = uniqueSlug(heading.text)
                    out.append("<h\(heading.level) id=\"\(escapeAttribute(slug))\">\(renderInline(heading.text))</h\(heading.level)>")
                    i += 1
                    continue
                }

                // 3. Horizontal rule (---, ***, ___)
                if isHorizontalRule(line) {
                    out.append("<hr>")
                    i += 1
                    continue
                }

                // 4. GFM pipe table (header row + delimiter row)
                if i + 1 < lines.count,
                   let alignments = parseTableDelimiter(lines[i + 1]),
                   let headerCells = parseTableHeader(lines[i], expectedColumns: alignments.count) {
                    i += 2
                    var bodyRows: [[String]] = []
                    while i < lines.count {
                        let rowLine = lines[i]
                        if rowLine.trimmingCharacters(in: .whitespaces).isEmpty { break }
                        if openingFence(rowLine) != nil || parseATXHeading(rowLine) != nil
                            || isBlockquoteLine(rowLine) || isHorizontalRule(rowLine) { break }
                        if !rowLine.contains("|") { break }
                        let cells = splitTableRow(rowLine)
                        bodyRows.append(cells)
                        i += 1
                    }
                    out.append(renderTable(headers: headerCells, alignments: alignments, rows: bodyRows))
                    continue
                }

                // 5. Blockquote (> ...) and GitHub callout alerts (> [!NOTE])
                if isBlockquoteLine(line) {
                    var quoted: [String] = []
                    while i < lines.count {
                        let current = lines[i]
                        if isBlockquoteLine(current) {
                            quoted.append(stripBlockquotePrefix(current))
                            i += 1
                        } else if current.trimmingCharacters(in: .whitespaces).isEmpty {
                            break
                        } else if openingFence(current) != nil || parseATXHeading(current) != nil
                                    || isHorizontalRule(current) || parseListMarker(current) != nil {
                            break
                        } else {
                            // Lazy continuation line inside blockquote
                            quoted.append(current)
                            i += 1
                        }
                    }
                    out.append(renderBlockquote(quoted))
                    continue
                }

                // 6. Ordered or unordered list (including nested lists & GFM task lists)
                if let firstMarker = parseListMarker(line), firstMarker.indent < 4 {
                    let (listHTML, nextIndex) = parseList(lines, start: i, baseIndent: firstMarker.indent, ordered: firstMarker.ordered)
                    out.append(listHTML)
                    i = nextIndex
                    continue
                }

                // 7. Indented code block (4+ spaces or leading tab)
                if isIndentedCodeLine(line) {
                    var codeLines: [String] = []
                    while i < lines.count {
                        if lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                            codeLines.append("")
                            i += 1
                        } else if isIndentedCodeLine(lines[i]) {
                            codeLines.append(stripCodeIndent(lines[i]))
                            i += 1
                        } else {
                            break
                        }
                    }
                    while codeLines.last == "" { codeLines.removeLast() }
                    out.append(renderCodeBlock(codeLines.joined(separator: "\n"), language: nil))
                    continue
                }

                // 8. Paragraph (or Setext heading if immediately underlined with === or ---)
                var paraLines: [String] = []
                var setextLevel: Int? = nil
                while i < lines.count {
                    let current = lines[i]
                    if current.trimmingCharacters(in: .whitespaces).isEmpty { break }
                    if !paraLines.isEmpty, let lvl = setextUnderlineLevel(current) {
                        setextLevel = lvl
                        i += 1
                        break
                    }
                    if !paraLines.isEmpty {
                        if openingFence(current) != nil || parseATXHeading(current) != nil
                            || isBlockquoteLine(current) || isHorizontalRule(current) {
                            break
                        }
                        if i + 1 < lines.count,
                           let aligns = parseTableDelimiter(lines[i + 1]),
                           parseTableHeader(current, expectedColumns: aligns.count) != nil {
                            break
                        }
                        if let marker = parseListMarker(current), marker.indent < 4,
                           !marker.ordered || marker.startNumber == 1 {
                            break
                        }
                    }
                    paraLines.append(current)
                    i += 1
                }

                if let level = setextLevel {
                    let title = paraLines.map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
                    let slug = uniqueSlug(title)
                    out.append("<h\(level) id=\"\(escapeAttribute(slug))\">\(renderInline(title))</h\(level)>")
                } else if !paraLines.isEmpty {
                    out.append("<p>\(renderParagraphLines(paraLines))</p>")
                }
            }

            return out.joined(separator: "\n")
        }

        // MARK: - Frontmatter

        private func parseFrontmatter(_ lines: [String]) -> (html: String, nextIndex: Int)? {
            guard lines.count >= 3, lines[0].trimmingCharacters(in: .whitespaces) == "---" else { return nil }
            let limit = min(lines.count, 64)
            var endIndex: Int? = nil
            var pairs: [(String, String)] = []
            for j in 1..<limit {
                let trimmed = lines[j].trimmingCharacters(in: .whitespaces)
                if trimmed == "---" || trimmed == "..." {
                    endIndex = j
                    break
                }
                if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
                if lines[j].hasPrefix(" ") || lines[j].hasPrefix("\t") {
                    if !pairs.isEmpty {
                        let last = pairs.removeLast()
                        let addition = trimmed.hasPrefix("- ") ? String(trimmed.dropFirst(2)) : trimmed
                        let merged = last.1.isEmpty ? addition : "\(last.1), \(addition)"
                        pairs.append((last.0, merged))
                        continue
                    }
                    return nil
                }
                guard let colon = trimmed.firstIndex(of: ":") else { return nil }
                let key = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
                guard !key.isEmpty,
                      key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "." }) else {
                    return nil
                }
                let val = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                pairs.append((key, val))
            }
            guard let end = endIndex, !pairs.isEmpty else { return nil }
            let rows = pairs.map { key, val in
                "<tr><th>\(escapeHTML(key))</th><td>\(escapeHTML(val))</td></tr>"
            }.joined(separator: "\n")
            let html = "<div class=\"frontmatter\"><table><tbody>\n\(rows)\n</tbody></table></div>"
            return (html, end + 1)
        }

        // MARK: - Block Helpers

        private func openingFence(_ line: String) -> (char: Character, count: Int, language: String?)? {
            let trimmed = stripLeadingSpaces(line, max: 3)
            guard !line.hasPrefix("    "), let first = trimmed.first, first == "`" || first == "~" else { return nil }
            let count = trimmed.prefix(while: { $0 == first }).count
            guard count >= 3 else { return nil }
            let info = String(trimmed.dropFirst(count)).trimmingCharacters(in: .whitespaces)
            if first == "`" && info.contains("`") { return nil }
            let rawLang = info.split(whereSeparator: { $0.isWhitespace }).first.map(String.init)
            let lang = rawLang.flatMap { token -> String? in
                let cleaned = token.filter { $0.isLetter || $0.isNumber || "_+.#-".contains($0) }
                return cleaned.isEmpty ? nil : cleaned
            }
            return (first, count, lang)
        }

        private func isClosingFence(_ line: String, char: Character, minCount: Int) -> Bool {
            let trimmed = stripLeadingSpaces(line, max: 3)
            guard !line.hasPrefix("    ") else { return false }
            let count = trimmed.prefix(while: { $0 == char }).count
            guard count >= minCount else { return false }
            return trimmed.dropFirst(count).trimmingCharacters(in: .whitespaces).isEmpty
        }

        private func renderCodeBlock(_ code: String, language: String?) -> String {
            let badge = language.map { "<div class=\"code-lang\">\(escapeHTML($0))</div>" } ?? ""
            return "<div class=\"code-block\">\(badge)<pre><code>\(escapeHTML(code))</code></pre></div>"
        }

        private func parseATXHeading(_ line: String) -> (level: Int, text: String)? {
            let trimmed = stripLeadingSpaces(line, max: 3)
            guard !line.hasPrefix("    "), trimmed.hasPrefix("#") else { return nil }
            let hashes = trimmed.prefix(while: { $0 == "#" }).count
            guard (1...6).contains(hashes) else { return nil }
            let rest = trimmed.dropFirst(hashes)
            if let first = rest.first, first != " " && first != "\t" { return nil }
            var body = rest.trimmingCharacters(in: .whitespaces)
            // Strip optional closing ### sequence preceded by whitespace
            var stripped = body
            while stripped.hasSuffix("#") { stripped.removeLast() }
            if stripped.isEmpty {
                body = ""
            } else if stripped.count < body.count && (stripped.hasSuffix(" ") || stripped.hasSuffix("\t")) {
                body = stripped.trimmingCharacters(in: .whitespaces)
            }
            return (hashes, body)
        }

        private func setextUnderlineLevel(_ line: String) -> Int? {
            let trimmed = stripLeadingSpaces(line, max: 3).trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("    "), !trimmed.isEmpty else { return nil }
            if trimmed.allSatisfy({ $0 == "=" }) { return 1 }
            if trimmed.allSatisfy({ $0 == "-" }) { return 2 }
            return nil
        }

        private func isHorizontalRule(_ line: String) -> Bool {
            let trimmed = stripLeadingSpaces(line, max: 3)
            guard !line.hasPrefix("    ") else { return false }
            let compact = trimmed.filter { $0 != " " && $0 != "\t" }
            guard compact.count >= 3, let first = compact.first, first == "-" || first == "*" || first == "_" else {
                return false
            }
            return compact.allSatisfy { $0 == first }
        }

        private func isBlockquoteLine(_ line: String) -> Bool {
            !line.hasPrefix("    ") && stripLeadingSpaces(line, max: 3).hasPrefix(">")
        }

        private func stripBlockquotePrefix(_ line: String) -> String {
            var s = stripLeadingSpaces(line, max: 3)
            if s.hasPrefix(">") { s.removeFirst() }
            if s.hasPrefix(" ") { s.removeFirst() }
            return s
        }

        private mutating func renderBlockquote(_ lines: [String]) -> String {
            if let first = lines.first?.trimmingCharacters(in: .whitespaces) {
                let alerts: [(tag: String, cls: String, title: String)] = [
                    ("[!NOTE]", "note", "Note"),
                    ("[!TIP]", "tip", "Tip"),
                    ("[!IMPORTANT]", "important", "Important"),
                    ("[!WARNING]", "warning", "Warning"),
                    ("[!CAUTION]", "caution", "Caution")
                ]
                for alert in alerts where first.caseInsensitiveCompare(alert.tag) == .orderedSame {
                    let body = parseBlocks(Array(lines.dropFirst()), allowFrontmatter: false)
                    return "<div class=\"callout callout-\(alert.cls)\"><div class=\"callout-title\">\(alert.title)</div>\(body)</div>"
                }
            }
            return "<blockquote>\n\(parseBlocks(lines, allowFrontmatter: false))\n</blockquote>"
        }

        // MARK: - GFM Tables

        private func parseTableDelimiter(_ line: String) -> [TableAlign]? {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, trimmed.contains("-") else { return nil }
            guard trimmed.contains("|") else { return nil }
            let cells = splitTableRow(trimmed)
            guard !cells.isEmpty else { return nil }
            var alignments: [TableAlign] = []
            alignments.reserveCapacity(cells.count)
            for cell in cells {
                let c = cell.trimmingCharacters(in: .whitespaces)
                guard !c.isEmpty else { return nil }
                let left = c.hasPrefix(":")
                let right = c.hasSuffix(":")
                var core = Substring(c)
                if left { core = core.dropFirst() }
                if right && !core.isEmpty { core = core.dropLast() }
                guard !core.isEmpty, core.allSatisfy({ $0 == "-" }) else { return nil }
                if left && right { alignments.append(.center) }
                else if left { alignments.append(.left) }
                else if right { alignments.append(.right) }
                else { alignments.append(.none) }
            }
            return alignments
        }

        private func parseTableHeader(_ line: String, expectedColumns: Int) -> [String]? {
            guard line.contains("|") else { return nil }
            let cells = splitTableRow(line)
            guard cells.count == expectedColumns else { return nil }
            return cells
        }

        // Splits a GFM table row on unescaped '|' while respecting inline `code` spans and `\|` escapes.
        private func splitTableRow(_ line: String) -> [String] {
            var s = line.trimmingCharacters(in: .whitespaces)
            if s.hasPrefix("|") { s.removeFirst() }
            if s.hasSuffix("|") && !isEscapedAtEnd(s) { s.removeLast() }

            let chars = Array(s)
            var cells: [String] = []
            var current: [Character] = []
            var i = 0
            while i < chars.count {
                let c = chars[i]
                if c == "\\", i + 1 < chars.count, chars[i + 1] == "|" {
                    current.append("|")
                    i += 2
                    continue
                }
                if c == "`" {
                    var tickCount = 0
                    while i + tickCount < chars.count && chars[i + tickCount] == "`" { tickCount += 1 }
                    if let closeIdx = findClosingBackticks(in: chars, from: i + tickCount, count: tickCount) {
                        current.append(contentsOf: chars[i..<(closeIdx + tickCount)])
                        i = closeIdx + tickCount
                        continue
                    }
                    current.append(contentsOf: chars[i..<(i + tickCount)])
                    i += tickCount
                    continue
                }
                if c == "|" {
                    cells.append(String(current).trimmingCharacters(in: .whitespaces))
                    current.removeAll(keepingCapacity: true)
                    i += 1
                    continue
                }
                current.append(c)
                i += 1
            }
            cells.append(String(current).trimmingCharacters(in: .whitespaces))
            return cells
        }

        private func isEscapedAtEnd(_ s: String) -> Bool {
            var slashes = 0
            for c in s.dropLast().reversed() {
                if c == "\\" { slashes += 1 } else { break }
            }
            return slashes % 2 == 1
        }

        private func renderTable(headers: [String], alignments: [TableAlign], rows: [[String]]) -> String {
            var html = "<div class=\"table-wrap\"><table>\n<thead><tr>"
            for (idx, cell) in headers.enumerated() {
                let align = idx < alignments.count ? alignments[idx].css : ""
                html += "<th\(align)>\(renderInline(cell))</th>"
            }
            html += "</tr></thead>\n"
            if !rows.isEmpty {
                html += "<tbody>\n"
                for row in rows {
                    html += "<tr>"
                    for col in 0..<headers.count {
                        let value = col < row.count ? row[col] : ""
                        let align = col < alignments.count ? alignments[col].css : ""
                        html += "<td\(align)>\(renderInline(value))</td>"
                    }
                    html += "</tr>\n"
                }
                html += "</tbody>\n"
            }
            html += "</table></div>"
            return html
        }

        // MARK: - Lists & Task Lists

        private func parseListMarker(_ line: String) -> ListMarker? {
            let chars = Array(line)
            var idx = 0
            var indent = 0
            while idx < chars.count {
                if chars[idx] == " " { indent += 1; idx += 1 }
                else if chars[idx] == "\t" { indent += 4; idx += 1 }
                else { break }
            }
            guard idx < chars.count else { return nil }

            let c = chars[idx]
            if c == "-" || c == "*" || c == "+" {
                if isHorizontalRule(line) { return nil }
                let next = idx + 1
                if next == chars.count {
                    return ListMarker(indent: indent, ordered: false, startNumber: 1, content: "", contentColumn: indent + 2)
                }
                guard chars[next] == " " || chars[next] == "\t" else { return nil }
                var contentIdx = next
                var extra = 0
                while contentIdx < chars.count && (chars[contentIdx] == " " || chars[contentIdx] == "\t") {
                    extra += chars[contentIdx] == "\t" ? 4 : 1
                    contentIdx += 1
                    if extra >= 4 { break }
                }
                let content = String(chars[contentIdx...])
                return ListMarker(indent: indent, ordered: false, startNumber: 1, content: content, contentColumn: indent + 1 + max(extra, 1))
            }

            if c.isASCII && c.isNumber {
                var numEnd = idx
                while numEnd < chars.count && chars[numEnd].isASCII && chars[numEnd].isNumber && (numEnd - idx) < 9 {
                    numEnd += 1
                }
                guard numEnd < chars.count, chars[numEnd] == "." || chars[numEnd] == ")" else { return nil }
                let num = Int(String(chars[idx..<numEnd])) ?? 1
                let afterPunct = numEnd + 1
                if afterPunct == chars.count {
                    return ListMarker(indent: indent, ordered: true, startNumber: num, content: "", contentColumn: indent + (numEnd - idx) + 2)
                }
                guard chars[afterPunct] == " " || chars[afterPunct] == "\t" else { return nil }
                var contentIdx = afterPunct
                var extra = 0
                while contentIdx < chars.count && (chars[contentIdx] == " " || chars[contentIdx] == "\t") {
                    extra += chars[contentIdx] == "\t" ? 4 : 1
                    contentIdx += 1
                    if extra >= 4 { break }
                }
                let content = String(chars[contentIdx...])
                return ListMarker(indent: indent, ordered: true, startNumber: num, content: content,
                                  contentColumn: indent + (numEnd - idx) + 1 + max(extra, 1))
            }

            return nil
        }

        private mutating func parseList(_ lines: [String], start: Int, baseIndent: Int, ordered: Bool) -> (String, Int) {
            var itemsHTML: [String] = []
            var hasTaskItems = false
            var firstStart = 1
            var i = start

            while i < lines.count {
                guard let marker = parseListMarker(lines[i]),
                      marker.ordered == ordered,
                      marker.indent >= baseIndent && marker.indent <= baseIndent + 1 else {
                    break
                }
                if itemsHTML.isEmpty { firstStart = marker.startNumber }

                var itemLines: [String] = [marker.content]
                let childIndent = max(marker.contentColumn, baseIndent + 2)
                i += 1
                var sawBlankAfterItem = false

                while i < lines.count {
                    let current = lines[i]
                    if current.trimmingCharacters(in: .whitespaces).isEmpty {
                        // Look ahead to see if the next non-blank line continues this item or list.
                        var look = i + 1
                        while look < lines.count && lines[look].trimmingCharacters(in: .whitespaces).isEmpty {
                            look += 1
                        }
                        if look >= lines.count { i = look; break }
                        let nextIndent = leadingIndentWidth(lines[look])
                        if nextIndent >= childIndent {
                            itemLines.append("")
                            i += 1
                            continue
                        }
                        if let nextMarker = parseListMarker(lines[look]),
                           nextMarker.ordered == ordered,
                           nextMarker.indent >= baseIndent && nextMarker.indent <= baseIndent + 1 {
                            sawBlankAfterItem = true
                            i = look
                            break
                        }
                        break
                    }

                    let currentIndent = leadingIndentWidth(current)
                    if currentIndent >= childIndent {
                        itemLines.append(stripIndentWidth(current, max: childIndent))
                        i += 1
                        continue
                    }

                    // Nested list indented strictly more than the current list marker
                    if let subMarker = parseListMarker(current), subMarker.indent > marker.indent {
                        itemLines.append(stripIndentWidth(current, max: min(childIndent, subMarker.indent)))
                        i += 1
                        continue
                    }

                    // Sibling list item or new top-level block ends this item
                    if parseListMarker(current) != nil || openingFence(current) != nil
                        || parseATXHeading(current) != nil || isHorizontalRule(current)
                        || isBlockquoteLine(current) {
                        break
                    }

                    // Lazy continuation of the current item's paragraph
                    itemLines.append(current.trimmingCharacters(in: .whitespaces))
                    i += 1
                }

                // Check GFM task-list checkbox at start of item
                var taskState: Bool? = nil
                if var firstLine = itemLines.first {
                    if firstLine.hasPrefix("[ ] ") || firstLine == "[ ]" {
                        taskState = false
                        firstLine = firstLine.count > 3 ? String(firstLine.dropFirst(4)) : ""
                        itemLines[0] = firstLine
                    } else if firstLine.hasPrefix("[x] ") || firstLine.hasPrefix("[X] ") || firstLine == "[x]" || firstLine == "[X]" {
                        taskState = true
                        firstLine = firstLine.count > 3 ? String(firstLine.dropFirst(4)) : ""
                        itemLines[0] = firstLine
                    }
                }

                let inner: String
                let isSimple = itemLines.count == 1
                    || (!itemLines.contains(where: { $0.trimmingCharacters(in: .whitespaces).isEmpty })
                        && !itemLines.dropFirst().contains(where: {
                            parseListMarker($0) != nil || openingFence($0) != nil
                                || isBlockquoteLine($0) || parseATXHeading($0) != nil
                                || parseTableDelimiter($0) != nil || isHorizontalRule($0)
                        }))
                if isSimple {
                    inner = renderParagraphLines(itemLines)
                } else {
                    inner = parseBlocks(itemLines, allowFrontmatter: false)
                }

                if let checked = taskState {
                    hasTaskItems = true
                    let box = checked
                        ? "<span class=\"task-box checked\" aria-label=\"Completed\">&#10003;</span>"
                        : "<span class=\"task-box\" aria-label=\"Not completed\"></span>"
                    itemsHTML.append("<li class=\"task-item\">\(box)<span class=\"task-body\">\(inner)</span></li>")
                } else {
                    itemsHTML.append("<li>\(inner)</li>")
                }

                if sawBlankAfterItem { continue }
            }

            let tag = ordered ? "ol" : "ul"
            var attrs = ""
            if ordered && firstStart != 1 { attrs += " start=\"\(firstStart)\"" }
            if hasTaskItems { attrs += " class=\"task-list\"" }
            return ("<\(tag)\(attrs)>\n\(itemsHTML.joined(separator: "\n"))\n</\(tag)>", i)
        }

        private func isIndentedCodeLine(_ line: String) -> Bool {
            line.hasPrefix("    ") || line.hasPrefix("\t")
        }

        private func stripCodeIndent(_ line: String) -> String {
            if line.hasPrefix("\t") { return String(line.dropFirst()) }
            return stripLeadingSpaces(line, max: 4)
        }

        private func leadingIndentWidth(_ line: String) -> Int {
            var width = 0
            for c in line {
                if c == " " { width += 1 }
                else if c == "\t" { width += 4 }
                else { break }
            }
            return width
        }

        private func stripIndentWidth(_ line: String, max: Int) -> String {
            var width = 0
            var idx = line.startIndex
            while idx < line.endIndex && width < max {
                let c = line[idx]
                if c == " " { width += 1; idx = line.index(after: idx) }
                else if c == "\t" { width += 4; idx = line.index(after: idx) }
                else { break }
            }
            return String(line[idx...])
        }

        private func stripLeadingSpaces(_ line: String, max: Int) -> String {
            var count = 0
            var idx = line.startIndex
            while idx < line.endIndex && count < max && line[idx] == " " {
                count += 1
                idx = line.index(after: idx)
            }
            return String(line[idx...])
        }

        private mutating func uniqueSlug(_ text: String) -> String {
            var slug = ""
            var lastWasDash = false
            for scalar in text.lowercased().unicodeScalars {
                if CharacterSet.alphanumerics.contains(scalar) {
                    slug.unicodeScalars.append(scalar)
                    lastWasDash = false
                } else if (scalar == " " || scalar == "-" || scalar == "_") && !slug.isEmpty && !lastWasDash {
                    slug.append("-")
                    lastWasDash = true
                }
            }
            while slug.hasSuffix("-") { slug.removeLast() }
            if slug.isEmpty { slug = "section" }
            let count = usedSlugs[slug, default: 0]
            usedSlugs[slug] = count + 1
            return count == 0 ? slug : "\(slug)-\(count + 1)"
        }

        private func renderParagraphLines(_ lines: [String]) -> String {
            var out = ""
            for (idx, raw) in lines.enumerated() {
                let isLast = idx == lines.count - 1
                var line = idx == 0 ? raw.trimmingCharacters(in: .whitespaces) : raw
                let hardBreak = !isLast && (line.hasSuffix("  ") || (line.hasSuffix("\\") && !isEscapedAtEnd(line)))
                if hardBreak && line.hasSuffix("\\") {
                    line.removeLast()
                }
                let cleaned = line.trimmingCharacters(in: .whitespaces)
                out += renderInline(cleaned)
                if !isLast {
                    out += hardBreak ? "<br>\n" : " "
                }
            }
            return out
        }

        // MARK: - Inline Parsing

        func renderInline(_ text: String) -> String {
            let chars = Array(text)
            var out = ""
            out.reserveCapacity(text.count + text.count / 4)
            var i = 0

            while i < chars.count {
                let c = chars[i]

                // 1. Backslash escape for ASCII punctuation
                if c == "\\", i + 1 < chars.count, isASCIIPunctuation(chars[i + 1]) {
                    out += escapeHTMLChar(chars[i + 1])
                    i += 2
                    continue
                }

                // 2. Inline code span (`...` or ``...``)
                if c == "`" {
                    var tickCount = 0
                    while i + tickCount < chars.count && chars[i + tickCount] == "`" { tickCount += 1 }
                    if let closeIdx = findClosingBackticks(in: chars, from: i + tickCount, count: tickCount) {
                        var rawCode = String(chars[(i + tickCount)..<closeIdx]).replacingOccurrences(of: "\n", with: " ")
                        if rawCode.count >= 2, rawCode.first == " ", rawCode.last == " ",
                           rawCode.contains(where: { $0 != " " }) {
                            rawCode.removeFirst()
                            rawCode.removeLast()
                        }
                        out += "<code>\(escapeHTML(rawCode))</code>"
                        i = closeIdx + tickCount
                        continue
                    }
                    out += String(repeating: "`", count: tickCount)
                    i += tickCount
                    continue
                }

                // 3. Safe <br> tags and <https://...> / <mailto:...> autolinks
                if c == "<" {
                    if let brEnd = matchBRTag(in: chars, from: i) {
                        out += "<br>"
                        i = brEnd
                        continue
                    }
                    if let auto = matchAngleAutolink(in: chars, from: i) {
                        out += auto.html
                        i = auto.nextIndex
                        continue
                    }
                    out += "&lt;"
                    i += 1
                    continue
                }

                // 4. Image ![alt](src) or ![alt][ref]
                if c == "!", i + 1 < chars.count, chars[i + 1] == "[",
                   let parsed = parseLinkOrImage(in: chars, bracketStart: i + 1) {
                    out += renderImage(alt: parsed.label, destination: parsed.destination, title: parsed.title)
                    i = parsed.nextIndex
                    continue
                }

                // 5. Link [label](url) or [label][ref]
                if c == "[", let parsed = parseLinkOrImage(in: chars, bracketStart: i) {
                    out += renderLink(label: parsed.label, destination: parsed.destination, title: parsed.title)
                    i = parsed.nextIndex
                    continue
                }

                // 6. Strikethrough ~~...~~
                if c == "~", i + 1 < chars.count, chars[i + 1] == "~",
                   let close = findDelimiterRun(in: chars, from: i + 2, char: "~", count: 2, wordBoundary: false) {
                    let inner = String(chars[(i + 2)..<close])
                    out += "<del>\(renderInline(inner))</del>"
                    i = close + 2
                    continue
                }

                // 7. Bold / italic (* and _, with strict intraword boundary checks on _)
                if c == "*" || c == "_" {
                    let isUnderscore = (c == "_")
                    let prevIsAlnum = i > 0 && isWordChar(chars[i - 1])
                    if !isUnderscore || !prevIsAlnum {
                        var run = 0
                        while i + run < chars.count && chars[i + run] == c && run < 3 { run += 1 }
                        if run == 3, let close = findDelimiterRun(in: chars, from: i + 3, char: c, count: 3, wordBoundary: isUnderscore) {
                            let inner = String(chars[(i + 3)..<close])
                            out += "<strong><em>\(renderInline(inner))</em></strong>"
                            i = close + 3
                            continue
                        }
                        if run >= 2, let close = findDelimiterRun(in: chars, from: i + 2, char: c, count: 2, wordBoundary: isUnderscore) {
                            let inner = String(chars[(i + 2)..<close])
                            out += "<strong>\(renderInline(inner))</strong>"
                            i = close + 2
                            continue
                        }
                        if let close = findDelimiterRun(in: chars, from: i + 1, char: c, count: 1, wordBoundary: isUnderscore) {
                            let inner = String(chars[(i + 1)..<close])
                            out += "<em>\(renderInline(inner))</em>"
                            i = close + 1
                            continue
                        }
                    }
                    out += escapeHTMLChar(c)
                    i += 1
                    continue
                }

                // 8. Bare GFM autolink (http:// or https://)
                if c == "h", (i == 0 || !isWordChar(chars[i - 1])),
                   let bare = matchBareURL(in: chars, from: i) {
                    let escaped = escapeAttribute(bare.url)
                    out += "<a href=\"\(escaped)\">\(escapeHTML(bare.url))</a>"
                    i = bare.nextIndex
                    continue
                }

                out += escapeHTMLChar(c)
                i += 1
            }
            return out
        }

        private func findClosingBackticks(in chars: [Character], from start: Int, count: Int) -> Int? {
            var i = start
            while i < chars.count {
                if chars[i] == "`" {
                    var run = 0
                    while i + run < chars.count && chars[i + run] == "`" { run += 1 }
                    if run == count { return i }
                    i += run
                } else {
                    i += 1
                }
            }
            return nil
        }

        private func findDelimiterRun(in chars: [Character], from start: Int, char: Character, count: Int, wordBoundary: Bool) -> Int? {
            guard start < chars.count, !chars[start].isWhitespace else { return nil }
            var i = start
            while i < chars.count {
                if chars[i] == "\\", i + 1 < chars.count {
                    i += 2
                    continue
                }
                if chars[i] == "`" {
                    var tickCount = 0
                    while i + tickCount < chars.count && chars[i + tickCount] == "`" { tickCount += 1 }
                    if let close = findClosingBackticks(in: chars, from: i + tickCount, count: tickCount) {
                        i = close + tickCount
                        continue
                    }
                    i += tickCount
                    continue
                }
                if chars[i] == char {
                    var run = 0
                    while i + run < chars.count && chars[i + run] == char { run += 1 }
                    let validRun = (count == 1) ? (run == 1 || run == 3) : (run >= count)
                    if validRun && i > start && !chars[i - 1].isWhitespace {
                        let closePos = (run > count && run == 3) ? (i + run - count) : i
                        let afterIdx = closePos + count
                        let nextIsAlnum = afterIdx < chars.count && isWordChar(chars[afterIdx])
                        if !wordBoundary || !nextIsAlnum {
                            return closePos
                        }
                    }
                    i += run
                    continue
                }
                i += 1
            }
            return nil
        }

        private func matchBRTag(in chars: [Character], from start: Int) -> Int? {
            guard start + 3 < chars.count, chars[start] == "<" else { return nil }
            guard (chars[start + 1] == "b" || chars[start + 1] == "B"),
                  (chars[start + 2] == "r" || chars[start + 2] == "R") else { return nil }
            var j = start + 3
            while j < chars.count && chars[j] == " " { j += 1 }
            if j < chars.count && chars[j] == "/" { j += 1 }
            guard j < chars.count && chars[j] == ">" else { return nil }
            return j + 1
        }

        private func matchAngleAutolink(in chars: [Character], from start: Int) -> (html: String, nextIndex: Int)? {
            var j = start + 1
            while j < chars.count && chars[j] != ">" && !chars[j].isWhitespace && chars[j] != "<" {
                j += 1
            }
            guard j < chars.count, chars[j] == ">" else { return nil }
            let inner = String(chars[(start + 1)..<j])
            let lower = inner.lowercased()
            if lower.hasPrefix("https://") || lower.hasPrefix("http://") {
                return ("<a href=\"\(escapeAttribute(inner))\">\(escapeHTML(inner))</a>", j + 1)
            }
            if lower.hasPrefix("mailto:") {
                let display = String(inner.dropFirst(7))
                return ("<a href=\"\(escapeAttribute(inner))\">\(escapeHTML(display))</a>", j + 1)
            }
            if inner.contains("@") && inner.contains(".") && !inner.contains("/") && !inner.contains(":") {
                return ("<a href=\"mailto:\(escapeAttribute(inner))\">\(escapeHTML(inner))</a>", j + 1)
            }
            return nil
        }

        private func matchBareURL(in chars: [Character], from start: Int) -> (url: String, nextIndex: Int)? {
            let remaining = chars.count - start
            guard remaining >= 10 else { return nil }
            let prefix8 = String(chars[start..<min(start + 8, chars.count)])
            guard prefix8.hasPrefix("https://") || prefix8.hasPrefix("http://") else { return nil }
            var j = start + (prefix8.hasPrefix("https://") ? 8 : 7)
            while j < chars.count && !chars[j].isWhitespace && !"<>\"".contains(chars[j]) {
                j += 1
            }
            // Trim trailing sentence punctuation and unmatched closing parens/brackets
            while j > start {
                let last = chars[j - 1]
                if ".,;:!?".contains(last) {
                    j -= 1
                } else if last == ")" {
                    let slice = chars[start..<j]
                    let opens = slice.filter { $0 == "(" }.count
                    let closes = slice.filter { $0 == ")" }.count
                    if closes > opens { j -= 1 } else { break }
                } else if last == "]" {
                    let slice = chars[start..<j]
                    let opens = slice.filter { $0 == "[" }.count
                    let closes = slice.filter { $0 == "]" }.count
                    if closes > opens { j -= 1 } else { break }
                } else {
                    break
                }
            }
            let url = String(chars[start..<j])
            guard url.count > 8,
                  url.contains(".") || url.lowercased().hasPrefix("http://localhost") || url.lowercased().hasPrefix("https://localhost") else {
                return nil
            }
            return (url, j)
        }

        private func parseLinkOrImage(in chars: [Character], bracketStart: Int) -> (label: String, destination: String, title: String?, nextIndex: Int)? {
            // Find matching ']' handling nested brackets and inline code spans
            var i = bracketStart + 1
            var depth = 1
            while i < chars.count && depth > 0 {
                if chars[i] == "\\", i + 1 < chars.count {
                    i += 2
                    continue
                }
                if chars[i] == "`" {
                    var tickCount = 0
                    while i + tickCount < chars.count && chars[i + tickCount] == "`" { tickCount += 1 }
                    if let close = findClosingBackticks(in: chars, from: i + tickCount, count: tickCount) {
                        i = close + tickCount
                        continue
                    }
                    i += tickCount
                    continue
                }
                if chars[i] == "[" { depth += 1 }
                else if chars[i] == "]" { depth -= 1; if depth == 0 { break } }
                i += 1
            }
            guard depth == 0, i < chars.count else { return nil }
            let label = String(chars[(bracketStart + 1)..<i])
            let afterBracket = i + 1

            // Inline link: [label](destination "title")
            if afterBracket < chars.count, chars[afterBracket] == "(" {
                var j = afterBracket + 1
                while j < chars.count && chars[j].isWhitespace { j += 1 }
                guard j < chars.count else { return nil }

                let dest: String
                if chars[j] == "<" {
                    j += 1
                    let dStart = j
                    while j < chars.count && chars[j] != ">" && chars[j] != "\n" { j += 1 }
                    guard j < chars.count, chars[j] == ">" else { return nil }
                    dest = String(chars[dStart..<j])
                    j += 1
                } else {
                    let dStart = j
                    var parenDepth = 0
                    while j < chars.count && !chars[j].isWhitespace {
                        if chars[j] == "\\", j + 1 < chars.count { j += 2; continue }
                        if chars[j] == "(" { parenDepth += 1 }
                        else if chars[j] == ")" {
                            if parenDepth == 0 { break }
                            parenDepth -= 1
                        }
                        j += 1
                    }
                    dest = String(chars[dStart..<j])
                }

                while j < chars.count && chars[j].isWhitespace { j += 1 }
                var title: String? = nil
                if j < chars.count && (chars[j] == "\"" || chars[j] == "'") {
                    let quote = chars[j]
                    j += 1
                    let tStart = j
                    while j < chars.count && chars[j] != quote {
                        if chars[j] == "\\", j + 1 < chars.count { j += 2; continue }
                        j += 1
                    }
                    guard j < chars.count, chars[j] == quote else { return nil }
                    title = String(chars[tStart..<j])
                    j += 1
                    while j < chars.count && chars[j].isWhitespace { j += 1 }
                }
                guard j < chars.count, chars[j] == ")" else { return nil }
                return (label, dest, title, j + 1)
            }

            // Reference link: [label][ref] or [label][]
            if afterBracket < chars.count, chars[afterBracket] == "[" {
                var j = afterBracket + 1
                while j < chars.count && chars[j] != "]" {
                    if chars[j] == "\\", j + 1 < chars.count { j += 2; continue }
                    j += 1
                }
                guard j < chars.count, chars[j] == "]" else { return nil }
                let rawRef = String(chars[(afterBracket + 1)..<j])
                let key = normalizeRefKey(rawRef.isEmpty ? label : rawRef)
                guard let ref = references[key] else { return nil }
                return (label, ref.url, ref.title, j + 1)
            }

            // Shortcut reference link: [label]
            let key = normalizeRefKey(label)
            if let ref = references[key] {
                return (label, ref.url, ref.title, afterBracket)
            }
            return nil
        }

        private func renderLink(label: String, destination: String, title: String?) -> String {
            let trimmed = destination.trimmingCharacters(in: .whitespaces)
            let inner = renderInline(label)
            guard isSafeLinkDestination(trimmed) else {
                return inner
            }
            let titleAttr = title.map { " title=\"\(escapeAttribute($0))\"" } ?? ""
            return "<a href=\"\(escapeAttribute(trimmed))\"\(titleAttr)>\(inner)</a>"
        }

        private func renderImage(alt: String, destination: String, title: String?) -> String {
            let trimmed = destination.trimmingCharacters(in: .whitespaces)
            if let dataURI = loadLocalImageDataURI(trimmed) {
                let titleAttr = title.map { " title=\"\(escapeAttribute($0))\"" } ?? ""
                return "<img class=\"md-img\" src=\"\(dataURI)\" alt=\"\(escapeAttribute(alt))\"\(titleAttr)>"
            }
            let caption = alt.isEmpty ? ((trimmed as NSString).lastPathComponent.isEmpty ? "Image" : (trimmed as NSString).lastPathComponent) : alt
            return "<span class=\"md-img-placeholder\">\(escapeHTML(caption))</span>"
        }

        private func loadLocalImageDataURI(_ destination: String) -> String? {
            guard let folder = sourceFolder, !destination.isEmpty else { return nil }
            let lower = destination.lowercased()
            if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("data:")
                || lower.hasPrefix("file://") || lower.hasPrefix("//") || destination.hasPrefix("/") {
                return nil
            }
            let decoded = destination.removingPercentEncoding ?? destination
            let clean = decoded.split(separator: "?", maxSplits: 1).first.map(String.init) ?? decoded
            let ext = (clean as NSString).pathExtension.lowercased()
            guard let mime = MarkdownDocument.inlineImageMIME[ext] else { return nil }
            let rawCandidate = folder.appendingPathComponent(clean).standardizedFileURL
            guard (try? rawCandidate.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else {
                return nil
            }
            let candidate = rawCandidate.resolvingSymlinksInPath()
            guard candidate.path.hasPrefix(folder.path + "/") else { return nil }
            guard let info = try? candidate.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  info.isRegularFile == true, info.isSymbolicLink != true,
                  let size = info.fileSize, size > 0, size <= MarkdownDocument.maxInlineImageBytes,
                  let data = try? Data(contentsOf: candidate) else {
                return nil
            }
            return "data:\(mime);base64,\(data.base64EncodedString())"
        }

        private func isSafeLinkDestination(_ destination: String) -> Bool {
            if destination.hasPrefix("#") { return destination.count > 1 }
            let lower = destination.lowercased()
            return lower.hasPrefix("https://") || lower.hasPrefix("http://") || lower.hasPrefix("mailto:")
        }

        private func normalizeRefKey(_ raw: String) -> String {
            raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").lowercased()
        }

        private func isWordChar(_ c: Character) -> Bool {
            c.isLetter || c.isNumber
        }

        private func isASCIIPunctuation(_ c: Character) -> Bool {
            guard let ascii = c.asciiValue else { return false }
            return (ascii >= 33 && ascii <= 47) || (ascii >= 58 && ascii <= 64)
                || (ascii >= 91 && ascii <= 96) || (ascii >= 123 && ascii <= 126)
        }

        private func escapeHTMLChar(_ c: Character) -> String {
            switch c {
            case "&": return "&amp;"
            case "<": return "&lt;"
            case ">": return "&gt;"
            case "\"": return "&quot;"
            default: return String(c)
            }
        }

        private func escapeHTML(_ text: String) -> String {
            var out = ""
            out.reserveCapacity(text.count)
            for c in text { out += escapeHTMLChar(c) }
            return out
        }

        private func escapeAttribute(_ text: String) -> String {
            escapeHTML(text).replacingOccurrences(of: "'", with: "&#39;")
        }
    }

    // MARK: - Stylesheet (iOS Native Light & Dark Mode)

    private static let stylesheet = """
    :root {
        color-scheme: light dark;
        --bg: #ffffff;
        --fg: #1c1c1e;
        --muted: #636366;
        --border: #e5e5ea;
        --border-strong: #d1d1d6;
        --surface: #f5f5f7;
        --row-alt: #fafafa;
        --inline-code-bg: rgba(118, 118, 128, 0.14);
        --link: #007aff;
        --quote-bar: #c7c7cc;
        --check-bg: #34c759;
        --note-accent: #007aff;
        --note-bg: rgba(0, 122, 255, 0.08);
        --tip-accent: #34c759;
        --tip-bg: rgba(52, 199, 89, 0.09);
        --important-accent: #af52de;
        --important-bg: rgba(175, 82, 222, 0.09);
        --warning-accent: #ff9500;
        --warning-bg: rgba(255, 149, 0, 0.10);
        --caution-accent: #ff3b30;
        --caution-bg: rgba(255, 59, 48, 0.09);
    }
    @media (prefers-color-scheme: dark) {
        :root {
            --bg: #000000;
            --fg: #f2f2f7;
            --muted: #aeaeb2;
            --border: #2c2c2e;
            --border-strong: #3a3a3c;
            --surface: #1c1c1e;
            --row-alt: #141416;
            --inline-code-bg: rgba(142, 142, 147, 0.24);
            --link: #0a84ff;
            --quote-bar: #48484a;
            --check-bg: #30d158;
            --note-accent: #0a84ff;
            --note-bg: rgba(10, 132, 255, 0.14);
            --tip-accent: #30d158;
            --tip-bg: rgba(48, 209, 88, 0.14);
            --important-accent: #bf5af2;
            --important-bg: rgba(191, 90, 242, 0.14);
            --warning-accent: #ff9f0a;
            --warning-bg: rgba(255, 159, 10, 0.14);
            --caution-accent: #ff453a;
            --caution-bg: rgba(255, 69, 58, 0.14);
        }
    }
    * { box-sizing: border-box; }
    html, body {
        margin: 0;
        padding: 0;
        background: var(--bg);
        color: var(--fg);
        font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif;
        font-size: 16px;
        line-height: 1.58;
        -webkit-text-size-adjust: 100%;
        overflow-x: hidden;
        max-width: 100%;
    }
    .markdown-body {
        padding: 14px 16px 28px;
        word-wrap: break-word;
        overflow-wrap: break-word;
    }
    .markdown-body > *:first-child { margin-top: 0; }
    .markdown-body > *:last-child { margin-bottom: 0; }

    h1, h2, h3, h4, h5, h6 {
        margin: 1.25em 0 0.5em;
        font-weight: 700;
        line-height: 1.28;
        letter-spacing: -0.01em;
    }
    h1 { font-size: 1.6em; padding-bottom: 0.28em; border-bottom: 1px solid var(--border); }
    h2 { font-size: 1.32em; padding-bottom: 0.22em; border-bottom: 1px solid var(--border); }
    h3 { font-size: 1.15em; }
    h4 { font-size: 1.02em; }
    h5 { font-size: 0.94em; color: var(--muted); }
    h6 { font-size: 0.88em; color: var(--muted); }

    p { margin: 0.65em 0; }
    a { color: var(--link); text-decoration: none; }
    a:active { opacity: 0.65; }
    strong { font-weight: 650; }
    del { opacity: 0.65; }

    hr {
        border: 0;
        height: 1px;
        background: var(--border-strong);
        margin: 1.3em 0;
    }

    ul, ol {
        margin: 0.6em 0;
        padding-left: 1.5em;
    }
    li { margin: 0.28em 0; }
    li > p { margin: 0.25em 0; }
    ul.task-list { list-style: none; padding-left: 0.2em; }
    li.task-item { display: flex; align-items: flex-start; gap: 8px; }
    .task-box {
        flex: 0 0 17px;
        width: 17px;
        height: 17px;
        margin-top: 4px;
        border-radius: 5px;
        border: 1.5px solid var(--border-strong);
        display: inline-flex;
        align-items: center;
        justify-content: center;
        font-size: 11px;
        font-weight: 700;
        line-height: 1;
    }
    .task-box.checked {
        background: var(--check-bg);
        border-color: var(--check-bg);
        color: #ffffff;
    }
    .task-body { flex: 1 1 auto; min-width: 0; }

    blockquote {
        margin: 0.85em 0;
        padding: 4px 0 4px 13px;
        border-left: 3.5px solid var(--quote-bar);
        color: var(--muted);
    }
    blockquote > *:first-child { margin-top: 0; }
    blockquote > *:last-child { margin-bottom: 0; }

    .callout {
        margin: 0.9em 0;
        padding: 10px 13px;
        border-radius: 10px;
        border-left: 4px solid var(--note-accent);
        background: var(--note-bg);
    }
    .callout-title {
        font-size: 13px;
        font-weight: 700;
        text-transform: uppercase;
        letter-spacing: 0.03em;
        margin-bottom: 4px;
        color: var(--note-accent);
    }
    .callout > p:last-child { margin-bottom: 0; }
    .callout-tip { border-left-color: var(--tip-accent); background: var(--tip-bg); }
    .callout-tip .callout-title { color: var(--tip-accent); }
    .callout-important { border-left-color: var(--important-accent); background: var(--important-bg); }
    .callout-important .callout-title { color: var(--important-accent); }
    .callout-warning { border-left-color: var(--warning-accent); background: var(--warning-bg); }
    .callout-warning .callout-title { color: var(--warning-accent); }
    .callout-caution { border-left-color: var(--caution-accent); background: var(--caution-bg); }
    .callout-caution .callout-title { color: var(--caution-accent); }

    code {
        font-family: ui-monospace, "SF Mono", Menlo, monospace;
        font-size: 0.87em;
        background: var(--inline-code-bg);
        padding: 1.5px 5px;
        border-radius: 5px;
        overflow-wrap: anywhere;
    }
    .code-block {
        position: relative;
        margin: 0.85em 0;
        background: var(--surface);
        border: 1px solid var(--border);
        border-radius: 10px;
        overflow: hidden;
    }
    .code-lang {
        font-family: ui-monospace, "SF Mono", Menlo, monospace;
        font-size: 11px;
        font-weight: 600;
        color: var(--muted);
        padding: 6px 12px 0;
        text-transform: lowercase;
    }
    .code-block pre {
        margin: 0;
        padding: 10px 12px;
        overflow-x: auto;
        -webkit-overflow-scrolling: touch;
        line-height: 1.48;
    }
    .code-block pre code {
        background: transparent;
        padding: 0;
        border-radius: 0;
        font-size: 13px;
        white-space: pre;
        overflow-wrap: normal;
    }

    .table-wrap {
        width: 100%;
        overflow-x: auto;
        -webkit-overflow-scrolling: touch;
        margin: 0.9em 0;
        border: 1px solid var(--border);
        border-radius: 10px;
        background: var(--bg);
    }
    .table-wrap table {
        border-collapse: collapse;
        width: max-content;
        min-width: 100%;
        font-size: 14px;
        line-height: 1.45;
    }
    .table-wrap th,
    .table-wrap td {
        padding: 8px 11px;
        border-bottom: 1px solid var(--border);
        border-right: 1px solid var(--border);
        min-width: 68px;
        max-width: 260px;
        overflow-wrap: break-word;
        vertical-align: top;
        text-align: left;
    }
    .table-wrap thead th {
        background: var(--surface);
        font-weight: 650;
        border-bottom: 1.5px solid var(--border-strong);
    }
    .table-wrap tbody tr:nth-child(even) td {
        background: var(--row-alt);
    }
    .table-wrap tbody tr:last-child td {
        border-bottom: none;
    }
    .table-wrap th:last-child,
    .table-wrap td:last-child {
        border-right: none;
    }

    .frontmatter {
        margin: 0 0 1em;
        padding: 8px 12px;
        border-radius: 10px;
        background: var(--surface);
        border: 1px solid var(--border);
        overflow-x: auto;
    }
    .frontmatter table {
        border-collapse: collapse;
        width: 100%;
        font-size: 13px;
        line-height: 1.4;
    }
    .frontmatter th {
        text-align: left;
        color: var(--muted);
        font-weight: 600;
        padding: 2px 10px 2px 0;
        white-space: nowrap;
        vertical-align: top;
    }
    .frontmatter td {
        padding: 2px 0;
        color: var(--fg);
        overflow-wrap: anywhere;
    }

    .md-img {
        display: block;
        max-width: 100%;
        height: auto;
        border-radius: 8px;
        margin: 0.7em 0;
    }
    .md-img-placeholder {
        display: inline-block;
        padding: 2px 8px;
        border-radius: 6px;
        background: var(--surface);
        border: 1px solid var(--border);
        color: var(--muted);
        font-size: 13px;
    }
    """
}

// Displays rendered Markdown by default with an instant Preview | Raw toggle in the status bar.
final class MarkdownPreviewController: UIViewController, WKNavigationDelegate {
    private let document: PlainTextDocument
    private let html: String
    private var webView: WKWebView!
    private let rawTextView = UITextView()
    private let footer = UILabel()
    private let modeControl = UISegmentedControl(items: ["Preview", "Raw"])

    init(document: PlainTextDocument, html: String) {
        self.document = document
        self.html = html
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.dataDetectorTypes = []

        webView = WKWebView(frame: .zero, configuration: config)
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.navigationDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = .systemBackground
        webView.scrollView.backgroundColor = .systemBackground
        webView.scrollView.alwaysBounceVertical = true
        webView.scrollView.alwaysBounceHorizontal = false
        webView.scrollView.showsHorizontalScrollIndicator = false
        webView.allowsBackForwardNavigationGestures = false
        webView.isFindInteractionEnabled = true
        webView.accessibilityIdentifier = "markdown-preview-web"

        rawTextView.translatesAutoresizingMaskIntoConstraints = false
        rawTextView.isEditable = false
        rawTextView.isSelectable = true
        rawTextView.isFindInteractionEnabled = true
        rawTextView.alwaysBounceVertical = true
        rawTextView.backgroundColor = .systemBackground
        rawTextView.textColor = .label
        rawTextView.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 16, right: 12)
        rawTextView.font = UIFont.monospacedSystemFont(ofSize: 13.5, weight: .regular)
        rawTextView.adjustsFontForContentSizeCategory = true
        rawTextView.text = document.text
        rawTextView.isHidden = true
        rawTextView.accessibilityIdentifier = "markdown-preview-raw"

        let bar = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
        bar.translatesAutoresizingMaskIntoConstraints = false
        footer.translatesAutoresizingMaskIntoConstraints = false
        footer.font = UIFont.preferredFont(forTextStyle: .caption1)
        footer.textColor = .secondaryLabel
        footer.lineBreakMode = .byTruncatingTail
        footer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let lines = document.lineCount
        footer.text = "\(lines.formatted()) \(lines == 1 ? "line" : "lines") · \(document.encoding.label) · \(document.lineEnding.label)"

        modeControl.translatesAutoresizingMaskIntoConstraints = false
        modeControl.selectedSegmentIndex = 0
        modeControl.setContentCompressionResistancePriority(.required, for: .horizontal)
        modeControl.accessibilityIdentifier = "markdown-mode-switch"
        modeControl.addTarget(self, action: #selector(modeChanged), for: .valueChanged)

        bar.contentView.addSubview(footer)
        bar.contentView.addSubview(modeControl)

        view.addSubview(webView)
        view.addSubview(rawTextView)
        view.addSubview(bar)

        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.topAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: bar.topAnchor),

            rawTextView.topAnchor.constraint(equalTo: view.topAnchor),
            rawTextView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            rawTextView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            rawTextView.bottomAnchor.constraint(equalTo: bar.topAnchor),

            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),

            footer.centerYAnchor.constraint(equalTo: modeControl.centerYAnchor),
            footer.leadingAnchor.constraint(equalTo: bar.contentView.leadingAnchor, constant: 16),
            footer.trailingAnchor.constraint(lessThanOrEqualTo: modeControl.leadingAnchor, constant: -10),

            modeControl.topAnchor.constraint(equalTo: bar.contentView.topAnchor, constant: 6),
            modeControl.bottomAnchor.constraint(equalTo: bar.contentView.bottomAnchor, constant: -6),
            modeControl.trailingAnchor.constraint(equalTo: bar.contentView.trailingAnchor, constant: -14)
        ])

        webView.loadHTMLString(html, baseURL: nil)
    }

    @objc private func modeChanged() {
        let showRaw = modeControl.selectedSegmentIndex == 1
        webView.isHidden = showRaw
        rawTextView.isHidden = !showRaw
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        if navigationAction.navigationType == .other {
            decisionHandler(url.scheme?.lowercased() == "about" ? .allow : .cancel)
            return
        }
        // Allow in-page #anchor jumps within the rendered document.
        if url.scheme?.lowercased() == "about", url.fragment != nil {
            decisionHandler(.allow)
            return
        }
        // Open external http/https/mailto links safely outside the embedded viewer.
        if let scheme = url.scheme?.lowercased(), ["http", "https", "mailto"].contains(scheme) {
            UIApplication.shared.open(url)
        }
        decisionHandler(.cancel)
    }
}
