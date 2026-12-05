import AMSMB2
import Foundation

// Selectable SMB client engine. Build 31 ships Option A (credit-aware pipelined
// libsmb2 + batched Apple CommonCrypto AES-CMAC/CCM) alongside legacy AMSMB2 for
// direct A/B comparison on physical hardware; Milestone 2 plugs Rust smb2 into
// this protocol without touching the rest of the app.
enum SMBEngine: String, CaseIterable, Codable, Identifiable, Sendable {
    case pipelined
    case legacy

    var id: String { rawValue }

    var title: String {
        switch self {
        case .pipelined: return "Pipelined (Fast)"
        case .legacy: return "Legacy (8 MiB)"
        }
    }

    var shortTitle: String {
        switch self {
        case .pipelined: return "Pipelined"
        case .legacy: return "Legacy"
        }
    }

    var detail: String {
        switch self {
        case .pipelined: return "1 MiB pipelined chunks with overlapped disk I/O and fast SMB3 signing."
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
}

final class AMSMB2Backend: SMBBackend, @unchecked Sendable {
    private let manager: SMB2Manager
    private let modeProvider: @Sendable () -> SMBEngine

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
        self.modeProvider = modeProvider
    }

    func connect(share: String) async throws {
        try await manager.connectShare(name: share)
    }

    func disconnect() async throws {
        try await manager.disconnectShare()
    }

    func listShares() async throws -> [String] {
        try await manager.listShares().map(\.name)
    }

    func contentsOfDirectory(atPath path: String) async throws -> [SMBRemoteEntry] {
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

    func fileSize(atPath path: String) async throws -> Int64? {
        let attrs = try await manager.attributesOfItem(atPath: path)
        return (attrs[.fileSizeKey] as? NSNumber)?.int64Value
    }

    func createDirectory(atPath path: String) async throws {
        try await manager.createDirectory(atPath: path)
    }

    func moveItem(atPath source: String, toPath destination: String) async throws {
        try await manager.moveItem(atPath: source, toPath: destination)
    }

    func removeItem(atPath path: String) async throws {
        try await manager.removeItem(atPath: path)
    }

    func downloadItem(atPath path: String, to localURL: URL,
                      maximumReadSize: Int? = nil,
                      trace: (@Sendable (String) -> Void)? = nil,
                      progress: @Sendable @escaping (_ bytes: Int64, _ total: Int64) -> Bool) async throws {
        // Explicit read-size cap benchmarks compare sequential AMSMB2 request sizes directly.
        if let maximumReadSize {
            try await manager.downloadItem(atPath: path, to: localURL, maximumReadSize: maximumReadSize, trace: trace, progress: progress)
            return
        }
        switch modeProvider() {
        case .pipelined:
            try await manager.downloadItemPipelined(atPath: path, to: localURL, trace: trace, progress: progress)
        case .legacy:
            try await manager.downloadItem(atPath: path, to: localURL, maximumReadSize: nil, trace: trace, progress: progress)
        }
    }

    func uploadItem(at localURL: URL, toPath path: String,
                    trace: (@Sendable (String) -> Void)? = nil,
                    progress: @Sendable @escaping (_ bytes: Int64) -> Bool) async throws {
        switch modeProvider() {
        case .pipelined:
            try await manager.uploadItemPipelined(at: localURL, toPath: path, trace: trace, progress: progress)
        case .legacy:
            try await manager.uploadItem(at: localURL, toPath: path, trace: trace, progress: progress)
        }
    }
}
