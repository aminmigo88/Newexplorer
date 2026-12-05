import XCTest
@testable import Newexplorer

final class SMBTransferTests: XCTestCase {
    private final class MockSMBBackend: SMBBackend, @unchecked Sendable {
        private let lock = NSLock()
        private var files: [String: Data] = [:]
        private var dirs: Set<String> = ["/"]
        private var engine: SMBEngine
        var reportedDownloadSizeOverride: Int64?
        var cancelDuringUploadAfterFirstChunk = false
        var cancelHook: (() -> Void)?
        var observedReadCaps: [Int?] = []

        init(engine: SMBEngine = .pipelined) {
            self.engine = engine
        }

        var activeEngine: SMBEngine {
            lock.lock()
            defer { lock.unlock() }
            return engine
        }

        func setEngine(_ next: SMBEngine) {
            lock.lock()
            engine = next
            lock.unlock()
        }

        private func norm(_ path: String) -> String {
            let trimmed = path.split(separator: "/").map(String.init).joined(separator: "/")
            return "/" + trimmed
        }

        func storedBytes(at path: String) -> Data? {
            lock.lock()
            defer { lock.unlock() }
            return files[norm(path)]
        }

        func storedPaths() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            return files.keys.sorted()
        }

        func hasDirectory(at path: String) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return dirs.contains(norm(path))
        }

        func connect(share: String) async throws {}
        func disconnect() async throws {}
        func listShares() async throws -> [String] { ["Share"] }

        func contentsOfDirectory(atPath path: String) async throws -> [SMBRemoteEntry] {
            let base = norm(path)
            let prefix = base == "/" ? "/" : base + "/"
            lock.lock()
            defer { lock.unlock() }
            var entries: [SMBRemoteEntry] = []
            for dir in dirs where dir != base && dir.hasPrefix(prefix) {
                let rest = String(dir.dropFirst(prefix.count))
                if !rest.contains("/") {
                    entries.append(SMBRemoteEntry(name: rest, isDirectory: true, size: nil, modified: nil))
                }
            }
            for (filePath, data) in files where filePath.hasPrefix(prefix) {
                let rest = String(filePath.dropFirst(prefix.count))
                if !rest.contains("/") {
                    entries.append(SMBRemoteEntry(name: rest, isDirectory: false, size: Int64(data.count), modified: nil))
                }
            }
            return entries
        }

        func fileSize(atPath path: String) async throws -> Int64? {
            lock.lock()
            defer { lock.unlock() }
            return files[norm(path)].map { Int64($0.count) }
        }

        func createDirectory(atPath path: String) async throws {
            lock.lock()
            defer { lock.unlock() }
            dirs.insert(norm(path))
        }

        func moveItem(atPath source: String, toPath destination: String) async throws {
            let src = norm(source), dst = norm(destination)
            lock.lock()
            defer { lock.unlock() }
            guard let data = files.removeValue(forKey: src) else {
                throw ExplorerError("Missing remote item \(src)")
            }
            files[dst] = data
        }

        func removeItem(atPath path: String) async throws {
            let key = norm(path)
            lock.lock()
            defer { lock.unlock() }
            if files.removeValue(forKey: key) != nil { return }
            if dirs.remove(key) != nil { return }
            throw ExplorerError("Missing remote item \(key)")
        }

        func downloadItem(atPath path: String, to localURL: URL,
                          maximumReadSize: Int?,
                          trace: (@Sendable (String) -> Void)?,
                          progress: @Sendable @escaping (_ bytes: Int64, _ total: Int64) -> Bool) async throws {
            let key = norm(path)
            let data: Data
            let override: Int64?
            let currentEngine: SMBEngine
            lock.lock()
            observedReadCaps.append(maximumReadSize)
            currentEngine = engine
            guard let existing = files[key] else {
                lock.unlock()
                throw ExplorerError("Remote file not found: \(key)")
            }
            data = existing
            override = reportedDownloadSizeOverride
            lock.unlock()

            let payload = override.map { Data(repeating: 0xAA, count: max(Int($0), 0)) } ?? data
            let half = payload.count / 2
            if half > 0, !progress(Int64(half), Int64(payload.count)) {
                return
            }
            try payload.write(to: localURL, options: .atomic)
            _ = progress(Int64(payload.count), Int64(payload.count))
            trace?("Mock download · \(currentEngine.title) · cap \(maximumReadSize.map(String.init) ?? "none")")
        }

        func uploadItem(at localURL: URL, toPath path: String,
                        trace: (@Sendable (String) -> Void)?,
                        progress: @Sendable @escaping (_ bytes: Int64) -> Bool) async throws {
            let data = try Data(contentsOf: localURL)
            let key = norm(path)
            lock.lock()
            let currentEngine = engine
            files[key] = Data(data.prefix(min(data.count, 4096)))
            let shouldCancel = cancelDuringUploadAfterFirstChunk
            let hook = cancelHook
            lock.unlock()

            if shouldCancel {
                hook?()
                if !progress(Int64(min(data.count, 4096))) {
                    return
                }
            }
            let half = data.count / 2
            if half > 0, !progress(Int64(half)) {
                return
            }
            lock.lock()
            files[key] = data
            lock.unlock()
            _ = progress(Int64(data.count))
            trace?("Mock upload · \(currentEngine.title)")
        }
    }

    @MainActor
    func testSMBEngineSettingsPersistAndDefaultToPipelined() {
        let suite = "com.example.newexplorer.smbtests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(SMBSettings.currentEngine(defaults: defaults), .pipelined)

        let settings = SMBSettings(defaults: defaults)
        XCTAssertEqual(settings.engine, .pipelined)

        settings.engine = .legacy
        XCTAssertEqual(SMBSettings.currentEngine(defaults: defaults), .legacy)
        XCTAssertEqual(SMBSettings(defaults: defaults).engine, .legacy)

        settings.engine = .pipelined
        XCTAssertEqual(SMBSettings.currentEngine(defaults: defaults), .pipelined)

        defaults.set("unknown-engine", forKey: SMBSettings.engineKey)
        XCTAssertEqual(SMBSettings.currentEngine(defaults: defaults), .pipelined)
    }

    func testTransferAndShareRecoveryWorkThroughMockSMBBackend() async throws {
        let workspace = try Files.workspace()
        defer { try? Files.fm.removeItem(at: workspace) }

        let localDir = workspace.appendingPathComponent("Local", isDirectory: true)
        let downloadDir = workspace.appendingPathComponent("Downloaded", isDirectory: true)
        try Files.fm.createDirectory(at: localDir, withIntermediateDirectories: true)
        try Files.fm.createDirectory(at: downloadDir, withIntermediateDirectories: true)

        let payload = Data((0..<128_000).map { UInt8(($0 * 29 + 7) & 0xff) })
        let localFile = localDir.appendingPathComponent("clip.bin")
        try payload.write(to: localFile)

        let mock = MockSMBBackend(engine: .pipelined)
        let share = try Share(host: "mock-pc-\(UUID().uuidString)", share: "Media", user: "amine", password: "secret", backend: mock)
        let localEntry = Entry(id: "clip.bin", name: "clip.bin", isFolder: false, bytes: Int64(payload.count), date: nil)

        // 1. Upload through Share.backend and verify remote contents + progress meter.
        let uploadMeter = TransferMeter()
        let uploaded = try await Transfer.run(
            localEntry,
            from: .local(localDir),
            to: .share(share, "/"),
            move: false,
            hooks: TransferHooks(meter: uploadMeter)
        )
        XCTAssertTrue(uploaded)
        XCTAssertEqual(mock.storedBytes(at: "/clip.bin"), payload)
        XCTAssertEqual(uploadMeter.bytes, Int64(payload.count))

        // 2. Download back through Share.backend and verify byte-exact match.
        let remoteEntries = try await share.entries("/")
        let remoteClip = try XCTUnwrap(remoteEntries.first { $0.name == "clip.bin" })
        let downloadMeter = TransferMeter()
        let downloaded = try await Transfer.run(
            remoteClip,
            from: .share(share, "/"),
            to: .local(downloadDir),
            move: false,
            hooks: TransferHooks(meter: downloadMeter)
        )
        XCTAssertTrue(downloaded)
        XCTAssertEqual(try Data(contentsOf: downloadDir.appendingPathComponent("clip.bin")), payload)
        XCTAssertEqual(downloadMeter.bytes, Int64(payload.count))

        // 3. Size-mismatch guard catches a remote file that changed size mid-download.
        mock.reportedDownloadSizeOverride = Int64(payload.count - 123)
        let mismatchDir = workspace.appendingPathComponent("Mismatch", isDirectory: true)
        try Files.fm.createDirectory(at: mismatchDir, withIntermediateDirectories: true)
        do {
            try await Transfer.run(
                remoteClip,
                from: .share(share, "/"),
                to: .local(mismatchDir),
                move: false,
                hooks: TransferHooks()
            )
            XCTFail("Expected size mismatch error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("changed size"))
            XCTAssertFalse(Files.fm.fileExists(atPath: mismatchDir.appendingPathComponent("clip.bin").path))
        }
        mock.reportedDownloadSizeOverride = nil

        // 4. Mid-upload cancel preserves existing remote file and cleans up .NX- staging via ShareRecovery.
        let replacement = Data(repeating: 0xEE, count: 64_000)
        try replacement.write(to: localFile)
        let replaceEntry = Entry(id: "clip.bin", name: "clip.bin", isFolder: false, bytes: Int64(replacement.count), date: nil)
        let cancelMeter = TransferMeter()
        mock.cancelDuringUploadAfterFirstChunk = true
        mock.cancelHook = { cancelMeter.cancel() }
        do {
            try await Transfer.run(
                replaceEntry,
                from: .local(localDir),
                to: .share(share, "/"),
                move: false,
                hooks: TransferHooks(meter: cancelMeter, resolve: { _ in .replace })
            )
            XCTFail("Expected CancellationError when cancelled mid-upload")
        } catch is CancellationError {
            // Expected
        }
        XCTAssertEqual(mock.storedBytes(at: "/clip.bin"), payload, "Existing remote file must remain intact on cancel")
        XCTAssertFalse(mock.storedPaths().contains { $0.contains(".NX-") }, "Staged .NX- upload must be cleaned up by ShareRecovery")

        // 5. FileActions createFolder and delete route cleanly through Share.backend.
        try await FileActions.perform(.createFolder("Projects"), at: .share(share, "/"))
        XCTAssertTrue(mock.hasDirectory(at: "/Projects"))
        try await FileActions.perform(.delete([remoteClip]), at: .share(share, "/"))
        XCTAssertNil(mock.storedBytes(at: "/clip.bin"))
    }

    func testBenchmarkAndReportAverageSpeedThroughMockSMBBackend() async throws {
        let mock = MockSMBBackend(engine: .pipelined)
        let share = try Share(host: "bench-pc-\(UUID().uuidString)", share: "Media", user: "amine", password: "secret", backend: mock)

        let result = try await Transfer.benchmark(
            server: share,
            path: "/",
            bytes: 256 * 1024,
            meter: TransferMeter(),
            compareReadSizes: true
        ) { _ in }

        XCTAssertEqual(result.engine, .pipelined)
        XCTAssertEqual(result.reads.count, 4)
        XCTAssertTrue(result.diagnostics.contains("Pipelined (Fast)"))
        XCTAssertEqual(mock.storedPaths(), [], "Benchmark must remove its temporary staged file")
        XCTAssertEqual(mock.observedReadCaps.filter { $0 == 512 * 1024 }.count, 2)
        XCTAssertEqual(mock.observedReadCaps.filter { $0 == nil }.count, 2)

        // Completion report average throughput guard.
        var quick = TransferCenter.Report()
        quick.bytes = 10 * 1024 * 1024
        quick.elapsed = 0.10
        XCTAssertNil(quick.averageBytesPerSecond)

        var steady = TransferCenter.Report()
        steady.bytes = 50 * 1024 * 1024
        steady.elapsed = 2.0
        XCTAssertEqual(steady.averageBytesPerSecond ?? 0, Double(25 * 1024 * 1024), accuracy: 1024)
    }
}
