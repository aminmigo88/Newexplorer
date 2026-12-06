import UIKit
import WebKit
import XCTest
@testable import Newexplorer

final class MarkdownTests: XCTestCase {
    func testMarkdownExtensionDetectionAndEditability() {
        for name in ["MIGRATION_PLAN_v0.md", "README.MD", "notes.markdown", "guide.mkd"] {
            XCTAssertTrue(MarkdownDocument.handles(name), "\(name) should render as Markdown")
            XCTAssertTrue(PlainTextFile.canEdit(name), "\(name) must remain editable")
        }
        for name in ["notes.txt", "config.json", "part.scad", "script.swift"] {
            XCTAssertFalse(MarkdownDocument.handles(name), "\(name) should not be treated as Markdown")
        }
    }

    func testGFMPipeTableWithInlineFormattingAndCodePipes() {
        let md = """
        | Layer | What lives there | CL Claude Chat | CC Claude Code | CG ChatGPT | AG Antigravity | Laptop off |
        |---|:---|:---:|---:|---|---|---|
        | **A** Shared folder, `D:\\Agrikoda-Amine_laptop` | the project (authoritative) | Computers > My laptop | ✅ read/write | ❌ | `ls | grep x` | ❌ |
        | **B** Google Drive | **cannot change existing plain files** | uses A | ✅ read/write | pipe \\| literal | line 1<br>line 2 | ✅ |
        """

        let html = MarkdownDocument.renderBodyHTML(md)
        XCTAssertTrue(html.contains("<div class=\"table-wrap\"><table>"))
        XCTAssertTrue(html.contains("<th>Layer</th>"))
        XCTAssertTrue(html.contains("<th style=\"text-align:left\">What lives there</th>"))
        XCTAssertTrue(html.contains("<th style=\"text-align:center\">CL Claude Chat</th>"))
        XCTAssertTrue(html.contains("<th style=\"text-align:right\">CC Claude Code</th>"))
        XCTAssertTrue(html.contains("<strong>A</strong> Shared folder, <code>D:\\Agrikoda-Amine_laptop</code>"))
        XCTAssertTrue(html.contains("Computers &gt; My laptop"))
        XCTAssertTrue(html.contains("✅ read/write"))
        XCTAssertTrue(html.contains("<code>ls | grep x</code>"), "Pipe inside inline code must not split table cell")
        XCTAssertTrue(html.contains("pipe | literal"), "Escaped pipe must render literally in cell")
        XCTAssertTrue(html.contains("line 1<br>line 2"), "<br> inside table cell must stay a line break")
        XCTAssertFalse(html.contains("|---|"), "Table delimiter row must not leak into rendered HTML")
    }

    func testHeadingsFrontmatterListsTaskListsCalloutsAndCodeBlocks() {
        let md = """
        ---
        title: Migration Plan
        version: 0.17.33
        ---

        # Overview
        ## Overview

        Setext Title
        ------------

        > [!WARNING]
        > Keep backups before editing.

        - [x] Verify `MIGRATION_PLAN_v0`
        - [ ] Run device check
          - Nested child item

        3. Third item
        4. Fourth item

        ```swift
        let html = "<script>alert(1)</script>"
        ```
        """

        let html = MarkdownDocument.renderBodyHTML(md)
        XCTAssertTrue(html.contains("<div class=\"frontmatter\">"))
        XCTAssertTrue(html.contains("<th>title</th><td>Migration Plan</td>"))
        XCTAssertTrue(html.contains("<h1 id=\"overview\">Overview</h1>"))
        XCTAssertTrue(html.contains("<h2 id=\"overview-2\">Overview</h2>"))
        XCTAssertTrue(html.contains("<h2 id=\"setext-title\">Setext Title</h2>"))
        XCTAssertTrue(html.contains("callout-warning"))
        XCTAssertTrue(html.contains("<ul class=\"task-list\">"))
        XCTAssertTrue(html.contains("task-box checked"))
        XCTAssertTrue(html.contains("<li>Nested child item</li>"))
        XCTAssertTrue(html.contains("<ol start=\"3\">"))
        XCTAssertTrue(html.contains("<div class=\"code-lang\">swift</div>"))
        XCTAssertTrue(html.contains("&lt;script&gt;alert(1)&lt;/script&gt;"))
        XCTAssertFalse(html.contains("<script>"))
    }

    func testInlineEmphasisIntrawordUnderscoresLinksAndXSSSafety() throws {
        let md = """
        Keep MIGRATION_PLAN_v0 and Agrikoda-Amine_laptop intact, but _emphasize this_.
        Mix **bold *italic*** and *italic **bold*** and ~~old~~.
        Visit [NewExplorer][repo] or https://example.com/docs_(v1).
        Bad link: [click](javascript:alert(1)) and raw <img src=x onerror=alert(1)>.

        [repo]: https://github.com/aminmigo88/Newexplorer "Repo"
        """

        let full = MarkdownDocument.renderHTML(md)
        XCTAssertTrue(full.contains("Content-Security-Policy"))
        XCTAssertTrue(full.contains("MIGRATION_PLAN_v0"))
        XCTAssertTrue(full.contains("Agrikoda-Amine_laptop"))
        XCTAssertFalse(full.contains("<em>PLAN</em>"), "Intraword underscores must not trigger italics")
        XCTAssertTrue(full.contains("<em>emphasize this</em>"))
        XCTAssertTrue(full.contains("<strong>bold <em>italic</em></strong>"))
        XCTAssertTrue(full.contains("<em>italic <strong>bold</strong></em>"))
        XCTAssertTrue(full.contains("<del>old</del>"))
        XCTAssertTrue(full.contains("<a href=\"https://github.com/aminmigo88/Newexplorer\" title=\"Repo\">NewExplorer</a>"))
        XCTAssertTrue(full.contains("<a href=\"https://example.com/docs_(v1)\">https://example.com/docs_(v1)</a>"))
        XCTAssertFalse(full.contains("javascript:"), "javascript: links must be neutralized")
        XCTAssertFalse(full.contains("<img src=x"), "Raw HTML tags must be escaped")
        XCTAssertTrue(full.contains("&lt;img src=x onerror=alert(1)&gt;"))

        // Local relative images inside sourceFolder embed safely; traversal outside sourceFolder is blocked.
        let base = try Files.workspace()
        defer { try? Files.fm.removeItem(at: base) }
        let docs = base.appendingPathComponent("docs", isDirectory: true)
        try Files.fm.createDirectory(at: docs, withIntermediateDirectories: true)
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        try pngBytes.write(to: docs.appendingPathComponent("ok.png"))
        try pngBytes.write(to: base.appendingPathComponent("outside.png"))

        let imgHTML = MarkdownDocument.renderBodyHTML("![ok](ok.png) ![escape](../outside.png) ![remote](https://example.com/a.png)", sourceFolder: docs)
        XCTAssertTrue(imgHTML.contains("src=\"data:image/png;base64,"), "Local image inside folder should inline as data URI")
        XCTAssertTrue(imgHTML.contains("<span class=\"md-img-placeholder\">escape</span>"), "Parent traversal image must not inline")
        XCTAssertTrue(imgHTML.contains("<span class=\"md-img-placeholder\">remote</span>"), "Remote image must not fetch over network")
    }

    @MainActor func testMarkdownPreviewControllerTogglesPreviewAndRawViews() throws {
        let doc = try PlainTextFile.decode(Data("# Hello\n\n| A | B |\n|---|---|\n| 1 | 2 |\n".utf8))
        let html = MarkdownDocument.renderHTML(doc.text)
        let vc = MarkdownPreviewController(document: doc, html: html)
        vc.loadViewIfNeeded()

        let webView = try XCTUnwrap(vc.view.subviews.compactMap { $0 as? WKWebView }.first)
        let rawView = try XCTUnwrap(vc.view.subviews.compactMap { $0 as? UITextView }.first)
        let toggle = try XCTUnwrap(findSegmentedControl(in: vc.view))

        XCTAssertFalse(webView.isHidden)
        XCTAssertTrue(rawView.isHidden)
        XCTAssertEqual(rawView.text, doc.text)

        toggle.selectedSegmentIndex = 1
        toggle.sendActions(for: .valueChanged)
        XCTAssertTrue(webView.isHidden)
        XCTAssertFalse(rawView.isHidden)

        toggle.selectedSegmentIndex = 0
        toggle.sendActions(for: .valueChanged)
        XCTAssertFalse(webView.isHidden)
        XCTAssertTrue(rawView.isHidden)
    }

    @MainActor private func findSegmentedControl(in view: UIView) -> UISegmentedControl? {
        if let control = view as? UISegmentedControl { return control }
        for sub in view.subviews {
            if let found = findSegmentedControl(in: sub) { return found }
        }
        return nil
    }
}
