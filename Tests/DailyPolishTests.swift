import CryptoKit
import XCTest
@testable import Newexplorer

final class DailyPolishTests: XCTestCase {
    private struct Disconnected: Error {}

    private actor MockShareDirectory: RecoveryDirectory {
        var files: [String: String]
        // How many of the next renames out of a `.NX-old-` backup fail as a dropped connection.
        var backupRenameFailures = 0

        init(_ initial: [String: String]) {
            files = initial
        }
        func failBackupRenames(_ count: Int) { backupRenameFailures = count }
        func names() throws -> [String] { Array(files.keys) }
        func rename(_ from: String, to: String) throws {
            if backupRenameFailures > 0 && from.hasPrefix(".NX-old-") {
                backupRenameFailures -= 1
                throw Disconnected()
            }
            guard files[to] == nil, let value = files.removeValue(forKey: from) else {
                throw Disconnected()
            }
            files[to] = value
        }
        func remove(_ name: String) throws {
            guard files.removeValue(forKey: name) != nil else { throw Disconnected() }
        }
    }

    func testCaseOnlyRenameOnLocalAndSMBAndRecoveryOnDisconnect() async throws {
        let root = try Files.workspace()
        defer { try? Files.fm.removeItem(at: root) }
        let location = Location.local(root)

        try Data("notes".utf8).write(to: root.appendingPathComponent("readme.txt"))
        try Data("keep".utf8).write(to: root.appendingPathComponent("other.txt"))

        let initial = try XCTUnwrap(try Directory.localEntries(root).first { $0.name == "readme.txt" })
        try await FileActions.perform(.rename(initial, "README.txt"), at: location)

        let afterCaseRename = try Directory.localEntries(root)
        XCTAssertEqual(Set(afterCaseRename.map(\.name)), ["README.txt", "other.txt"])
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("README.txt")), Data("notes".utf8))
        XCTAssertTrue(try Files.fm.contentsOfDirectory(atPath: root.path).allSatisfy { !$0.hasPrefix(".NX-") })

        let upper = try XCTUnwrap(afterCaseRename.first { $0.name == "README.txt" })
        do {
            try await FileActions.perform(.rename(upper, "other.txt"), at: location)
            XCTFail("Rename must reject overwriting a distinct existing file")
        } catch is ExplorerError {}
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("README.txt")), Data("notes".utf8))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("other.txt")), Data("keep".utf8))

        // SMB case-only rename, sibling collision check, and mid-rename disconnect recovery.
        let server = try Share(host: "nas", share: "work", user: "amin", password: "pw")
        let shareFolder = ShareFolder(server, "/Docs")
        let journal = root.appendingPathComponent("SMBJournal")
        try Files.fm.createDirectory(at: journal, withIntermediateDirectories: true)
        // Corrupt recovery files must never block directory reconciliation.
        try Data("not-json".utf8).write(to: journal.appendingPathComponent("broken.json"))

        let recovery = ShareRecovery(directory: journal)
        let remote = MockShareDirectory(["readme.txt": "v1", "other.txt": "v2"])
        let smbEntry = Entry(id: "readme.txt", name: "readme.txt", isFolder: false, bytes: 2, date: nil)

        do {
            try await FileActions.renameOnShare(smbEntry, to: "OTHER.TXT", siblings: try await remote.names(),
                                                remote: remote, in: shareFolder, recovery: recovery)
            XCTFail("SMB rename must reject case-insensitive sibling collisions")
        } catch is ExplorerError {}

        func journalRecords() throws -> [String] {
            try Files.fm.contentsOfDirectory(atPath: journal.path).filter { $0.hasSuffix(".json") && $0 != "broken.json" }
        }

        // Brief drop during the final case-only publication: the in-line rollback restores the original at once.
        await remote.failBackupRenames(1)
        do {
            try await FileActions.renameOnShare(smbEntry, to: "README.txt", siblings: try await remote.names(),
                                                remote: remote, in: shareFolder, recovery: recovery)
            XCTFail("Interrupted SMB rename should surface error")
        } catch is Disconnected {}
        let rolledBack = await remote.files
        XCTAssertEqual(rolledBack, ["readme.txt": "v1", "other.txt": "v2"])
        XCTAssertEqual(try journalRecords(), [])

        // The connection stays down: the original survives under its backup name with a journal record,
        // and listing the folder after relaunch and reconnect restores it.
        await remote.failBackupRenames(Int.max)
        do {
            try await FileActions.renameOnShare(smbEntry, to: "README.txt", siblings: try await remote.names(),
                                                remote: remote, in: shareFolder, recovery: recovery)
            XCTFail("Interrupted SMB rename should surface error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Reopen"), error.localizedDescription)
        }
        let interrupted = await remote.files
        XCTAssertEqual(interrupted.count, 2)
        XCTAssertEqual(interrupted["other.txt"], "v2")
        XCTAssertEqual(interrupted.filter { $0.key.hasPrefix(".NX-old-") }.map(\.value), ["v1"])
        XCTAssertEqual(try journalRecords().count, 1)

        await remote.failBackupRenames(0)
        let relaunched = ShareRecovery(directory: journal)
        try await relaunched.recover(in: shareFolder, remote: remote)
        let restored = await remote.files
        XCTAssertEqual(restored, ["readme.txt": "v1", "other.txt": "v2"])
        XCTAssertEqual(try journalRecords(), [])

        // Clean case-only rename succeeds and removes its journal record.
        try await FileActions.renameOnShare(smbEntry, to: "README.txt", siblings: try await remote.names(),
                                            remote: remote, in: shareFolder, recovery: recovery)
        let finalFiles = await remote.files
        XCTAssertEqual(finalFiles, ["README.txt": "v1", "other.txt": "v2"])
        XCTAssertEqual(try journalRecords(), [])
    }

    @MainActor func testContextDeletePreservesMultiSelection() {
        let pane = Pane(label: "DeleteSelectionTest")
        defer { UserDefaults.standard.removeObject(forKey: "savedFolder.DeleteSelectionTest.spot") }
        let a = Entry(id: "a.txt", name: "a.txt", isFolder: false, bytes: 1, date: nil)
        let b = Entry(id: "b.txt", name: "b.txt", isFolder: false, bytes: 1, date: nil)
        let c = Entry(id: "c.txt", name: "c.txt", isFolder: false, bytes: 1, date: nil)
        pane.rows = [a, b, c]
        pane.setSelecting(true)
        pane.marked = ["a.txt", "b.txt"]

        XCTAssertEqual(pane.deleteTargets(forContextRow: c).map(\.id), ["c.txt"])
        XCTAssertEqual(pane.marked, ["a.txt", "b.txt"])

        XCTAssertEqual(pane.deleteTargets(forContextRow: a).map(\.id), ["a.txt"])
        XCTAssertEqual(pane.marked, ["a.txt", "b.txt"])

        XCTAssertEqual(Set(pane.deleteTargets(forContextRow: nil).map(\.id)), ["a.txt", "b.txt"])
    }

    @MainActor func testDeepSearchViewerGroupsByActualFolderIdentityNotNoteText() throws {
        let base = try Files.workspace()
        defer { try? Files.fm.removeItem(at: base) }
        let folderOne = base.appendingPathComponent("One/Docs")
        let folderTwo = base.appendingPathComponent("Two/Docs")
        for url in [folderOne, folderTwo] {
            try Files.fm.createDirectory(at: url, withIntermediateDirectories: true)
        }

        let pane = Pane(label: "DeepGroupTest")
        defer { UserDefaults.standard.removeObject(forKey: "savedFolder.DeepGroupTest.spot") }

        let alpha = Entry(id: "1/alpha.txt", name: "alpha.txt", isFolder: false, bytes: 4, date: nil, note: "In Docs")
        let beta = Entry(id: "1/beta.txt", name: "beta.txt", isFolder: false, bytes: 4, date: nil, note: "In Docs")
        let gamma = Entry(id: "2/gamma.txt", name: "gamma.txt", isFolder: false, bytes: 4, date: nil, note: "In Docs")
        pane.setSearchResults([
            Found(entry: alpha, home: .local(folderOne)),
            Found(entry: beta, home: .local(folderOne)),
            Found(entry: gamma, home: .local(folderTwo))
        ])

        let siblings = try XCTUnwrap(pane.viewerSiblings(for: beta))
        XCTAssertEqual(siblings.items.map(\.name), ["alpha.txt", "beta.txt"])
        XCTAssertEqual(siblings.start, 1)
        XCTAssertTrue(siblings.source.sameContainer(as: .local(folderOne)))
        XCTAssertFalse(siblings.source.sameContainer(as: .local(folderTwo)))
    }

    func testStagingMeterForwardsCancellationWithoutDoubleCountingBytes() async throws {
        let base = try Files.workspace()
        defer { try? Files.fm.removeItem(at: base) }
        let payload = Data(repeating: 0x5A, count: 32_768)
        let sourceFile = base.appendingPathComponent("payload.bin")
        try payload.write(to: sourceFile)
        try Files.zip(sourceFile)

        let ref = ArchiveRef(url: base.appendingPathComponent("payload.bin.zip"), parent: .local(base))
        let listed = try await Directory.list(.archive(ref, ""))
        let entry = try XCTUnwrap(listed.first { $0.name == "payload.bin" })
        let planned = await Transfer.plannedBytes([entry], from: .archive(ref, ""))
        XCTAssertEqual(planned, 32_768)

        let uploadMeter = TransferMeter()
        let stageDir = base.appendingPathComponent("Stage")
        try Files.fm.createDirectory(at: stageDir, withIntermediateDirectories: false)
        let staged = try await Transfer.prepare(entry, from: .archive(ref, ""), in: stageDir, meter: uploadMeter.cancellationOnly())
        XCTAssertEqual(try Data(contentsOf: staged), payload)
        // Staging must not consume the upload progress budget before SMB upload starts.
        XCTAssertEqual(uploadMeter.bytes, 0)
        uploadMeter.add(Int64(payload.count))
        XCTAssertEqual(uploadMeter.bytes, planned)

        let cancelledParent = TransferMeter()
        cancelledParent.cancel()
        XCTAssertThrowsError(try cancelledParent.cancellationOnly().check()) { error in
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testInfoChecksumsStreamSHA256AndMD5AndRespectCancellation() async throws {
        let base = try Files.workspace()
        defer { try? Files.fm.removeItem(at: base) }
        let url = base.appendingPathComponent("firmware.bin")
        var data = Data(capacity: 1_500_000)
        for i in 0..<15_000 {
            data.append(contentsOf: String(format: "block-%05d-", i).utf8)
        }
        try data.write(to: url)

        let expectedSHA = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let expectedMD5 = Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let actual = try MediaInfo.checksums(url)
        XCTAssertEqual(actual.sha256, expectedSHA)
        XCTAssertEqual(actual.md5, expectedMD5)

        let cancelled = Task.detached { () throws -> (sha256: String, md5: String) in
            withUnsafeCurrentTask { $0?.cancel() }
            return try MediaInfo.checksums(url)
        }
        do {
            _ = try await cancelled.value
            XCTFail("Cancelled checksum task should throw CancellationError")
        } catch is CancellationError {}
    }

    func testEditorRejectsStaleBytesRecreatedFilesFoldersAndLinks() throws {
        let root = try Files.workspace()
        defer { try? Files.fm.removeItem(at: root) }
        let target = root.appendingPathComponent("original.cfg")
        let original = Data("abc".utf8)
        try original.write(to: target)
        let doc = try PlainTextFile.load(target)
        let changed = Data("xyz".utf8)
        try changed.write(to: target)
        XCTAssertThrowsError(try PlainTextFile.save("draft", to: target, document: doc))
        XCTAssertEqual(try Data(contentsOf: target), changed)

        let moved = root.appendingPathComponent("moved")
        try Files.fm.moveItem(at: target, to: moved)
        XCTAssertThrowsError(try PlainTextFile.save("draft", to: target, document: doc))
        XCTAssertFalse(Files.fm.fileExists(atPath: target.path))
        try original.write(to: target)
        XCTAssertThrowsError(try PlainTextFile.save("draft", to: target, document: doc))
        XCTAssertEqual(try Data(contentsOf: target), original)

        try Files.fm.removeItem(at: target)
        try Files.fm.createDirectory(at: target, withIntermediateDirectories: false)
        let child = target.appendingPathComponent("keep")
        try changed.write(to: child)
        XCTAssertThrowsError(try PlainTextFile.save("draft", to: target, document: doc))
        XCTAssertEqual(try Data(contentsOf: child), changed)
        try Files.fm.removeItem(at: target)
        try Files.fm.createSymbolicLink(at: target, withDestinationURL: moved)
        XCTAssertThrowsError(try PlainTextFile.save("draft", to: target, document: doc))
        XCTAssertEqual(try Data(contentsOf: moved), changed)
    }

    func testCancelledSavePreservesOriginalAndSubsequentSavesUseNewVersion() async throws {
        let root = try Files.workspace()
        defer { try? Files.fm.removeItem(at: root) }
        let file = root.appendingPathComponent("test.cfg")
        try Data("one".utf8).write(to: file)
        let doc = try PlainTextFile.load(file)
        let cancelled = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try PlainTextFile.save("cancelled", to: file, document: doc)
        }
        do { _ = try await cancelled.value; XCTFail("Expected cancellation") }
        catch is CancellationError {}
        XCTAssertEqual(try Data(contentsOf: file), Data("one".utf8))
        XCTAssertEqual(try Files.fm.contentsOfDirectory(atPath: root.path), ["test.cfg"])
        let next = try PlainTextFile.save("two", to: file, document: doc)
        try PlainTextFile.save("three", to: file, document: next)
        XCTAssertThrowsError(try PlainTextFile.save("old draft", to: file, document: doc))
        XCTAssertEqual(try PlainTextFile.load(file).text, "three")
    }

    @MainActor func testPlainTextEditorPreservesEncodingLineEndingsAndOriginalOnFailure() async throws {
        let base = try Files.workspace()
        defer { try? Files.fm.removeItem(at: base) }

        XCTAssertTrue(PlainTextFile.handles("benchy.gcode"))
        XCTAssertTrue(PlainTextFile.handles("printer.cfg"))
        XCTAssertTrue(PlainTextFile.handles("Makefile"))
        XCTAssertFalse(PlainTextFile.handles("assembly.step"))
        XCTAssertFalse(PlainTextFile.handles("plan.dxf"))
        XCTAssertFalse(PlainTextFile.handles("manual.pdf"))
        XCTAssertFalse(PlainTextFile.handles("page.html"))
        XCTAssertTrue(PlainTextFile.canEdit("page.html"))

        // CRLF G-code round-trip.
        let gcode = base.appendingPathComponent("benchy.gcode")
        try Data("G28\r\nG1 X10 Y10 F3000\r\n".utf8).write(to: gcode)
        let loadedGCode = try PlainTextFile.load(gcode)
        XCTAssertEqual(loadedGCode.lineEnding, .crlf)
        XCTAssertEqual(loadedGCode.encoding, .utf8)
        XCTAssertEqual(loadedGCode.text, "G28\nG1 X10 Y10 F3000\n")
        try PlainTextFile.save("G28\nG1 X20 Y20 F3600\nM84\n", to: gcode, document: loadedGCode)
        XCTAssertEqual(try Data(contentsOf: gcode), Data("G28\r\nG1 X20 Y20 F3600\r\nM84\r\n".utf8))

        // UTF-8 BOM config round-trip.
        let cfg = base.appendingPathComponent("printer.cfg")
        try (Data([0xEF, 0xBB, 0xBF]) + Data("[stepper_x]\npin: PA1\n".utf8)).write(to: cfg)
        let loadedCfg = try PlainTextFile.load(cfg)
        XCTAssertEqual(loadedCfg.encoding, .utf8BOM)
        try PlainTextFile.save("[stepper_x]\npin: PA2\n", to: cfg, document: loadedCfg)
        let savedCfg = try Data(contentsOf: cfg)
        XCTAssertTrue(savedCfg.starts(with: [0xEF, 0xBB, 0xBF]))

        // Latin-1 upgrades to UTF-8 when Unicode outside Latin-1 is added.
        let latin = base.appendingPathComponent("legacy.ini")
        try Data([0x63, 0x61, 0x66, 0xE9]).write(to: latin) // "café" in ISO-8859-1
        let loadedLatin = try PlainTextFile.load(latin)
        XCTAssertEqual(loadedLatin.encoding, .isoLatin1)
        XCTAssertEqual(loadedLatin.text, "café")
        let upgraded = try PlainTextFile.save("café™", to: latin, document: loadedLatin)
        XCTAssertEqual(upgraded.encoding, .utf8)
        XCTAssertEqual(try String(contentsOf: latin, encoding: .utf8), "café™")

        // Binary data is rejected before editing.
        let binary = base.appendingPathComponent("corrupt.plist")
        try Data("bplist00\0\u{01}\u{02}".utf8).write(to: binary)
        XCTAssertThrowsError(try PlainTextFile.load(binary))

        // Creating new text files preserves explicit extensions and defaults bare names to .txt.
        let notes = try await FileActions.createTextFile(named: "notes", at: .local(base))
        XCTAssertEqual(notes.url.lastPathComponent, "notes.txt")
        let custom = try await FileActions.createTextFile(named: "macro.gcode", at: .local(base))
        XCTAssertEqual(custom.url.lastPathComponent, "macro.gcode")
        do {
            _ = try await FileActions.createTextFile(named: "notes.txt", at: .local(base))
            XCTFail("Creating an existing text file must fail without overwriting")
        } catch is ExplorerError {}

        // ViewerModel blocks in-place editing of temporary Documents/Inbox files.
        let inbox = Incoming.inbox
        let inboxExisted = Files.fm.fileExists(atPath: inbox.path)
        try Files.fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        let inboxFile = inbox.appendingPathComponent("temp-note.txt")
        // UI tests share this app container and expect empty App files, so remove a folder created here.
        defer {
            try? Files.fm.removeItem(at: inboxFile)
            if !inboxExisted { try? Files.fm.removeItem(at: inbox) }
        }
        try Data("hello".utf8).write(to: inboxFile)
        let inboxGrant = FolderGrant(inboxFile)
        let inboxModel = ViewerModel(ViewerRequest(items: [Incoming.entry(for: inboxFile)], start: 0,
                                                   source: .selectedFiles([inboxGrant]), outcome: ViewerOutcome()))
        XCTAssertNil(inboxModel.editableTarget(for: inboxModel.current))

        let localEntry = Entry(id: gcode.lastPathComponent, name: gcode.lastPathComponent, isFolder: false, bytes: 24, date: nil)
        let localModel = ViewerModel(ViewerRequest(items: [localEntry], start: 0, source: .local(base), outcome: ViewerOutcome()))
        XCTAssertNotNil(localModel.editableTarget(for: localEntry))
        XCTAssertTrue(try Files.fm.contentsOfDirectory(atPath: base.path).allSatisfy { !$0.hasPrefix(".NX-") })
    }

    func testInteractiveStorageReviewRanksLargestFilesAndSafelyDeletes() throws {
        let root = try Files.workspace()
        defer { try? Files.fm.removeItem(at: root) }
        try Files.fm.createDirectory(at: root.appendingPathComponent("Sub"), withIntermediateDirectories: true)
        try Files.fm.createDirectory(at: root.appendingPathComponent("Empty/Nested"), withIntermediateDirectories: true)

        try Data(repeating: 0xAA, count: 400).write(to: root.appendingPathComponent("big.bin"))
        try Data(repeating: 0xBB, count: 100).write(to: root.appendingPathComponent("dup1.bin"))
        try Data(repeating: 0xBB, count: 100).write(to: root.appendingPathComponent("Sub/dup2.bin"))
        try Data(repeating: 0xCC, count: 5).write(to: root.appendingPathComponent("tiny.txt"))

        let outside = try Files.workspace()
        defer { try? Files.fm.removeItem(at: outside) }
        let outsideFile = outside.appendingPathComponent("secret.txt")
        try Data("keep".utf8).write(to: outsideFile)
        try Files.fm.createSymbolicLink(at: root.appendingPathComponent("link.txt"), withDestinationURL: outsideFile)

        let report = try ScanReport.scan(root)
        XCTAssertEqual(report.largestFiles.map(\.path), ["big.bin", "dup1.bin", "Sub/dup2.bin", "tiny.txt"])
        XCTAssertEqual(report.groups, [["Sub/dup2.bin", "dup1.bin"]])
        XCTAssertEqual(report.groupSizes, [100])
        XCTAssertEqual(report.reclaimable, 100)
        XCTAssertEqual(report.emptyFolders, ["Empty/Nested"])

        // Deleting one duplicate leaves the other copy intact and drops reclaimable bytes to 0.
        try ScanReport.deleteFile("Sub/dup2.bin", in: root)
        XCTAssertTrue(Files.fm.fileExists(atPath: root.appendingPathComponent("dup1.bin").path))
        let updated = try ScanReport.scan(root)
        XCTAssertTrue(updated.groups.isEmpty)
        XCTAssertEqual(updated.reclaimable, 0)

        // A folder that gained a file after scanning must not be deleted as empty.
        let appeared = root.appendingPathComponent("Empty/Nested/new.txt")
        try Data("saved".utf8).write(to: appeared)
        XCTAssertThrowsError(try ScanReport.deleteEmptyFolder("Empty/Nested", in: root))
        XCTAssertEqual(try Data(contentsOf: appeared), Data("saved".utf8))

        // Removing the file allows safe removal of the empty folders; path traversal and symlinks are rejected.
        try Files.fm.removeItem(at: appeared)
        try ScanReport.deleteEmptyFolder("Empty/Nested", in: root)
        try ScanReport.deleteEmptyFolder("Empty", in: root)
        XCTAssertFalse(Files.fm.fileExists(atPath: root.appendingPathComponent("Empty").path))
        XCTAssertThrowsError(try ScanReport.deleteFile("../secret.txt", in: root))
        XCTAssertThrowsError(try ScanReport.deleteFile("link.txt", in: root))
        XCTAssertEqual(try Data(contentsOf: outsideFile), Data("keep".utf8))
    }

    @MainActor func testIncomingPreviewEligibilityAndSameShareSendGuard() throws {
        let base = try Files.workspace()
        defer { try? Files.fm.removeItem(at: base) }
        let cad = base.appendingPathComponent("part.step")
        let rar = base.appendingPathComponent("game.rar")
        let dir = base.appendingPathComponent("Folder")
        try Data("step".utf8).write(to: cad)
        try Data("rar".utf8).write(to: rar)
        try Files.fm.createDirectory(at: dir, withIntermediateDirectories: false)

        XCTAssertEqual(Incoming.previewableURLs([cad, rar, dir]), [cad])
        XCTAssertEqual(Incoming.browsableArchive([rar]), rar)
        XCTAssertNil(Incoming.browsableArchive([cad]))
        XCTAssertNil(Incoming.browsableArchive([rar, cad]))

        let shareA = try Share(host: "MSI", share: "Shared", user: "amin", password: "pw")
        let shareB = try Share(host: "msi", share: "shared", user: "amin", password: "pw")
        XCTAssertFalse(SendRule.allows(.share(shareB, "/CAD/"), sourceFolder: nil, origin: .share(shareA, "/cad")))
        XCTAssertTrue(SendRule.allows(.share(shareB, "/CAD/Out"), sourceFolder: nil, origin: .share(shareA, "/cad")))
    }

    @MainActor func testPlaceRootsScanFindsCrossFolderDuplicatesDeduplicatesOverlapsAndSkipsCloudStubs() async throws {
        let base = try Files.workspace()
        defer {
            Places.shared.clearForTesting(.iCloudDrive)
            UserDefaults.standard.removeObject(forKey: Places.storeKey)
            try? Files.fm.removeItem(at: base)
        }

        let cloudRoot = base.appendingPathComponent("com~apple~CloudDocs")
        let downloads = cloudRoot.appendingPathComponent("Downloads")
        let pagesDocs = base.appendingPathComponent("PagesContainer/Documents")
        try Files.fm.createDirectory(at: downloads, withIntermediateDirectories: true)
        try Files.fm.createDirectory(at: pagesDocs.appendingPathComponent("Drafts"), withIntermediateDirectories: true)
        try Files.fm.createDirectory(at: pagesDocs.appendingPathComponent("EmptyAppSub"), withIntermediateDirectories: true)

        let body = Data("identical-manual-content".utf8)
        try body.write(to: downloads.appendingPathComponent("manual.pdf"))
        try body.write(to: downloads.appendingPathComponent("manual (1).pdf"))
        try body.write(to: pagesDocs.appendingPathComponent("Drafts/Copy of manual.pdf"))
        try Data("unique".utf8).write(to: cloudRoot.appendingPathComponent("notes.txt"))

        // Two undownloaded iCloud stubs with identical bytes must be skipped rather than grouped as duplicates.
        let stubBytes = Data("cloud-stub-plist".utf8)
        try stubBytes.write(to: cloudRoot.appendingPathComponent(".photo1.heic.icloud"))
        try stubBytes.write(to: cloudRoot.appendingPathComponent(".photo2.heic.icloud"))

        // Add the iCloud Drive root, an external app folder, AND an overlapping subfolder (Downloads).
        _ = await Places.shared.add([cloudRoot, pagesDocs, downloads], to: .iCloudDrive)
        let roots = Places.shared.scanRoots(for: .iCloudDrive)
        XCTAssertEqual(roots.count, 3)

        let report = try ScanReport.scan(roots)
        XCTAssertEqual(report.notDownloaded, 2)
        XCTAssertEqual(report.groups.count, 1)
        let group = try XCTUnwrap(report.groups.first)
        XCTAssertEqual(group.count, 3)
        XCTAssertTrue(group.contains("Downloads/manual.pdf"))
        XCTAssertTrue(group.contains("Downloads/manual (1).pdf"))
        XCTAssertEqual(report.reclaimable, Int64(body.count * 2))

        // Smart selection keeps the clean original "Downloads/manual.pdf" unselected and selects both copies.
        let extras = report.recommendedExtraCopies()
        XCTAssertEqual(extras.count, 2)
        XCTAssertFalse(extras.contains("Downloads/manual.pdf"))
        XCTAssertEqual(report.fullySelectedGroupCount(for: extras), 0)
        XCTAssertEqual(report.fullySelectedGroupCount(for: Set(group)), 1)
        XCTAssertEqual(report.selectedBytes(for: extras), Int64(body.count * 2))

        // Batch-deleting selected extras and the app folder's empty subfolder across multiple roots in one pass.
        let outcome = report.deleteSelection(files: extras, emptyFolders: Set(report.emptyFolders), in: roots)
        XCTAssertEqual(outcome.deletedFiles, 2)
        XCTAssertEqual(outcome.deletedFolders, 1)
        XCTAssertTrue(outcome.failures.isEmpty)

        let rescanned = try ScanReport.scan(roots)
        XCTAssertTrue(rescanned.groups.isEmpty)
        XCTAssertEqual(rescanned.emptyFolders, ["Documents/Drafts"])
        XCTAssertEqual(rescanned.reclaimable, 0)
        XCTAssertEqual(try Data(contentsOf: downloads.appendingPathComponent("manual.pdf")), body)
        XCTAssertFalse(Files.fm.fileExists(atPath: downloads.appendingPathComponent("manual (1).pdf").path))
        XCTAssertFalse(Files.fm.fileExists(atPath: pagesDocs.appendingPathComponent("Drafts/Copy of manual.pdf").path))
    }

    func testBatchDeleteSelectionHandlesManyDuplicatesAndNestedEmptyFolders() throws {
        let root = try Files.workspace()
        defer { try? Files.fm.removeItem(at: root) }
        try Files.fm.createDirectory(at: root.appendingPathComponent("Archive"), withIntermediateDirectories: true)
        try Files.fm.createDirectory(at: root.appendingPathComponent("Stale/DeepEmpty"), withIntermediateDirectories: true)

        let alpha = Data(repeating: 0x31, count: 250)
        let beta = Data(repeating: 0x32, count: 120)
        try alpha.write(to: root.appendingPathComponent("part.stl"))
        try alpha.write(to: root.appendingPathComponent("part 2.stl"))
        try alpha.write(to: root.appendingPathComponent("Archive/part - copy.stl"))
        try beta.write(to: root.appendingPathComponent("drawing.dxf"))
        try beta.write(to: root.appendingPathComponent("drawing (1).dxf"))

        let scanRoots = [ScanRoot(url: root)]
        let report = try ScanReport.scan(scanRoots)
        XCTAssertEqual(report.groups.count, 2)
        XCTAssertEqual(report.reclaimable, 250 * 2 + 120)

        let extras = report.recommendedExtraCopies()
        XCTAssertEqual(extras, ["Archive/part - copy.stl", "drawing (1).dxf", "part 2.stl"])

        let outcome = report.deleteSelection(files: extras, emptyFolders: ["Stale/DeepEmpty"], in: scanRoots)
        XCTAssertEqual(outcome.deletedFiles, 3)
        XCTAssertEqual(outcome.deletedFolders, 1)
        XCTAssertTrue(outcome.failures.isEmpty)

        let after = try ScanReport.scan(scanRoots)
        XCTAssertTrue(after.groups.isEmpty)
        XCTAssertEqual(after.emptyFolders, ["Archive", "Stale"])
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("part.stl")), alpha)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("drawing.dxf")), beta)
    }

    func testAppVersionEndsWithBuildNumber() {
        let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        XCTAssertNotNil(shortVersion)
        XCTAssertNotNil(build)
        let parts = (shortVersion ?? "").split(separator: ".").map(String.init)
        XCTAssertEqual(parts.count, 3, "Expected <major>.<minor>.<build>, got \(shortVersion ?? "nil")")
        XCTAssertEqual(parts.last, build, "Expected CFBundleShortVersionString (\(shortVersion ?? "nil")) to end with CFBundleVersion (\(build ?? "nil"))")
    }
}


extension DailyPolishTests {
    func testBenchmarkStageCleansUpOnSuccessAndFailure() async throws {
        let root = try Files.workspace()
        defer { try? Files.fm.removeItem(at: root) }
        let recovery = ShareRecovery(directory: root)
        let server = try Share(host: "nas", share: "work", user: "fixture", password: "pw")
        let folder = ShareFolder(server, "/")
        let remote = BenchmarkMock()
        let value = try await recovery.withBenchmarkStage(in: folder, remote: remote) { stage in
            await remote.add(stage)
            return 42
        }
        XCTAssertEqual(value, 42)
        let namesAfter = try await remote.names()
        XCTAssertEqual(namesAfter, ["keep.txt"])
        do {
            let _: Bool = try await recovery.withBenchmarkStage(in: folder, remote: remote) { stage in
                await remote.add(stage)
                throw CancellationError()
            }
            XCTFail("Cancelled test must not succeed")
        } catch is CancellationError {}
        let namesAfterCancel = try await remote.names()
        XCTAssertEqual(namesAfterCancel, ["keep.txt"])
        XCTAssertTrue(try Files.fm.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    private actor BenchmarkMock: RecoveryDirectory {
        var items = Set(["keep.txt"])
        var disconnected = false
        func names() async throws -> [String] { items.sorted() }
        func rename(_ from: String, to: String) async throws { throw ExplorerError("Unexpected rename") }
        func remove(_ name: String) async throws {
            if disconnected { throw ExplorerError("Disconnected") }
            items.remove(name)
        }
        func add(_ name: String) { items.insert(name) }
        func setDisconnected(_ value: Bool) { disconnected = value }
    }

    func testBenchmarkReadSizeOrderAndIndependentVerification() async throws {
        typealias Size = Transfer.BenchmarkReadSize
        XCTAssertEqual(Size.passes(compare: false, smallFirst: true), [.negotiated])
        XCTAssertEqual(Size.passes(compare: true, smallFirst: true), [.small, .negotiated, .negotiated, .small])
        let passes = Size.passes(compare: true, smallFirst: false)
        XCTAssertEqual(passes, [.negotiated, .small, .small, .negotiated])
        XCTAssertNil(Size.negotiated.limit)
        XCTAssertEqual(Size.small.limit, 524_288)

        let root = try Files.workspace()
        defer { try? Files.fm.removeItem(at: root) }
        let target = root.appendingPathComponent("download")
        let data = Data("benchmark bytes".utf8)
        let digest = SHA256.hash(data: data)
        let samples = try await Transfer.verifiedBenchmarkReads(passes: passes, target: target, expected: digest,
                                                                meter: TransferMeter()) { _, pass in
            XCTAssertFalse(Files.fm.fileExists(atPath: target.path))
            try data.write(to: target)
            return Double(pass)
        }
        XCTAssertEqual(samples.map(\.size), passes)
        XCTAssertEqual(samples.map(\.seconds), [1, 2, 3, 4])
        XCTAssertFalse(Files.fm.fileExists(atPath: target.path))

        var lastPass = 0
        do {
            _ = try await Transfer.verifiedBenchmarkReads(passes: passes, target: target, expected: digest,
                                                         meter: TransferMeter()) { _, pass in
                lastPass = pass
                try (pass == 3 ? Data(repeating: 0, count: data.count) : data).write(to: target)
                return 1
            }
            XCTFail("An equal-length corrupt third download must invalidate the comparison")
        } catch let error as ExplorerError {
            XCTAssertTrue(error.localizedDescription.contains("SHA-256"))
        }
        XCTAssertEqual(lastPass, 3)
    }

    func testBenchmarkRandomPayloadDigestAndCancellation() throws {
        let root = try Files.workspace()
        defer { try? Files.fm.removeItem(at: root) }
        let file = root.appendingPathComponent("data")
        let meter = TransferMeter()
        let count: Int64 = 1_048_579
        let hash = try Transfer.benchmarkPayload(at: file, bytes: count, meter: meter)
        XCTAssertEqual(Int64(try Data(contentsOf: file).count), count)
        XCTAssertEqual(hash, try Transfer.benchmarkDigest(at: file, meter: meter))
        XCTAssertNotEqual(hash, SHA256.hash(data: Data(repeating: 0, count: Int(count))))
        meter.cancel()
        XCTAssertThrowsError(try Transfer.benchmarkDigest(at: file, meter: meter))
    }
}


extension DailyPolishTests {
    func testBenchmarkCleanupRecoversAfterDisconnection() async throws {
        let root = try Files.workspace()
        defer { try? Files.fm.removeItem(at: root) }
        let recovery = ShareRecovery(directory: root)
        let server = try Share(host: "nas", share: "work", user: "fixture", password: "pw")
        let folder = ShareFolder(server, "/")
        let remote = BenchmarkMock()
        do {
            let _: Int = try await recovery.withBenchmarkStage(in: folder, remote: remote) { stage in
                await remote.add(stage)
                await remote.setDisconnected(true)
                return 1
            }
            XCTFail("A pending cleanup must not be reported as successful")
        } catch is ExplorerError {}
        let pending = try await remote.names()
        XCTAssertEqual(pending.count, 2)
        XCTAssertTrue(pending.contains { $0.hasPrefix(".NX-") })
        XCTAssertEqual(try Files.fm.contentsOfDirectory(atPath: root.path).count, 1)
        await remote.setDisconnected(false)
        let relaunched = ShareRecovery(directory: root)
        try await relaunched.recover(in: folder, remote: remote)
        let recovered = try await remote.names()
        XCTAssertEqual(recovered, ["keep.txt"])
        XCTAssertTrue(try Files.fm.contentsOfDirectory(atPath: root.path).isEmpty)
    }
}
