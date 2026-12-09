import XCTest
import SwiftUI
@testable import Newexplorer

final class Build34Tests: XCTestCase {
    private func makeEntry(_ name: String, isFolder: Bool = false, bytes: Int64? = nil, date: Date? = nil) -> Entry {
        Entry(id: name, name: name, isFolder: isFolder, bytes: bytes, date: date)
    }

    @MainActor func testLocationNavigationKeyAndChildRowID() throws {
        let root = try Files.workspace()
        defer { try? Files.fm.removeItem(at: root) }
        let alpha = root.appendingPathComponent("Alpha")
        let deep = alpha.appendingPathComponent("Deep")
        try Files.fm.createDirectory(at: deep, withIntermediateDirectories: true)

        let grant = FolderGrant(root)
        let rootLoc = Location.folder(grant, root)
        let alphaLoc = Location.folder(grant, alpha)
        let deepLoc = Location.folder(grant, deep)

        XCTAssertNotEqual(rootLoc.navigationKey, alphaLoc.navigationKey)
        XCTAssertEqual(alphaLoc.childRowID(inside: rootLoc), "Alpha")
        XCTAssertEqual(deepLoc.childRowID(inside: alphaLoc), "Deep")
        // Jumping up via breadcrumb from Deep to Root highlights Alpha along the path.
        XCTAssertEqual(deepLoc.childRowID(inside: rootLoc), "Alpha")
        XCTAssertNil(rootLoc.childRowID(inside: alphaLoc))

        // SMB share navigation keys normalize case and infer child folder names.
        let shareA = try Share(host: "NAS.local", share: "Media", user: "u", password: "p")
        let shareB = try Share(host: "nas.local", share: "media", user: "u", password: "p")
        let smbRoot = Location.share(shareA, "/")
        let smbSub = Location.share(shareB, "/Movies/2026")
        XCTAssertEqual(Location.share(shareA, "/Movies").navigationKey, Location.share(shareB, "/movies/").navigationKey)
        XCTAssertEqual(smbSub.childRowID(inside: smbRoot), "Movies")
        XCTAssertEqual(smbSub.childRowID(inside: Location.share(shareA, "/Movies")), "2026")

        // Archive inner subfolders and archive file inside parent folder.
        let zipURL = root.appendingPathComponent("pack.zip")
        try Data().write(to: zipURL)
        let ref = ArchiveRef(url: zipURL, parent: rootLoc)
        let archRoot = Location.archive(ref, "")
        let archSub = Location.archive(ref, "src/ui")
        XCTAssertEqual(archSub.childRowID(inside: archRoot), "src")
        XCTAssertEqual(archSub.childRowID(inside: Location.archive(ref, "src")), "src/ui")
        XCTAssertEqual(archRoot.childRowID(inside: rootLoc), "pack.zip")
        XCTAssertEqual(archSub.childRowID(inside: rootLoc), "pack.zip")

        // Photos subfolder inside Photos root.
        XCTAssertEqual(Location.photos(.videos).childRowID(inside: .photos(nil)), PhotoFolder.videos.id)
    }

    @MainActor func testPaneNavigationPreservesScrollAnchorAndHistory() async throws {
        let suiteName = "Build34NavTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SortStore(defaults: defaults)

        let root = try Files.workspace()
        defer { try? Files.fm.removeItem(at: root) }
        let alpha = root.appendingPathComponent("Alpha")
        let gamma = root.appendingPathComponent("Gamma")
        let deep = gamma.appendingPathComponent("Deep")
        try Files.fm.createDirectory(at: alpha, withIntermediateDirectories: true)
        try Files.fm.createDirectory(at: deep, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: root.appendingPathComponent("z.txt"))
        try Data("b".utf8).write(to: gamma.appendingPathComponent("note.txt"))
        try Data("c".utf8).write(to: deep.appendingPathComponent("leaf.txt"))

        let grant = FolderGrant(root)
        let rootLoc = Location.folder(grant, root)
        let gammaLoc = Location.folder(grant, gamma)
        let deepLoc = Location.folder(grant, deep)

        let pane = Pane(label: "NavTest.\(UUID().uuidString)", sortStore: store)
        await pane.open(rootLoc, recordHistory: false)
        XCTAssertFalse(pane.canGoBack)
        XCTAssertFalse(pane.canGoForward)

        // Descend into Gamma from its row, then into Deep.
        await pane.open(gammaLoc, fromRowID: "Gamma")
        XCTAssertTrue(pane.canGoBack)
        XCTAssertNil(pane.pendingScrollTarget)

        // Mark a scrolled row visible in Gamma before descending into Deep.
        pane.rowAppeared("note.txt")
        await pane.open(deepLoc, fromRowID: "Deep")
        XCTAssertTrue(pane.canGoBack)

        // Parent from Deep -> Gamma restores scroll to Deep with highlight.
        await pane.goToParent()
        XCTAssertEqual(pane.location.navigationKey, gammaLoc.navigationKey)
        XCTAssertEqual(pane.pendingScrollTarget?.rowID, "Deep")
        XCTAssertEqual(pane.pendingScrollTarget?.highlight, true)

        // Consume scroll target, simulate scrolling to note.txt, then Parent -> Root restores Gamma.
        if let token = pane.pendingScrollTarget?.token { pane.consumePendingScrollTarget(token) }
        XCTAssertNil(pane.pendingScrollTarget)
        pane.rowAppeared("note.txt")
        await pane.goToParent()
        XCTAssertEqual(pane.location.navigationKey, rootLoc.navigationKey)
        XCTAssertEqual(pane.pendingScrollTarget?.rowID, "Gamma")
        XCTAssertEqual(pane.pendingScrollTarget?.highlight, true)

        // Back returns to Gamma and restores the scrolled visible row (note.txt) without highlight flash.
        await pane.goBack()
        XCTAssertEqual(pane.location.navigationKey, gammaLoc.navigationKey)
        XCTAssertEqual(pane.pendingScrollTarget?.rowID, "note.txt")
        XCTAssertEqual(pane.pendingScrollTarget?.highlight, false)
        XCTAssertTrue(pane.canGoForward)

        // Forward returns to Root and restores Gamma with highlight.
        await pane.goForward()
        XCTAssertEqual(pane.location.navigationKey, rootLoc.navigationKey)
        XCTAssertEqual(pane.pendingScrollTarget?.rowID, "Gamma")
        XCTAssertEqual(pane.pendingScrollTarget?.highlight, true)

        // Cold launch deep inside tree still restores child row when hitting Parent.
        let cold = Pane(label: "ColdNavTest.\(UUID().uuidString)", sortStore: store)
        await cold.open(deepLoc, recordHistory: false)
        XCTAssertFalse(cold.canGoBack)
        await cold.goToParent()
        XCTAssertEqual(cold.location.navigationKey, gammaLoc.navigationKey)
        XCTAssertEqual(cold.pendingScrollTarget?.rowID, "Deep")
        XCTAssertEqual(cold.pendingScrollTarget?.highlight, true)
    }

    func testFileTypeStylesAndLegacySymbols() {
        let folder = FileIcon.style(for: "Projects", isFolder: true)
        XCTAssertEqual(folder.symbol, "folder.fill")
        XCTAssertNil(folder.tag)

        let md = FileIcon.style(for: "README.md", isFolder: false)
        XCTAssertEqual(md.tag, "MD")
        XCTAssertEqual(md.symbol, "doc.richtext.fill")

        let scad = FileIcon.style(for: "bracket.scad", isFolder: false)
        XCTAssertEqual(scad.tag, "SCAD")
        XCTAssertEqual(scad.badgeSymbol, "cube.fill")

        let step = FileIcon.style(for: "gear.step", isFolder: false)
        XCTAssertEqual(step.tag, "STEP")
        XCTAssertEqual(step.symbol, "cube.fill")

        let stl = FileIcon.style(for: "part.stl", isFolder: false)
        XCTAssertEqual(stl.tag, "STL")

        let dxf = FileIcon.style(for: "plate.dxf", isFolder: false)
        XCTAssertEqual(dxf.tag, "DXF")
        XCTAssertEqual(dxf.badgeSymbol, "ruler.fill")

        let gcode = FileIcon.style(for: "benchy.gcode", isFolder: false)
        XCTAssertEqual(gcode.tag, "GCODE")

        let zip = FileIcon.style(for: "backup.7z", isFolder: false)
        XCTAssertEqual(zip.tag, "7Z")
        XCTAssertEqual(zip.symbol, "archivebox.fill")

        let pdf = FileIcon.style(for: "manual.pdf", isFolder: false)
        XCTAssertEqual(pdf.tag, "PDF")
        XCTAssertEqual(pdf.badgeSymbol, "doc.richtext.fill")

        let photo = FileIcon.style(for: "IMG_001.HEIC", isFolder: false)
        XCTAssertEqual(photo.tag, "HEIC")
        XCTAssertEqual(photo.badgeSymbol, "photo.fill")

        let video = FileIcon.style(for: "clip.mov", isFolder: false)
        XCTAssertEqual(video.tag, "MOV")
        XCTAssertEqual(video.badgeSymbol, "play.fill")

        let audio = FileIcon.style(for: "track.mp3", isFolder: false)
        XCTAssertEqual(audio.tag, "MP3")
        XCTAssertEqual(audio.badgeSymbol, "music.note")

        let cfg = FileIcon.style(for: "printer.cfg", isFolder: false)
        XCTAssertEqual(cfg.tag, "CFG")

        let shell = FileIcon.style(for: "build.sh", isFolder: false)
        XCTAssertEqual(shell.tag, "SH")

        let ipa = FileIcon.style(for: "Newexplorer.ipa", isFolder: false)
        XCTAssertEqual(ipa.tag, "IPA")

        let unknown = FileIcon.style(for: "blob.xyz", isFolder: false)
        XCTAssertEqual(unknown.tag, "XYZ")
        XCTAssertEqual(unknown.symbol, "doc.fill")

        let noExt = FileIcon.style(for: "unknown_blob", isFolder: false)
        XCTAssertNil(noExt.tag)

        // Legacy symbol helper remains unchanged.
        XCTAssertEqual(FileIcon.symbol(for: "manual.pdf", isFolder: false), "doc.richtext")
        XCTAssertEqual(FileIcon.symbol(for: "clip.mov", isFolder: false), "film")
        XCTAssertEqual(FileIcon.symbol(for: "part.scad", isFolder: false), "cube.transparent")
    }

    func testListOrderFoldersFirstAndSerialization() {
        let rows = [
            makeEntry("alpha.txt", isFolder: false, bytes: 100),
            makeEntry("Zebra", isFolder: true),
            makeEntry("beta.txt", isFolder: false, bytes: 500),
            makeEntry("Archive", isFolder: true)
        ]

        let foldersTop = ListOrder(key: .name, reversed: false, foldersFirst: true)
        XCTAssertEqual(foldersTop.sorted(rows).map(\.name), ["Archive", "Zebra", "alpha.txt", "beta.txt"])
        XCTAssertEqual(foldersTop.stored, "name")

        let mixed = ListOrder(key: .name, reversed: false, foldersFirst: false)
        XCTAssertEqual(mixed.sorted(rows).map(\.name), ["alpha.txt", "Archive", "beta.txt", "Zebra"])
        XCTAssertEqual(mixed.stored, "name.mixed")

        let revMixed = ListOrder(key: .date, reversed: true, foldersFirst: false)
        XCTAssertEqual(revMixed.stored, "date.reversed.mixed")
        XCTAssertEqual(ListOrder(stored: revMixed.stored, fallback: ListOrder(key: .name)), revMixed)

        // Backwards compatibility with 0.17.x stored strings.
        let legacy = ListOrder(stored: "size.reversed", fallback: ListOrder(key: .name))
        XCTAssertEqual(legacy, ListOrder(key: .size, reversed: true, foldersFirst: true))
    }

    @MainActor func testSortStorePerFolderPersistenceAndGlobalDefault() async throws {
        let suiteName = "Build34SortTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let root = try Files.workspace()
        defer { try? Files.fm.removeItem(at: root) }
        let dirA = root.appendingPathComponent("FolderA")
        let dirB = root.appendingPathComponent("FolderB")
        try Files.fm.createDirectory(at: dirA, withIntermediateDirectories: true)
        try Files.fm.createDirectory(at: dirB, withIntermediateDirectories: true)
        try Data("12345".utf8).write(to: dirA.appendingPathComponent("small.txt"))
        try Data(repeating: 1, count: 100).write(to: dirA.appendingPathComponent("big.txt"))
        try Files.fm.createDirectory(at: dirA.appendingPathComponent("Sub"), withIntermediateDirectories: true)

        let grant = FolderGrant(root)
        let locA = Location.folder(grant, dirA)
        let locB = Location.folder(grant, dirB)

        let store = SortStore(defaults: defaults)
        let paneA = Pane(label: "PersistA.\(UUID().uuidString)", sortStore: store)
        let paneB = Pane(label: "PersistB.\(UUID().uuidString)", sortStore: store)
        await paneA.open(locA, recordHistory: false)
        await paneB.open(locB, recordHistory: false)

        // Sort FolderA by size and disable foldersFirst; FolderB stays on default Name.
        paneA.sort(by: .size)
        paneA.setFoldersFirst(false)
        XCTAssertEqual(paneA.sortOrder, ListOrder(key: .size, reversed: false, foldersFirst: false))
        XCTAssertTrue(paneA.hasFolderSortOverride)
        XCTAssertEqual(paneA.shown.map(\.name), ["big.txt", "small.txt", "Sub"])
        XCTAssertEqual(paneB.sortOrder, ListOrder(key: .name, reversed: false, foldersFirst: true))
        XCTAssertFalse(paneB.hasFolderSortOverride)

        // Simulate app relaunch with a fresh SortStore reading the same UserDefaults.
        let relaunchedStore = SortStore(defaults: defaults)
        let relaunchedPaneA = Pane(label: "RelaunchedA.\(UUID().uuidString)", sortStore: relaunchedStore)
        await relaunchedPaneA.open(locA, recordHistory: false)
        XCTAssertEqual(relaunchedPaneA.sortOrder, ListOrder(key: .size, reversed: false, foldersFirst: false))
        XCTAssertEqual(relaunchedPaneA.shown.map(\.name), ["big.txt", "small.txt", "Sub"])

        // Set FolderA's sort as global default (clearing overrides); paneB and new tabs inherit it immediately.
        paneA.applySortAsDefault(clearOverrides: true)
        XCTAssertEqual(paneB.sortOrder, ListOrder(key: .size, reversed: false, foldersFirst: false))
        XCTAssertFalse(paneA.hasFolderSortOverride)
        let newTab = Pane(label: "extra.99.\(UUID().uuidString)", sortStore: store)
        await newTab.open(locB, recordHistory: false)
        XCTAssertEqual(newTab.sortOrder, ListOrder(key: .size, reversed: false, foldersFirst: false))

        // Per-folder override on FolderB and reset back to global default.
        paneB.sort(by: .kind)
        XCTAssertTrue(paneB.hasFolderSortOverride)
        XCTAssertEqual(paneB.sortOrder.key, .kind)
        XCTAssertEqual(newTab.sortOrder.key, .kind) // Same folder updates live across tabs.
        paneB.resetFolderSort()
        XCTAssertFalse(paneB.hasFolderSortOverride)
        XCTAssertEqual(paneB.sortOrder, ListOrder(key: .size, reversed: false, foldersFirst: false))

        // Photos default remains independent from file folders.
        XCTAssertEqual(store.defaultPhotoSort, ListOrder(key: .date))
    }

    func testChecksumVerificationFormats() {
        let sha = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        let md5 = "d41d8cd98f00b204e9800998ecf8427e"

        XCTAssertEqual(MediaInfo.verifyChecksum("", sha256: sha, md5: md5), .empty)
        XCTAssertEqual(MediaInfo.verifyChecksum("   \n\t  ", sha256: sha, md5: md5), .empty)
        XCTAssertEqual(MediaInfo.verifyChecksum(sha, sha256: sha, md5: md5), .matched(algorithm: "SHA-256"))
        XCTAssertEqual(MediaInfo.verifyChecksum(sha.uppercased(), sha256: sha, md5: md5), .matched(algorithm: "SHA-256"))
        XCTAssertEqual(MediaInfo.verifyChecksum(md5.uppercased(), sha256: sha, md5: md5), .matched(algorithm: "MD5"))
        XCTAssertEqual(MediaInfo.verifyChecksum("\(sha)  Newexplorer-v0.18.34-unsigned.ipa\n", sha256: sha, md5: md5), .matched(algorithm: "SHA-256"))
        XCTAssertEqual(MediaInfo.verifyChecksum("SHA-256: \(sha)", sha256: sha, md5: md5), .matched(algorithm: "SHA-256"))
        XCTAssertEqual(MediaInfo.verifyChecksum("MD5 (archive.zip) = \(md5)", sha256: sha, md5: md5), .matched(algorithm: "MD5"))
        XCTAssertEqual(MediaInfo.verifyChecksum("d41d 8cd9 8f00 b204 e980 0998 ecf8 427e", sha256: sha, md5: md5), .matched(algorithm: "MD5"))
        XCTAssertEqual(MediaInfo.verifyChecksum("00000000000000000000000000000000", sha256: sha, md5: md5), .mismatch)
    }

    @MainActor func testScreenWakeLockReferenceCountingAndPersistence() throws {
        let suiteName = "Build34WakeLockTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var applied: [Bool] = []
        let lock = ScreenWakeLock(defaults: defaults) { applied.append($0) }
        XCTAssertTrue(lock.enabled)
        XCTAssertFalse(lock.isKeepingAwake)

        let t1 = lock.acquire()
        XCTAssertTrue(lock.isKeepingAwake)
        XCTAssertEqual(lock.activeCount, 1)
        XCTAssertEqual(applied.last, true)

        let t2 = lock.acquire()
        XCTAssertEqual(lock.activeCount, 2)
        lock.release(t1)
        XCTAssertTrue(lock.isKeepingAwake)
        XCTAssertEqual(applied.last, true)

        // Disabling the preference immediately releases the idle timer even while work is active.
        lock.enabled = false
        XCTAssertFalse(lock.isKeepingAwake)
        XCTAssertEqual(applied.last, false)

        // Preference persists across relaunch.
        let reloaded = ScreenWakeLock(defaults: defaults) { _ in }
        XCTAssertFalse(reloaded.enabled)

        // Re-enabling while t2 is still held re-engages the wake lock until t2 is released.
        lock.enabled = true
        XCTAssertTrue(lock.isKeepingAwake)
        XCTAssertEqual(applied.last, true)

        lock.release(t2)
        XCTAssertFalse(lock.isKeepingAwake)
        XCTAssertEqual(applied.last, false)
    }

    func testShareSpeedReportFormatting() {
        let result = Transfer.BenchmarkResult(
            bytes: 32 * 1024 * 1024,
            uploadSeconds: 0.80,
            reads: [
                Transfer.BenchmarkRead(size: .negotiated, seconds: 0.64),
                Transfer.BenchmarkRead(size: .small, seconds: 0.72)
            ],
            diagnostics: "negotiated readSize=1048576, avg=1.4 ms",
            engine: .pipelined
        )
        let text = ShareSpeedSheet.formattedReport(
            computer: "MSI",
            folder: "shared/",
            sizeMiB: 32,
            result: result,
            lanResult: "LAN upload 95.2 MB/s · download 102.4 MB/s",
            version: "0.18.34"
        )
        XCTAssertTrue(text.contains("NewExplorer v0.18.34 SMB Speed Report"))
        XCTAssertTrue(text.contains("Share: MSI/shared/ (32 MiB)"))
        XCTAssertTrue(text.contains("Engine: " + SMBEngine.pipelined.title))
        XCTAssertTrue(text.contains("iPhone → Windows:"))
        XCTAssertTrue(text.contains("Download 1 (Server maximum):"))
        XCTAssertTrue(text.contains("Download 2 (512 KiB cap):"))
        XCTAssertTrue(text.contains("SHA-256 verified"))
        XCTAssertTrue(text.contains("negotiated readSize=1048576"))
        XCTAssertTrue(text.contains("LAN upload 95.2 MB/s"))
    }
}
