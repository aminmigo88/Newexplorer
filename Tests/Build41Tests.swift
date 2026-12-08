import BackgroundTasks
import CryptoKit
import Foundation
import UIKit
import XCTest
@testable import Newexplorer

private actor PeakCounter {
    private(set) var now = 0
    private(set) var peak = 0
    func enter() {
        now += 1
        peak = max(peak, now)
    }
    func leave() { now -= 1 }
}

final class Build41Tests: XCTestCase {
    // MARK: - Fixtures

    /// The smallest file NewExplorer Companion accepts as an update: an x86-64 PE header and the version marker.
    static func fakeCompanionExe(version: String) -> Data {
        var bytes = [UInt8](repeating: 0, count: 0x200)
        bytes[0] = 0x4D
        bytes[1] = 0x5A
        bytes[0x3C] = 0x80
        bytes[0x80] = 0x50
        bytes[0x81] = 0x45
        bytes[0x84] = 0x64
        bytes[0x85] = 0x86
        bytes += Array("<string>NewExplorerCompanion/\(version)</string>".utf8)
        return Data(bytes)
    }

    /// G-code shaped like Bambu Studio's (header block, `; CHANGE_LAYER`, relative E, CRLF line ends).
    static func bambuGCode(layers: Int, label: String) -> String {
        var lines = [
            "; HEADER_BLOCK_START",
            "; BambuStudio 01.09.07.52",
            "; model printing time: 1h 2m 3s; total estimated time: 1h 8m 15s",
            "; total layer number: \(layers)",
            "; total filament length [mm] : 4521.52",
            "; total filament weight [g] : 13.48",
            "; HEADER_BLOCK_END",
            "; \(label)",
            "M140 S65",
            "M104 S220",
            "G90",
            "M83",
        ]
        for layer in 1...layers {
            let z = String(format: "%.1f", Double(layer) * 0.2)
            lines += [
                "; CHANGE_LAYER",
                "; Z_HEIGHT: \(z)",
                "G1 Z\(z) F600",
                "G1 X10 Y10 F9000",
                "G1 X40 Y10 E1.2 F1800",
                "G1 X40 Y30 E0.8",
            ]
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    @MainActor static func png(side: Int, color: UIColor) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: side, height: side)
        return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }

    // MARK: - 1. USB PIN: headers only, WebDAV sign-in, new PIN after 10 different wrong PINs

    @MainActor func testUSBPinOnlyInHeadersWebDAVSignInAndNewPinAfterTenDifferentWrongPins() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("NXUSB41-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try Data("hello".utf8).write(to: scratch.appendingPathComponent("note.txt"))

        let bridge = USBBridgeService.shared
        bridge.stop()
        bridge.registerPaneProvider {
            [USBPaneFolderSnapshot(id: "pane_a", title: "Pane A · Scratch", url: scratch, grant: FolderGrant(scratch))]
        }
        try bridge.start(iphonePort: 0, reversePort: 0)
        defer {
            bridge.stop()
            bridge.registerPaneProvider { [] }
        }
        let port = bridge.iphonePort
        let pin = bridge.pairingPin
        XCTAssertEqual(pin.count, 6)
        XCTAssertFalse(bridge.pinRotatedAfterWrongTries)

        let cfg = URLSessionConfiguration.ephemeral
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let client = URLSession(configuration: cfg)
        defer { client.invalidateAndCancel() }
        func send(_ path: String, method: String = "GET", headers: [String: String] = [:]) async throws -> (Data, HTTPURLResponse) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
            request.httpMethod = method
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            let (data, response) = try await client.data(for: request)
            return (data, try XCTUnwrap(response as? HTTPURLResponse))
        }
        func basic(_ password: String) -> String {
            "Basic " + Data("any-user:\(password)".utf8).base64EncodedString()
        }

        // 1. A PIN in the link is ignored, and the dashboard's API gets no sign-in challenge (no browser password box).
        let (_, inLink) = try await send("/_nx_usb/roots?pin=\(pin)")
        XCTAssertEqual(inLink.statusCode, 401)
        XCTAssertNil(inLink.value(forHTTPHeaderField: "WWW-Authenticate"))

        // 2. WebDAV apps are asked for the PIN as password, and sign in with any user name and the PIN (spaces allowed).
        let (_, davNoPin) = try await send("/dav/", method: "PROPFIND", headers: ["Depth": "0"])
        XCTAssertEqual(davNoPin.statusCode, 401)
        XCTAssertEqual(davNoPin.value(forHTTPHeaderField: "WWW-Authenticate"),
                       "Basic realm=\"NewExplorer iPhone (USB)\", charset=\"UTF-8\"")
        let spaced = String(pin.prefix(3)) + " " + String(pin.suffix(3))
        let (listing, davOK) = try await send("/dav/pane_a/", method: "PROPFIND", headers: ["Depth": "1", "Authorization": basic(spaced)])
        XCTAssertEqual(davOK.statusCode, 207)
        XCTAssertEqual(try WebDAVXMLParser.parse(data: listing, requestedPath: "/", basePath: "/dav/pane_a").map(\.name), ["note.txt"])
        let (_, bearer) = try await send("/_nx_usb/roots", headers: ["Authorization": "Bearer \(pin)"])
        XCTAssertEqual(bearer.statusCode, 200)

        // 3. Through NewExplorer Companion (/iphone/dav/) the links start with /iphone; other prefixes are ignored.
        let (viaCompanion, _) = try await send("/dav/pane_a/", method: "PROPFIND",
                                               headers: ["Depth": "1", "X-NX-Pin": pin, "X-NX-DAV-Base": "/iphone"])
        let viaText = String(decoding: viaCompanion, as: UTF8.self)
        XCTAssertTrue(viaText.contains("<D:href>/iphone/dav/pane_a/note.txt</D:href>"), viaText)
        XCTAssertEqual(try WebDAVXMLParser.parse(data: viaCompanion, requestedPath: "/", basePath: "/iphone/dav/pane_a").map(\.name),
                       ["note.txt"])
        let (other, _) = try await send("/dav/pane_a/", method: "PROPFIND",
                                        headers: ["Depth": "1", "X-NX-Pin": pin, "X-NX-DAV-Base": "/evil"])
        let otherText = String(decoding: other, as: UTF8.self)
        XCTAssertTrue(otherText.contains("<D:href>/dav/pane_a/note.txt</D:href>"), otherText)
        XCTAssertFalse(otherText.contains("/evil"))

        // 4. The same wrong PIN sent again and again counts once: the PIN stays.
        let wrong = pin == "000000" ? "111111" : "000000"
        for _ in 0..<15 {
            let (_, rejected) = try await send("/_nx_usb/roots", headers: ["X-NX-Pin": wrong])
            XCTAssertEqual(rejected.statusCode, 401)
        }
        XCTAssertEqual(bridge.pairingPin, pin)
        let (_, stillOK) = try await send("/_nx_usb/roots", headers: ["X-NX-Pin": pin])
        XCTAssertEqual(stillOK.statusCode, 200)

        // 5. Nine different wrong PINs keep it; the tenth makes a new PIN, which the USB screen shows with a notice.
        var guesses: [String] = []
        var seed = 0
        while guesses.count < 9 {
            let guess = String(format: "%06d", (123_457 + seed * 7_919) % 1_000_000)
            seed += 1
            if guess != pin && guess != wrong && !guesses.contains(guess) { guesses.append(guess) }
        }
        for guess in guesses.prefix(8) {
            let (_, rejected) = try await send("/_nx_usb/roots", headers: ["X-NX-Pin": guess])
            XCTAssertEqual(rejected.statusCode, 401)
        }
        XCTAssertEqual(bridge.pairingPin, pin, "nine different wrong PINs keep the PIN")
        let (_, tenth) = try await send("/_nx_usb/roots", headers: ["Authorization": basic(guesses[8])])
        XCTAssertEqual(tenth.statusCode, 401)
        let deadline = Date().addingTimeInterval(5)
        while bridge.pairingPin == pin, Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
        let fresh = bridge.pairingPin
        XCTAssertNotEqual(fresh, pin)
        XCTAssertEqual(fresh.count, 6)
        XCTAssertTrue(bridge.pinRotatedAfterWrongTries)
        let (_, oldPin) = try await send("/_nx_usb/roots", headers: ["X-NX-Pin": pin])
        XCTAssertEqual(oldPin.statusCode, 401)
        let (_, newPin) = try await send("/_nx_usb/roots", headers: ["X-NX-Pin": fresh])
        XCTAssertEqual(newPin.statusCode, 200)

        // 6. Making a new PIN by hand clears the notice.
        bridge.regeneratePin()
        XCTAssertFalse(bridge.pinRotatedAfterWrongTries)
    }

    // MARK: - 2. Copies keep running outside the app

    private final class FakeContinuedTask: ContinuedTransferTask {
        var reports: [(completed: Int64, total: Int64)] = []
        var titles: [(title: String, subtitle: String)] = []
        var finished: [Bool] = []
        func report(completed: Int64, total: Int64) { reports.append((completed, total)) }
        func retitle(_ title: String, subtitle: String) { titles.append((title, subtitle)) }
        func finish(success: Bool) { finished.append(success) }
    }

    private final class FakeScheduler: ContinuedTaskScheduler {
        var accept = true
        var submitted: [String] = []
        var cancelled: [String] = []
        var launchers: [String: @MainActor (ContinuedTransferTask) -> Void] = [:]
        var expirers: [String: @MainActor () -> Void] = [:]

        func submit(id: String, title: String, subtitle: String,
                    launched: @escaping @MainActor (ContinuedTransferTask) -> Void,
                    expired: @escaping @MainActor () -> Void) -> Bool {
            submitted.append(id)
            launchers[id] = launched
            expirers[id] = expired
            return accept
        }

        func cancel(id: String) { cancelled.append(id) }
    }

    @MainActor func testBackgroundTransferHoldsOneSystemTaskAndStopActsLikeCancel() throws {
        XCTAssertEqual(BackgroundTransfer.identifierPrefix(bundleID: "com.example.app", permitted: ["com.example.app.transfer.*"]),
                       "com.example.app.transfer")
        XCTAssertNil(BackgroundTransfer.identifierPrefix(bundleID: "com.example.other", permitted: ["com.example.app.transfer.*"]))
        XCTAssertNil(BackgroundTransfer.identifierPrefix(bundleID: "com.example.app", permitted: nil))
        // The app permits its own transfer tasks: Info.plist with the bundle ID filled in.
        XCTAssertEqual(BackgroundTransfer.appIdentifierPrefix, (Bundle.main.bundleIdentifier ?? "") + ".transfer")

        let scheduler = FakeScheduler()
        let background = BackgroundTransfer(scheduler: scheduler, identifierPrefix: "com.example.app.transfer", useGracePeriod: false)
        var stops = 0

        // 1. A transfer asks the system once; one queued behind it keeps the same task.
        background.begin(title: "Copying…") { stops += 1 }
        let first = try XCTUnwrap(scheduler.submitted.first)
        XCTAssertTrue(first.hasPrefix("com.example.app.transfer."))
        XCTAssertTrue(background.isHoldingTask)
        let task = FakeContinuedTask()
        scheduler.launchers[first]?(task)
        XCTAssertEqual(task.titles.last?.title, "Copying…")
        background.update(title: "Copying 1 of 2 · a.jpg", subtitle: "1 MB of 4 MB", fraction: 0.25)
        XCTAssertEqual(task.reports.last?.completed, 250)
        XCTAssertEqual(task.reports.last?.total, 1000)
        background.begin(title: "Moving…") { stops += 10 }
        XCTAssertEqual(scheduler.submitted.count, 1)
        XCTAssertEqual(task.titles.last?.title, "Moving…")
        background.update(title: "Moving…", subtitle: "", fraction: nil)
        XCTAssertEqual(task.reports.last?.total, -1, "unknown size shows as indeterminate")

        // 2. Done: the system task ends full and successful.
        background.end(success: true)
        XCTAssertEqual(task.finished, [true])
        XCTAssertEqual(task.reports.last?.completed, 1000)
        XCTAssertFalse(background.isHoldingTask)
        XCTAssertEqual(stops, 0)

        // 3. Stop in the system's progress view cancels the transfer once, like the Cancel button.
        background.begin(title: "Copying…") { stops += 1 }
        let second = try XCTUnwrap(scheduler.submitted.last)
        XCTAssertNotEqual(second, first)
        let stopped = FakeContinuedTask()
        scheduler.launchers[second]?(stopped)
        scheduler.expirers[second]?()
        XCTAssertEqual(stops, 1)
        XCTAssertEqual(stopped.finished, [false])
        background.end(success: false)
        XCTAssertEqual(stopped.finished, [false], "the task is completed only once")
        XCTAssertEqual(stops, 1)

        // 4. A transfer that ends before the system starts the task withdraws the request; a late start ends at once.
        background.begin(title: "Copying…") { stops += 1 }
        let third = try XCTUnwrap(scheduler.submitted.last)
        background.end(success: true)
        XCTAssertEqual(scheduler.cancelled, [third])
        let late = FakeContinuedTask()
        scheduler.launchers[third]?(late)
        XCTAssertEqual(late.finished, [true])

        // 5. Without a permitted identifier nothing is asked for; the copy runs as before.
        let unpermitted = BackgroundTransfer(scheduler: scheduler, identifierPrefix: nil, useGracePeriod: false)
        let asked = scheduler.submitted.count
        unpermitted.begin(title: "Copying…") {}
        XCTAssertFalse(unpermitted.isHoldingTask)
        unpermitted.end(success: true)
        XCTAssertEqual(scheduler.submitted.count, asked)

        // 6. A request the system refuses leaves nothing behind.
        scheduler.accept = false
        background.begin(title: "Copying…") {}
        XCTAssertFalse(background.isHoldingTask)
        background.end(success: true)
        XCTAssertEqual(stops, 1)
    }

    func testContinuedProcessingRequestIsMadeByNameOnIOS26() throws {
        let prefix = try XCTUnwrap(BackgroundTransfer.appIdentifierPrefix)
        let request = BackgroundTransfer.makeRequest(identifier: prefix + ".build41test", title: "Copying", subtitle: "Starting…")
        if #available(iOS 26, *) {
            let made = try XCTUnwrap(request)
            XCTAssertEqual(made.identifier, prefix + ".build41test")
            XCTAssertEqual(NSStringFromClass(type(of: made)), "BGContinuedProcessingTaskRequest")
        } else {
            XCTAssertNil(request)
        }
    }

    // MARK: - 3. Thumbnails in Companion folders

    func testRemoteThumbnailGateAsksAPCForAtMostThreeAtATime() async {
        let counter = PeakCounter()
        await withTaskGroup(of: RemoteThumbnailResult.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    await RemoteThumbnailGate.shared.run {
                        await counter.enter()
                        try? await Task.sleep(nanoseconds: 60_000_000)
                        await counter.leave()
                        return .missing
                    }
                }
            }
            for await _ in group {}
        }
        let peak = await counter.peak
        XCTAssertLessThanOrEqual(peak, 3)
        XCTAssertGreaterThanOrEqual(peak, 2)
    }

    // MARK: - 4. Bambu 3MF pictures, sliced plates and G-code of any size

    @MainActor func testSlicedThreeMFPlatesPictureAndBambuSummary() throws {
        let base = try Files.workspace()
        defer { try? Files.fm.removeItem(at: base) }
        let metadata = base.appendingPathComponent("Metadata")
        try Files.fm.createDirectory(at: metadata, withIntermediateDirectories: true)
        try Data(Self.bambuGCode(layers: 3, label: "plate one").utf8).write(to: metadata.appendingPathComponent("plate_1.gcode"))
        try Data(Self.bambuGCode(layers: 5, label: "plate two").utf8).write(to: metadata.appendingPathComponent("plate_2.gcode"))
        try Data("0123456789abcdef".utf8).write(to: metadata.appendingPathComponent("plate_1.gcode.md5"))
        try Self.png(side: 300, color: .systemRed).write(to: metadata.appendingPathComponent("plate_1.png"))
        try Self.png(side: 64, color: .systemGreen).write(to: metadata.appendingPathComponent("pick_1.png"))
        let zip = try Files.zip([metadata], named: "Benchy", in: base)
        let url = base.appendingPathComponent("Benchy.gcode.3mf")
        try Files.fm.moveItem(at: zip, to: url)

        XCTAssertTrue(SlicedThreeMF.isSlicedName("Benchy.GCODE.3mf"))
        XCTAssertFalse(SlicedThreeMF.isSlicedName("Benchy.3mf"))
        XCTAssertEqual(SlicedThreeMF.plates(url), [1, 2])

        let opened = try XCTUnwrap(try SlicedThreeMF.open(url))
        XCTAssertEqual(opened.plates, [1, 2])
        let summary = opened.first.model.summary
        XCTAssertEqual(summary.slicer, "Bambu Studio")
        XCTAssertEqual(summary.estimatedTime, "1h 8m 15s")
        XCTAssertEqual(summary.layerCount, 3)
        XCTAssertEqual(summary.filamentGrams ?? 0, 13.48, accuracy: 0.001)
        XCTAssertEqual(summary.filamentMeters ?? 0, 4.52152, accuracy: 0.0001)
        XCTAssertEqual(summary.nozzleTemp, 220)
        XCTAssertEqual(summary.bedTemp, 65)
        XCTAssertEqual(opened.first.model.layers.count, 3)
        XCTAssertFalse(opened.first.partialCode)
        XCTAssertTrue(opened.first.document.text.contains("plate one"))
        let second = try SlicedThreeMF.loadPlate(url, plate: 2)
        XCTAssertEqual(second.model.layers.count, 5)
        XCTAssertTrue(second.document.text.contains("plate two"))
        XCTAssertThrowsError(try SlicedThreeMF.loadPlate(url, plate: 3))

        // The slicer's picture of plate 1 is the thumbnail; Bambu's object-pick image never is.
        XCTAssertEqual(SlicedThreeMF.pictureRank("Metadata/plate_1.png"), 0)
        XCTAssertEqual(SlicedThreeMF.pictureRank("/Metadata/thumbnail.png"), 1)
        XCTAssertEqual(SlicedThreeMF.pictureRank("Metadata/plate_3.png"), 5)
        XCTAssertNil(SlicedThreeMF.pictureRank("Metadata/pick_1.png"))
        XCTAssertNil(SlicedThreeMF.pictureRank("Metadata/top_1.png"))
        let picture = try XCTUnwrap(SlicedThreeMF.embeddedPicture(url, maxPixels: 96))
        XCTAssertEqual(max(picture.size.width, picture.size.height) * picture.scale, 96, accuracy: 1)

        // The viewer for a sliced file opens with the plate menu.
        let extras = GCodeViewExtras(partialCode: false, plates: opened.plates, plate: 1, loadPlate: { plate in
            try SlicedThreeMF.loadPlate(url, plate: plate)
        })
        let viewer = GCodePreviewController(document: opened.first.document, model: opened.first.model, extras: extras)
        viewer.loadViewIfNeeded()
        let plateButton = try XCTUnwrap(viewer.view.findSubview(identifier: "gcode-plate") as? UIButton)
        XCTAssertFalse(plateButton.isHidden)
        XCTAssertEqual(plateButton.menu?.children.count, 2)

        // An unsliced project keeps opening in the 3D view: no plates, no G-code.
        XCTAssertNil(try SlicedThreeMF.open(Self.makeZipWithout(gcodeIn: base)))
    }

    @MainActor private static func makeZipWithout(gcodeIn base: URL) throws -> URL {
        let folder = base.appendingPathComponent("Project")
        let inner = folder.appendingPathComponent("Metadata")
        try Files.fm.createDirectory(at: inner, withIntermediateDirectories: true)
        try png(side: 32, color: .systemBlue).write(to: inner.appendingPathComponent("plate_1.png"))
        let zip = try Files.zip([inner], named: "Project", in: folder)
        let url = folder.appendingPathComponent("Project.3mf")
        try Files.fm.moveItem(at: zip, to: url)
        return url
    }

    func testGCodeStreamCutsOnlyAtLineEndsAndMatchesTheWholeTextParse() throws {
        let text = Self.bambuGCode(layers: 40, label: "pieces")
        let whole = GCodeDocument.parse(text)
        var stream = GCodeStream()
        let bytes = Data(text.utf8)
        var offset = 0
        // Seven-byte pieces split CRLF pairs and numbers across pieces.
        while offset < bytes.count {
            let end = min(offset + 7, bytes.count)
            stream.feed(bytes.subdata(in: offset..<end))
            offset = end
        }
        let streamed = try stream.finish()
        XCTAssertEqual(streamed.model.summary, whole.summary)
        XCTAssertEqual(streamed.model.layers.map(\.segments.count), whole.layers.map(\.segments.count))
        XCTAssertEqual(streamed.model.layers.count, 40)
        XCTAssertFalse(streamed.partialCode)
    }

    @MainActor func testGCodeOverTenMegabytesOpensWithWholePreviewAndPartialCode() throws {
        let base = try Files.workspace()
        defer { try? Files.fm.removeItem(at: base) }
        var text = "; generated by PrusaSlicer 2.8.0\n; estimated printing time (normal mode) = 9h 1m 2s\nG21\nG90\nM82\n"
        text.reserveCapacity(11_500_000)
        var e = 0.0
        var layer = 0
        while text.utf8.count <= PlainTextFile.maxBytes + 200_000 {
            layer += 1
            text += ";LAYER_CHANGE\nG0 X0 Y0 Z\(String(format: "%.2f", Double(layer) * 0.2))\n"
            for step in 0..<30 {
                e += 0.05
                text += "G1 X\(step % 2 == 0 ? 50 : 0).0 Y\(step).5 E\(String(format: "%.4f", e))\n"
            }
        }
        let url = base.appendingPathComponent("big.gcode")
        try Data(text.utf8).write(to: url)

        let loaded = try GCodeFileLoader.load(url)
        XCTAssertTrue(loaded.partialCode)
        XCTAssertEqual(loaded.model.layers.count, layer)
        XCTAssertFalse(loaded.model.summary.truncated)
        XCTAssertLessThanOrEqual(loaded.document.text.utf8.count, GCodeStream.partialCodeBytes)
        XCTAssertTrue(loaded.document.text.hasPrefix("; generated by PrusaSlicer 2.8.0"))
        XCTAssertEqual(loaded.model.summary, GCodeDocument.parse(text).summary)

        let viewer = GCodePreviewController(document: loaded.document, model: loaded.model,
                                            extras: GCodeViewExtras(partialCode: loaded.partialCode))
        viewer.loadViewIfNeeded()
        let summary = try XCTUnwrap(viewer.view.findSubview(identifier: "gcode-summary") as? UILabel)
        XCTAssertTrue(summary.text?.contains("Code shows the first 2 MB") == true)
        XCTAssertTrue(try XCTUnwrap(viewer.view.findSubview(identifier: "gcode-plate")).isHidden)
    }

    // MARK: - 5. The phone updates an older PC Companion

    func testBundledCompanionIsCheckedLikeThePCChecksIt() throws {
        let exe = Self.fakeCompanionExe(version: "1.0.41")
        XCTAssertTrue(CompanionBundle.isWindowsExe(exe))
        XCTAssertEqual(CompanionBundle.version(inExe: exe), "1.0.41")
        var arm = exe
        arm[0x84] = 0x64
        arm[0x85] = 0xAA
        XCTAssertFalse(CompanionBundle.isWindowsExe(arm))
        XCTAssertFalse(CompanionBundle.isWindowsExe(Data("MZ".utf8)))
        XCTAssertNil(CompanionBundle.version(inExe: Data("<key>ProgName</key><string>NewExplorerCompanion</string> NewExplorerCompanion/{ver}".utf8)))
        XCTAssertTrue(CompanionBundle.isNewer("1.0.41", than: "1.0.40"))
        XCTAssertTrue(CompanionBundle.isNewer("1.0.100", than: "1.0.99"))
        XCTAssertFalse(CompanionBundle.isNewer("1.0.41", than: "1.0.41"))
        XCTAssertFalse(CompanionBundle.isNewer("1.0.40", than: "1.0.41"))
        XCTAssertFalse(CompanionBundle.isNewer("1.1", than: "1.0.41"))
        XCTAssertFalse(CompanionBundle.isNewer("1.0.x", than: "1.0.1"))
        // Simulator builds carry no Windows Companion; the IPA built by CI does (checked when it's packaged).
        if let bundled = CompanionBundle.bundled {
            XCTAssertTrue(CompanionBundle.isWindowsExe(try Data(contentsOf: bundled.url)))
        }
    }

    @MainActor func testLiveCompanionTakesOnlyNewerWindowsProgramsAndHasNoThumbnailsOffWindows() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["NX_WEBDAV_PORT"].flatMap(Int.init),
              let token = env["NX_WEBDAV_TOKEN"], !token.isEmpty else {
            throw XCTSkip("Requires the loopback newexplorer-companion fixture (NX_WEBDAV_PORT / NX_WEBDAV_TOKEN)")
        }
        let savedMode = WebDAVSettings.shared.mode
        defer { WebDAVSettings.shared.mode = savedMode }
        WebDAVSettings.shared.mode = .auto
        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(port)", auth: .token(token))
        defer { session.disconnect() }

        // The CI Companion (macOS) can be updated, into a test file; Windows thumbnails exist only on Windows.
        XCTAssertTrue(session.capabilities.supportsSelfUpdate)
        XCTAssertFalse(session.capabilities.supportsThumbnails)
        let thumbnail = try await session.thumbnail(atPath: "/", pixels: 96)
        XCTAssertNil(thumbnail)

        // An older version is refused.
        do {
            _ = try await session.installCompanionUpdate(Self.fakeCompanionExe(version: "0.0.1"), version: "0.0.1")
            XCTFail("An older Companion must be refused")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("only installs newer versions"), error.localizedDescription)
        }
        // A file that isn't a Windows program is refused.
        do {
            _ = try await session.installCompanionUpdate(Data("not a program".utf8), version: "9.9.98")
            XCTFail("A file that isn't a Windows program must be refused")
        } catch {
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
        // A newer Windows program with its version inside is taken; the test target doesn't restart anything.
        let exe = Self.fakeCompanionExe(version: "9.9.99")
        let restarting = try await session.installCompanionUpdate(exe, version: "9.9.99")
        XCTAssertFalse(restarting)
        if let target = env["NX_COMPANION_UPDATE_TARGET"], FileManager.default.isReadableFile(atPath: target) {
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: target)), exe)
        }
    }
}

private extension UIView {
    func findSubview(identifier: String) -> UIView? {
        if accessibilityIdentifier == identifier { return self }
        for child in subviews {
            if let found = child.findSubview(identifier: identifier) { return found }
        }
        return nil
    }
}
