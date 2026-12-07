import AMSMB2
import Foundation

// Selectable SMB client engine:
// - Option A (.pipelined): credit-aware pipelined libsmb2/AMSMB2 + batched Apple CommonCrypto AES-CMAC/CCM
// - Option B (.rust): pure-Rust vdavid/smb2 client with adaptive sliding-window pipelining and LZ4 compression
// - Legacy (.legacy): original sequential 8 MiB AMSMB2 engine kept for direct A/B/C comparison
enum SMBEngine: String, CaseIterable, Codable, Identifiable, Sendable {
    case pipelined
    case rust
    case legacy

    var id: String { rawValue }

    var title: String {
        switch self {
        case .pipelined: return "Pipelined (Fast)"
        case .rust: return "Rust (smb2)"
        case .legacy: return "Legacy (8 MiB)"
        }
    }

    var shortTitle: String {
        switch self {
        case .pipelined: return "Pipelined"
        case .rust: return "Rust"
        case .legacy: return "Legacy"
        }
    }

    var detail: String {
        switch self {
        case .pipelined: return "1 MiB pipelined chunks with overlapped disk I/O and fast SMB3 signing."
        case .rust: return "Pure-Rust SMB2/3 client (vdavid/smb2) with adaptive sliding-window pipelining and LZ4 compression."
        case .legacy: return "Original AMSMB2 sequential 8 MiB transfers, kept for comparison."
        }
    }
}

@MainActor
final class SMBSettings: ObservableObject {
    static let shared = SMBSettings()
    nonisolated static let engineKey = "smbEngine.v1"

    private let defaults: UserDefaults
    @Published var engine: SMBEngine {
        didSet {
            defaults.set(engine.rawValue, forKey: Self.engineKey)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        engine = Self.currentEngine(defaults: defaults)
    }

    nonisolated static func currentEngine(defaults: UserDefaults = .standard) -> SMBEngine {
        guard let raw = defaults.string(forKey: engineKey), let saved = SMBEngine(rawValue: raw) else {
            return .pipelined
        }
        return saved
    }
}

struct SMBRemoteEntry: Sendable, Equatable {
    let name: String
    let isDirectory: Bool
    let size: Int64?
    let modified: Date?
}

protocol SMBBackend: AnyObject, Sendable {
    var activeEngine: SMBEngine { get }
    func connect(share: String) async throws
    func disconnect() async throws
    func listShares() async throws -> [String]
    func contentsOfDirectory(atPath path: String) async throws -> [SMBRemoteEntry]
    func fileSize(atPath path: String) async throws -> Int64?
    func createDirectory(atPath path: String) async throws
    func moveItem(atPath source: String, toPath destination: String) async throws
    func removeItem(atPath path: String) async throws
    func downloadItem(atPath path: String, to localURL: URL,
                      maximumReadSize: Int?,
                      trace: (@Sendable (String) -> Void)?,
                      progress: @Sendable @escaping (_ bytes: Int64, _ total: Int64) -> Bool) async throws
    func uploadItem(at localURL: URL, toPath path: String,
                    trace: (@Sendable (String) -> Void)?,
                    progress: @Sendable @escaping (_ bytes: Int64) -> Bool) async throws
    func openTransferSession() async throws -> (backend: any SMBBackend, owned: Bool)
}

extension SMBBackend {
    func openTransferSession() async throws -> (backend: any SMBBackend, owned: Bool) {
        (self, false)
    }
}

final class AMSMB2Backend: SMBBackend, @unchecked Sendable {
    private let manager: SMB2Manager
    private let host: String
    private let user: String
    private let password: String
    private let modeProvider: @Sendable () -> SMBEngine
    private let stateLock = NSLock()
    private var connectedShare: String?
    private var needsReconnect = false

    var activeEngine: SMBEngine { modeProvider() }

    init(host: String, user: String, password: String,
         modeProvider: @escaping @Sendable () -> SMBEngine = { SMBSettings.currentEngine() }) throws {
        var parts = URLComponents()
        parts.scheme = "smb"
        parts.host = host
        guard !host.isEmpty, !host.contains("/"), !user.isEmpty,
              let url = parts.url,
              let manager = SMB2Manager(url: url, credential: URLCredential(user: user, password: password, persistence: .forSession))
        else { throw ExplorerError("Enter a computer name or IP address, share name and username.") }
        self.manager = manager
        self.host = host
        self.user = user
        self.password = password
        self.modeProvider = modeProvider
    }

    func openTransferSession() async throws -> (backend: any SMBBackend, owned: Bool) {
        guard let share = currentShare() else { return (self, false) }
        let dedicated = try AMSMB2Backend(host: host, user: user, password: password, modeProvider: modeProvider)
        try await dedicated.connect(share: share)
        return (dedicated, true)
    }

    private func currentShare() -> String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return connectedShare
    }

    private func consumeNeedsReconnect() -> String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard needsReconnect, let share = connectedShare else { return nil }
        needsReconnect = false
        return share
    }

    private func markReconnectNeeded() {
        stateLock.lock()
        if connectedShare != nil { needsReconnect = true }
        stateLock.unlock()
    }

    private static func isNotConnected(_ error: Error) -> Bool {
        if let posix = error as? POSIXError {
            return posix.code == .ENOTCONN || posix.code == .EPIPE || posix.code == .ECONNRESET || posix.code == .ECONNABORTED
        }
        let ns = error as NSError
        return ns.domain == NSPOSIXErrorDomain && [Int(ENOTCONN), Int(EPIPE), Int(ECONNRESET), Int(ECONNABORTED)].contains(ns.code)
    }

    private static func mayHaveInvalidatedContext(_ error: Error) -> Bool {
        if isNotConnected(error) { return true }
        if let posix = error as? POSIXError {
            return posix.code == .ETIMEDOUT || posix.code == .EIO || posix.code == .ENETDOWN || posix.code == .ENETRESET || posix.code == .EHOSTUNREACH
        }
        let ns = error as NSError
        return ns.domain == NSPOSIXErrorDomain && [Int(ETIMEDOUT), Int(EIO), Int(ENETDOWN), Int(ENETRESET), Int(EHOSTUNREACH)].contains(ns.code)
    }

    private func ensureConnected() async throws {
        if let share = consumeNeedsReconnect() {
            do {
                try await manager.connectShare(name: share)
            } catch {
                markReconnectNeeded()
                throw error
            }
        }
    }

    private func withReconnect<T>(_ operation: () async throws -> T) async throws -> T {
        try await ensureConnected()
        do {
            return try await operation()
        } catch {
            guard Self.isNotConnected(error), let share = currentShare() else { throw error }
            try await manager.connectShare(name: share)
            return try await operation()
        }
    }

    func connect(share: String) async throws {
        try await manager.connectShare(name: share)
        stateLock.lock()
        connectedShare = share
        needsReconnect = false
        stateLock.unlock()
    }

    func disconnect() async throws {
        stateLock.lock()
        connectedShare = nil
        needsReconnect = false
        stateLock.unlock()
        try await manager.disconnectShare()
    }

    func listShares() async throws -> [String] {
        try await manager.listShares().map(\.name)
    }

    func contentsOfDirectory(atPath path: String) async throws -> [SMBRemoteEntry] {
        try await withReconnect {
            try await manager.contentsOfDirectory(atPath: path).compactMap { row in
                guard let name = row[.nameKey] as? String else { return nil }
                let type = row[.fileResourceTypeKey] as? URLFileResourceType
                guard type == .directory || type == .regular else { return nil }
                return SMBRemoteEntry(
                    name: name,
                    isDirectory: type == .directory,
                    size: (row[.fileSizeKey] as? NSNumber)?.int64Value,
                    modified: row[.contentModificationDateKey] as? Date
                )
            }
        }
    }

    func fileSize(atPath path: String) async throws -> Int64? {
        try await withReconnect {
            let attrs = try await manager.attributesOfItem(atPath: path)
            return (attrs[.fileSizeKey] as? NSNumber)?.int64Value
        }
    }

    func createDirectory(atPath path: String) async throws {
        try await withReconnect {
            try await manager.createDirectory(atPath: path)
        }
    }

    func moveItem(atPath source: String, toPath destination: String) async throws {
        try await withReconnect {
            try await manager.moveItem(atPath: source, toPath: destination)
        }
    }

    func removeItem(atPath path: String) async throws {
        try await withReconnect {
            try await manager.removeItem(atPath: path)
        }
    }

    func downloadItem(atPath path: String, to localURL: URL,
                      maximumReadSize: Int? = nil,
                      trace: (@Sendable (String) -> Void)? = nil,
                      progress: @Sendable @escaping (_ bytes: Int64, _ total: Int64) -> Bool) async throws {
        try await ensureConnected()
        let attempt = { @Sendable () async throws in
            switch self.modeProvider() {
            case .pipelined, .rust:
                try await self.manager.downloadItemPipelined(atPath: path, to: localURL, maximumReadSize: maximumReadSize, trace: trace, progress: progress)
            case .legacy:
                try await self.manager.downloadItem(atPath: path, to: localURL, maximumReadSize: maximumReadSize, trace: trace, progress: progress)
            }
        }
        do {
            try await attempt()
        } catch {
            if Self.isNotConnected(error), let share = currentShare() {
                try await manager.connectShare(name: share)
                do {
                    try await attempt()
                    return
                } catch {
                    if Self.mayHaveInvalidatedContext(error) { markReconnectNeeded() }
                    throw error
                }
            }
            if Self.mayHaveInvalidatedContext(error) { markReconnectNeeded() }
            throw error
        }
    }

    func uploadItem(at localURL: URL, toPath path: String,
                    trace: (@Sendable (String) -> Void)? = nil,
                    progress: @Sendable @escaping (_ bytes: Int64) -> Bool) async throws {
        try await ensureConnected()
        let attempt = { @Sendable () async throws in
            switch self.modeProvider() {
            case .pipelined, .rust:
                try await self.manager.uploadItemPipelined(at: localURL, toPath: path, trace: trace, progress: progress)
            case .legacy:
                try await self.manager.uploadItem(at: localURL, toPath: path, trace: trace, progress: progress)
            }
        }
        do {
            try await attempt()
        } catch {
            if Self.isNotConnected(error), let share = currentShare() {
                try await manager.connectShare(name: share)
                do {
                    try await attempt()
                    return
                } catch {
                    if Self.mayHaveInvalidatedContext(error) { markReconnectNeeded() }
                    throw error
                }
            }
            if Self.mayHaveInvalidatedContext(error) { markReconnectNeeded() }
            throw error
        }
    }
}

private actor SwitchableConnectionState {
    private var desiredShare: String?
    private var connectedShare: [Bool: String] = [:]
    private var pendingConnect: [Bool: (share: String, task: Task<Void, Error>)] = [:]

    func connect(share: String, isRust: Bool, backend: any SMBBackend) async throws {
        desiredShare = share
        connectedShare[isRust] = nil
        pendingConnect[isRust] = nil
        let task = Task {
            try await backend.connect(share: share)
        }
        pendingConnect[isRust] = (share, task)
        do {
            try await task.value
            if pendingConnect[isRust]?.share == share {
                pendingConnect[isRust] = nil
            }
            if desiredShare == share {
                connectedShare[isRust] = share
            }
        } catch {
            if pendingConnect[isRust]?.share == share {
                pendingConnect[isRust] = nil
            }
            throw error
        }
    }

    func ensureConnected(isRust: Bool, backend: any SMBBackend) async throws {
        guard let share = desiredShare else { return }
        if connectedShare[isRust] == share { return }
        if let pending = pendingConnect[isRust], pending.share == share {
            try await pending.task.value
            return
        }
        try await connect(share: share, isRust: isRust, backend: backend)
    }

    func takeConnectedAndReset() -> (amsmb2: Bool, rust: Bool) {
        let hadAmsmb2 = connectedShare[false] != nil
        let hadRust = connectedShare[true] != nil
        desiredShare = nil
        connectedShare.removeAll()
        pendingConnect.removeAll()
        return (hadAmsmb2, hadRust)
    }
}

// Routes SMB operations live between AMSMB2 (Pipelined / Legacy) and the pure-Rust vdavid/smb2
// client based on the user's current SMBEngine setting, lazily connecting whichever engine becomes
// active so users can compare all three engines on an already-open share without reconnecting.
final class SwitchableSMBBackend: SMBBackend, @unchecked Sendable {
    private let amsmb2: any SMBBackend
    private let rust: any SMBBackend
    private let modeProvider: @Sendable () -> SMBEngine
    private let state = SwitchableConnectionState()

    var activeEngine: SMBEngine { modeProvider() }

    init(host: String, user: String, password: String,
         modeProvider: @escaping @Sendable () -> SMBEngine = { SMBSettings.currentEngine() }) throws {
        self.amsmb2 = try AMSMB2Backend(host: host, user: user, password: password, modeProvider: modeProvider)
        self.rust = try RustSMB2Backend(host: host, user: user, password: password)
        self.modeProvider = modeProvider
    }

    init(amsmb2: any SMBBackend, rust: any SMBBackend,
         modeProvider: @escaping @Sendable () -> SMBEngine) {
        self.amsmb2 = amsmb2
        self.rust = rust
        self.modeProvider = modeProvider
    }

    private func currentTarget() -> (isRust: Bool, backend: any SMBBackend) {
        let isRust = modeProvider() == .rust
        return (isRust, isRust ? rust : amsmb2)
    }

    private func activeBackend() async throws -> any SMBBackend {
        let (isRust, backend) = currentTarget()
        try await state.ensureConnected(isRust: isRust, backend: backend)
        return backend
    }

    func connect(share: String) async throws {
        let (isRust, backend) = currentTarget()
        try await state.connect(share: share, isRust: isRust, backend: backend)
    }

    func disconnect() async throws {
        let connected = await state.takeConnectedAndReset()
        var firstError: Error?
        if connected.amsmb2 {
            do { try await amsmb2.disconnect() }
            catch { firstError = firstError ?? error }
        }
        if connected.rust {
            do { try await rust.disconnect() }
            catch { firstError = firstError ?? error }
        }
        if let firstError { throw firstError }
    }

    func listShares() async throws -> [String] {
        try await currentTarget().backend.listShares()
    }

    func contentsOfDirectory(atPath path: String) async throws -> [SMBRemoteEntry] {
        try await activeBackend().contentsOfDirectory(atPath: path)
    }

    func fileSize(atPath path: String) async throws -> Int64? {
        try await activeBackend().fileSize(atPath: path)
    }

    func createDirectory(atPath path: String) async throws {
        try await activeBackend().createDirectory(atPath: path)
    }

    func moveItem(atPath source: String, toPath destination: String) async throws {
        try await activeBackend().moveItem(atPath: source, toPath: destination)
    }

    func removeItem(atPath path: String) async throws {
        try await activeBackend().removeItem(atPath: path)
    }

    func downloadItem(atPath path: String, to localURL: URL,
                      maximumReadSize: Int? = nil,
                      trace: (@Sendable (String) -> Void)? = nil,
                      progress: @Sendable @escaping (_ bytes: Int64, _ total: Int64) -> Bool) async throws {
        try await activeBackend().downloadItem(atPath: path, to: localURL, maximumReadSize: maximumReadSize, trace: trace, progress: progress)
    }

    func uploadItem(at localURL: URL, toPath path: String,
                    trace: (@Sendable (String) -> Void)? = nil,
                    progress: @Sendable @escaping (_ bytes: Int64) -> Bool) async throws {
        try await activeBackend().uploadItem(at: localURL, toPath: path, trace: trace, progress: progress)
    }

    func openTransferSession() async throws -> (backend: any SMBBackend, owned: Bool) {
        try await activeBackend().openTransferSession()
    }
}
