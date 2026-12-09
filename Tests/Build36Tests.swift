import XCTest
@testable import Newexplorer

final class Build36Tests: XCTestCase {
    private final class EngineHolder: @unchecked Sendable {
        private let lock = NSLock()
        private var current: SMBEngine
        init(_ initial: SMBEngine) { current = initial }
        var value: SMBEngine {
            get { lock.withLock { current } }
            set { lock.withLock { current = newValue } }
        }
    }

    private final class RecordingSMBBackend: SMBBackend, @unchecked Sendable {
        let label: String
        private let engine: SMBEngine
        private let lock = NSLock()
        private var files: [String: Data] = [:]
        private var dirs: Set<String> = ["/"]
        private(set) var connectedShares: [String] = []
        private(set) var disconnectCount = 0
        private(set) var listSharesCount = 0
        private(set) var operations: [String] = []
        private(set) var observedReadCaps: [Int?] = []

        init(label: String, engine: SMBEngine) {
            self.label = label
            self.engine = engine
        }

        var activeEngine: SMBEngine { engine }

        private func norm(_ path: String) -> String {
            let trimmed = path.split(separator: "/").map(String.init).joined(separator: "/")
            return "/" + trimmed
        }

        private func record(_ op: String) {
            lock.withLock { operations.append(op) }
        }

        func storedPaths() -> [String] {
            lock.withLock { files.keys.sorted() }
        }

        func connect(share: String) async throws {
            lock.withLock {
                connectedShares.append(share)
                operations.append("connect:\(share)")
            }
        }

        func disconnect() async throws {
            lock.withLock {
                disconnectCount += 1
                operations.append("disconnect")
            }
        }

        func listShares() async throws -> [String] {
            lock.withLock {
                listSharesCount += 1
                operations.append("listShares")
            }
            return ["\(label)-Share"]
        }

        func contentsOfDirectory(atPath path: String) async throws -> [SMBRemoteEntry] {
            record("list:\(norm(path))")
            let base = norm(path)
            let prefix = base == "/" ? "/" : base + "/"
            return lock.withLock {
                var out: [SMBRemoteEntry] = []
                for dir in dirs where dir != base && dir.hasPrefix(prefix) {
                    let rest = String(dir.dropFirst(prefix.count))
                    if !rest.contains("/") {
                        out.append(SMBRemoteEntry(name: rest, isDirectory: true, size: nil, modified: nil))
                    }
                }
                for (filePath, data) in files where filePath.hasPrefix(prefix) {
                    let rest = String(filePath.dropFirst(prefix.count))
                    if !rest.contains("/") {
                        out.append(SMBRemoteEntry(name: rest, isDirectory: false, size: Int64(data.count), modified: nil))
                    }
                }
                return out
            }
        }

        func fileSize(atPath path: String) async throws -> Int64? {
            record("size:\(norm(path))")
            return lock.withLock { files[norm(path)].map { Int64($0.count) } }
        }

        func createDirectory(atPath path: String) async throws {
            let key = norm(path)
            lock.withLock {
                dirs.insert(key)
                operations.append("mkdir:\(key)")
            }
        }

        func moveItem(atPath source: String, toPath destination: String) async throws {
            let src = norm(source), dst = norm(destination)
            try lock.withLock {
                operations.append("move:\(src)->\(dst)")
                guard let data = files.removeValue(forKey: src) else {
                    throw ExplorerError("Missing \(src)")
                }
                files[dst] = data
            }
        }

        func removeItem(atPath path: String) async throws {
            let key = norm(path)
            try lock.withLock {
                operations.append("remove:\(key)")
                if files.removeValue(forKey: key) != nil { return }
                if dirs.remove(key) != nil { return }
                throw ExplorerError("Missing \(key)")
            }
        }

        func downloadItem(atPath path: String, to localURL: URL,
                          maximumReadSize: Int?,
                          trace: (@Sendable (String) -> Void)?,
                          progress: @Sendable @escaping (_ bytes: Int64, _ total: Int64) -> Bool) async throws {
            let key = norm(path)
            let data: Data = try lock.withLock {
                observedReadCaps.append(maximumReadSize)
                operations.append("download:\(key)")
                guard let existing = files[key] else { throw ExplorerError("Missing \(key)") }
                return existing
            }
            try data.write(to: localURL, options: .atomic)
            _ = progress(Int64(data.count), Int64(data.count))
            trace?("engine=\(label) read cap=\(maximumReadSize.map(String.init) ?? "negotiated")")
        }

        func uploadItem(at localURL: URL, toPath path: String,
                        trace: (@Sendable (String) -> Void)?,
                        progress: @Sendable @escaping (_ bytes: Int64) -> Bool) async throws {
            let data = try Data(contentsOf: localURL)
            let key = norm(path)
            lock.withLock {
                files[key] = data
                operations.append("upload:\(key)")
            }
            _ = progress(Int64(data.count))
            trace?("engine=\(label) write bytes=\(data.count)")
        }

        func openTransferSession() async throws -> (backend: any SMBBackend, owned: Bool) {
            record("openTransferSession")
            return (self, false)
        }
    }

    @MainActor
    func testSMBEngineRustMetadataAndPersistence() {
        XCTAssertEqual(SMBEngine.allCases, [.pipelined, .rust, .legacy])
        XCTAssertEqual(SMBEngine.rust.title, "Rust (smb2)")
        XCTAssertEqual(SMBEngine.rust.shortTitle, "Rust")
        XCTAssertTrue(SMBEngine.rust.detail.contains("vdavid/smb2"))

        let suite = "com.example.newexplorer.build36.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(SMBSettings.currentEngine(defaults: defaults), .pipelined)
        let settings = SMBSettings(defaults: defaults)
        settings.engine = .rust
        XCTAssertEqual(SMBSettings.currentEngine(defaults: defaults), .rust)
        XCTAssertEqual(SMBSettings(defaults: defaults).engine, .rust)

        settings.engine = .legacy
        XCTAssertEqual(SMBSettings.currentEngine(defaults: defaults), .legacy)
        settings.engine = .pipelined
        XCTAssertEqual(SMBSettings.currentEngine(defaults: defaults), .pipelined)
    }

    func testRustSMBEngineVersionAndHandleLifecycle() async throws {
        // Confirms libnx_smb_rust.a is linked and callable via the C FFI bridge.
        XCTAssertEqual(RustSMBInfo.engineVersion, "smb2 0.43.4")

        XCTAssertThrowsError(try RustSMB2Backend(host: "", user: "amine", password: "secret"))
        XCTAssertThrowsError(try RustSMB2Backend(host: "192.168.1.50/share", user: "amine", password: "secret"))
        XCTAssertThrowsError(try RustSMB2Backend(host: "192.168.1.50", user: "", password: "secret"))

        let backend = try RustSMB2Backend(host: "127.0.0.1", user: "amine", password: "secret")
        XCTAssertEqual(backend.activeEngine, .rust)
        let session = try await backend.openTransferSession()
        XCTAssertFalse(session.owned)
        try await backend.disconnect()
    }

    func testSwitchableSMBBackendRoutesLiveAndConnectsLazily() async throws {
        let workspace = try Files.workspace()
        defer { try? Files.fm.removeItem(at: workspace) }
        let srcFile = workspace.appendingPathComponent("sample.bin")
        let dstFile = workspace.appendingPathComponent("downloaded.bin")
        try Data("hello-smb".utf8).write(to: srcFile)

        let mode = EngineHolder(.pipelined)
        let amsmb2 = RecordingSMBBackend(label: "amsmb2", engine: .pipelined)
        let rust = RecordingSMBBackend(label: "rust", engine: .rust)
        let switcher = SwitchableSMBBackend(amsmb2: amsmb2, rust: rust) { mode.value }

        // listShares routes to the active engine without establishing a share connection.
        let initialShares = try await switcher.listShares()
        XCTAssertEqual(initialShares, ["amsmb2-Share"])
        mode.value = .rust
        let rustShares = try await switcher.listShares()
        XCTAssertEqual(rustShares, ["rust-Share"])
        mode.value = .pipelined

        // Initial connect only connects the active engine (AMSMB2).
        try await switcher.connect(share: "shared")
        XCTAssertEqual(amsmb2.connectedShares, ["shared"])
        XCTAssertEqual(rust.connectedShares, [])

        try await switcher.createDirectory(atPath: "/Docs")
        try await switcher.uploadItem(at: srcFile, toPath: "/Docs/a.bin", trace: nil) { _ in true }
        let amsmb2Session = try await switcher.openTransferSession()
        XCTAssertTrue((amsmb2Session.backend as AnyObject) === amsmb2)
        XCTAssertEqual(rust.connectedShares, [])

        // Switching live to .rust lazily connects Rust to "shared" once and routes all ops there.
        mode.value = .rust
        XCTAssertEqual(switcher.activeEngine, .rust)
        try await switcher.createDirectory(atPath: "/RustDocs")
        try await switcher.uploadItem(at: srcFile, toPath: "/RustDocs/b.bin", trace: nil) { _ in true }
        let rustSize = try await switcher.fileSize(atPath: "/RustDocs/b.bin")
        XCTAssertEqual(rustSize, 9)
        try await switcher.moveItem(atPath: "/RustDocs/b.bin", toPath: "/RustDocs/c.bin")
        try await switcher.downloadItem(atPath: "/RustDocs/c.bin", to: dstFile, maximumReadSize: 512 * 1024, trace: nil) { _, _ in true }
        XCTAssertEqual(try Data(contentsOf: dstFile), Data("hello-smb".utf8))
        let rustEntries = try await switcher.contentsOfDirectory(atPath: "/RustDocs")
        XCTAssertEqual(rustEntries.map(\.name), ["c.bin"])
        let rustSession = try await switcher.openTransferSession()
        XCTAssertTrue((rustSession.backend as AnyObject) === rust)
        try await switcher.removeItem(atPath: "/RustDocs/c.bin")

        XCTAssertEqual(rust.connectedShares, ["shared"], "Rust backend should lazily connect exactly once")
        XCTAssertEqual(rust.observedReadCaps, [512 * 1024])

        // Switching back to .legacy routes to AMSMB2 without reconnecting it.
        mode.value = .legacy
        XCTAssertEqual(switcher.activeEngine, .legacy)
        let legacySize = try await switcher.fileSize(atPath: "/Docs/a.bin")
        XCTAssertEqual(legacySize, 9)
        XCTAssertEqual(amsmb2.connectedShares, ["shared"])

        // Disconnecting closes both backends that were connected during the session.
        try await switcher.disconnect()
        XCTAssertEqual(amsmb2.disconnectCount, 1)
        XCTAssertEqual(rust.disconnectCount, 1)

        // A session that never switches to Rust only disconnects AMSMB2.
        let amsmb2Only = RecordingSMBBackend(label: "amsmb2-only", engine: .pipelined)
        let rustUnused = RecordingSMBBackend(label: "rust-unused", engine: .rust)
        let singleEngineSwitcher = SwitchableSMBBackend(amsmb2: amsmb2Only, rust: rustUnused) { .pipelined }
        try await singleEngineSwitcher.connect(share: "media")
        try await singleEngineSwitcher.disconnect()
        XCTAssertEqual(amsmb2Only.disconnectCount, 1)
        XCTAssertEqual(rustUnused.disconnectCount, 0)
    }

    func testBenchmarkAndSpeedReportUnderRustEngine() async throws {
        let mode = EngineHolder(.rust)
        let amsmb2 = RecordingSMBBackend(label: "amsmb2", engine: .pipelined)
        let rust = RecordingSMBBackend(label: "rust-smb2", engine: .rust)
        let switcher = SwitchableSMBBackend(amsmb2: amsmb2, rust: rust) { mode.value }
        try await switcher.connect(share: "shared")

        let share = try Share(host: "msi-test-\(UUID().uuidString)", share: "shared", user: "amine", password: "secret", backend: switcher)
        let result = try await Transfer.benchmark(
            server: share,
            path: "/",
            bytes: 256 * 1024,
            meter: TransferMeter(),
            compareReadSizes: true
        ) { _ in }

        XCTAssertEqual(result.engine, .rust)
        XCTAssertEqual(result.reads.count, 4)
        XCTAssertTrue(result.diagnostics.contains("Rust (smb2)"))
        XCTAssertTrue(result.diagnostics.contains("engine=rust-smb2"))
        XCTAssertEqual(rust.storedPaths(), [], "Benchmark must remove its temporary file")
        XCTAssertEqual(rust.observedReadCaps.filter { $0 == 512 * 1024 }.count, 2)
        XCTAssertEqual(rust.observedReadCaps.filter { $0 == nil }.count, 2)
        XCTAssertEqual(amsmb2.connectedShares, [], "AMSMB2 should not connect while Rust engine is active")

        let report = ShareSpeedSheet.formattedReport(
            computer: "MSI",
            folder: "shared/",
            sizeMiB: 64,
            result: result,
            lanResult: "",
            version: "0.19.36"
        )
        XCTAssertTrue(report.contains("NewExplorer v0.19.36 SMB Speed Report"))
        XCTAssertTrue(report.contains("Engine: Rust (smb2)"))
    }
}
