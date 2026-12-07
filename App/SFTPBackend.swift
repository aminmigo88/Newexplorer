import Citadel
import CryptoKit
import Foundation
import NIOCore
import NIOSSH
import Security
import SwiftUI
import UniformTypeIdentifiers

enum SFTPAuthKind: String, Codable, CaseIterable, Identifiable {
    case password
    case privateKey

    var id: String { rawValue }
    var title: String { self == .password ? "Password" : "SSH Key" }
}

struct SavedSFTPServer: Codable, Hashable, Identifiable {
    let host: String
    let port: Int
    let user: String
    let authKind: SFTPAuthKind
    var hostPublicKey: String
    var fingerprint: String
    var displayName: String? = nil

    var id: String { "\(user.lowercased())@\(host.lowercased()):\(port)" }
    var title: String {
        let base = displayName?.isEmpty == false ? displayName! : host
        return port == 22 ? "\(user)@\(base)" : "\(user)@\(base):\(port)"
    }
}

enum SFTPAuth: Sendable {
    case password(String)
    case privateKey(pem: String, passphrase: String?)
}

struct SFTPHostKeyChallenge: Error, Equatable {
    let host: String
    let port: Int
    let openSSHPublicKey: String
    let algorithm: String
    let fingerprint: String
    let isMismatch: Bool
}

private struct SFTPHostKeyRejectedError: Error {}

enum SFTPKeyTools {
    // Computes standard OpenSSH SHA256:<base64> fingerprint matching `ssh-keygen -lf`.
    static func fingerprint(for openSSHPublicKey: String) -> String {
        let parts = openSSHPublicKey.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count >= 2, let keyBlob = Data(base64Encoded: String(parts[1])) else {
            let digest = SHA256.hash(data: Data(openSSHPublicKey.utf8))
            return "SHA256:" + Data(digest).base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
        }
        let digest = SHA256.hash(data: keyBlob)
        return "SHA256:" + Data(digest).base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }

    static func algorithm(for openSSHPublicKey: String) -> String {
        let first = openSSHPublicKey.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0 == " " || $0 == "\t" }).first
        return first.map(String.init) ?? "ssh-key"
    }

    static func makeAuthMethod(username: String, auth: SFTPAuth) throws -> SSHAuthenticationMethod {
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        switch auth {
        case let .password(password):
            return .passwordBased(username: cleanUser, password: password)
        case let .privateKey(pem, passphrase):
            let trimmed = pem.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw ExplorerError("Paste or import an OpenSSH private key.") }
            let passData: Data? = (passphrase?.isEmpty == false) ? Data(passphrase!.utf8) : nil
            if let detected = try? SSHKeyDetection.detectPrivateKeyType(from: trimmed) {
                switch detected {
                case .ed25519:
                    let key = try Curve25519.Signing.PrivateKey(sshEd25519: trimmed, decryptionKey: passData)
                    return .ed25519(username: cleanUser, privateKey: key)
                case .rsa:
                    let key = try Insecure.RSA.PrivateKey(sshRsa: trimmed, decryptionKey: passData)
                    return .rsa(username: cleanUser, privateKey: key)
                case .ecdsaP256:
                    let key = try P256.Signing.PrivateKey(pemRepresentation: trimmed)
                    return .p256(username: cleanUser, privateKey: key)
                case .ecdsaP384:
                    let key = try P384.Signing.PrivateKey(pemRepresentation: trimmed)
                    return .p384(username: cleanUser, privateKey: key)
                case .ecdsaP521:
                    let key = try P521.Signing.PrivateKey(pemRepresentation: trimmed)
                    return .p521(username: cleanUser, privateKey: key)
                default:
                    break
                }
            }
            // Fallback attempts across supported formats.
            if let key = try? Curve25519.Signing.PrivateKey(sshEd25519: trimmed, decryptionKey: passData) {
                return .ed25519(username: cleanUser, privateKey: key)
            }
            if let key = try? Insecure.RSA.PrivateKey(sshRsa: trimmed, decryptionKey: passData) {
                return .rsa(username: cleanUser, privateKey: key)
            }
            if let key = try? P256.Signing.PrivateKey(pemRepresentation: trimmed) {
                return .p256(username: cleanUser, privateKey: key)
            }
            if let key = try? P384.Signing.PrivateKey(pemRepresentation: trimmed) {
                return .p384(username: cleanUser, privateKey: key)
            }
            if let key = try? P521.Signing.PrivateKey(pemRepresentation: trimmed) {
                return .p521(username: cleanUser, privateKey: key)
            }
            throw ExplorerError("Couldn’t read the SSH private key. Check that it is an Ed25519, RSA, or ECDSA key and that any passphrase is correct.")
        }
    }
}

private final class SFTPHostKeyVerifier: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    private let expected: NIOSSHPublicKey?
    private let lock = NSLock()
    private var observed: NIOSSHPublicKey?

    init(expected: NIOSSHPublicKey?) {
        self.expected = expected
    }

    var observedKey: NIOSSHPublicKey? {
        lock.lock(); defer { lock.unlock() }
        return observed
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        lock.lock()
        observed = hostKey
        lock.unlock()
        // Never send credentials unless the host key exactly matches a pinned key.
        if let expected, hostKey == expected {
            validationCompletePromise.succeed(())
        } else {
            validationCompletePromise.fail(SFTPHostKeyRejectedError())
        }
    }
}

private enum SFTPKeychain {
    static let service = "Newexplorer.SFTP"
    private static func item(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }
    static func set(_ value: String, account: String) -> Bool {
        SecItemDelete(item(account) as CFDictionary)
        var added = item(account)
        added[kSecValueData as String] = Data(value.utf8)
        added[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(added as CFDictionary, nil) == errSecSuccess
    }
    static func get(account: String) -> String? {
        var query = item(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    static func remove(account: String) {
        SecItemDelete(item(account) as CFDictionary)
    }
}

@MainActor
final class SavedSFTPServers: ObservableObject {
    static let shared = SavedSFTPServers()
    nonisolated static let storeKey = "savedSFTPServers.v1"

    private let defaults: UserDefaults
    @Published private(set) var all: [SavedSFTPServer] = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storeKey),
           let list = try? JSONDecoder().decode([SavedSFTPServer].self, from: data) {
            var seen = Set<String>()
            all = list.filter { seen.insert($0.id).inserted }
        }
    }

    @discardableResult
    func remember(_ server: SavedSFTPServer, secret: String, passphrase: String? = nil) -> Bool {
        let stored = SFTPKeychain.set(secret, account: server.id + ".secret")
        if let passphrase, !passphrase.isEmpty {
            _ = SFTPKeychain.set(passphrase, account: server.id + ".passphrase")
        } else {
            SFTPKeychain.remove(account: server.id + ".passphrase")
        }
        all.removeAll { $0.id == server.id }
        all.append(server)
        all.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        persist()
        return stored
    }

    func auth(for server: SavedSFTPServer) -> SFTPAuth? {
        guard let secret = SFTPKeychain.get(account: server.id + ".secret") else { return nil }
        switch server.authKind {
        case .password:
            return .password(secret)
        case .privateKey:
            return .privateKey(pem: secret, passphrase: SFTPKeychain.get(account: server.id + ".passphrase"))
        }
    }

    func forget(_ server: SavedSFTPServer) {
        SFTPKeychain.remove(account: server.id + ".secret")
        SFTPKeychain.remove(account: server.id + ".passphrase")
        all.removeAll { $0.id == server.id }
        persist()
    }

    func match(_ session: SFTPSession) -> SavedSFTPServer? {
        all.first { $0.id == session.serverID }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(all) { defaults.set(data, forKey: Self.storeKey) }
    }
}

// First-class SFTP session used by Location.sftp(session, path).
final class SFTPSession: @unchecked Sendable {
    let host: String
    let port: Int
    let user: String
    let hostPublicKey: String
    let homePath: String
    let displayName: String
    private let auth: SFTPAuth
    private let stateLock = NSLock()
    private var ssh: SSHClient?
    private var sftp: SFTPClient?

    var serverID: String { "\(user.lowercased())@\(host.lowercased()):\(port)" }

    private init(host: String, port: Int, user: String, hostPublicKey: String, auth: SFTPAuth,
                 displayName: String, ssh: SSHClient, sftp: SFTPClient, homePath: String) {
        self.host = host
        self.port = port
        self.user = user
        self.hostPublicKey = hostPublicKey
        self.auth = auth
        self.displayName = displayName
        self.ssh = ssh
        self.sftp = sftp
        self.homePath = homePath
    }

    deinit {
        let client = ssh
        Task { try? await client?.close() }
    }

    // Verifies the server's host key BEFORE sending credentials.
    // Throws SFTPHostKeyChallenge if no pinned key was supplied or if the server's key changed.
    static func connect(host: String, port: Int, user: String, auth: SFTPAuth,
                        pinnedHostKey: String?, displayName: String? = nil) async throws -> SFTPSession {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanUser = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !cleanUser.isEmpty else {
            throw ExplorerError("Enter a server address and username.")
        }
        guard (1...65535).contains(port) else {
            throw ExplorerError("Enter a port from 1 to 65535.")
        }
        let expected: NIOSSHPublicKey?
        let trimmedKey = pinnedHostKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedKey.isEmpty {
            expected = try NIOSSHPublicKey(openSSHPublicKey: trimmedKey)
        } else {
            expected = nil
        }

        // Validate auth format up-front before touching the network (when we have a pinned key).
        let method: SSHAuthenticationMethod
        if expected != nil {
            method = try SFTPKeyTools.makeAuthMethod(username: cleanUser, auth: auth)
        } else {
            // Host key probe only — never transmit real credentials on an unpinned handshake.
            method = .passwordBased(username: cleanUser, password: "")
        }

        let verifier = SFTPHostKeyVerifier(expected: expected)
        let client: SSHClient
        do {
            client = try await SSHClient.connect(
                host: cleanHost,
                port: port,
                authenticationMethod: method,
                hostKeyValidator: .custom(verifier),
                reconnect: .never
            )
        } catch {
            if let observed = verifier.observedKey {
                let openSSH = String(openSSHPublicKey: observed)
                throw SFTPHostKeyChallenge(
                    host: cleanHost,
                    port: port,
                    openSSHPublicKey: openSSH,
                    algorithm: SFTPKeyTools.algorithm(for: openSSH),
                    fingerprint: SFTPKeyTools.fingerprint(for: openSSH),
                    isMismatch: expected != nil
                )
            }
            throw error
        }

        do {
            let sftp = try await client.openSFTP()
            let home = (try? await sftp.getRealPath(atPath: ".")) ?? "/"
            let label = (displayName?.isEmpty == false ? displayName! : cleanHost)
            return SFTPSession(host: cleanHost, port: port, user: cleanUser, hostPublicKey: trimmedKey,
                               auth: auth, displayName: label, ssh: client, sftp: sftp, homePath: home)
        } catch {
            try? await client.close()
            throw error
        }
    }

    private func currentSFTP() -> SFTPClient? {
        stateLock.lock(); defer { stateLock.unlock() }
        return sftp
    }

    private func reconnect() async throws -> SFTPClient {
        let key = try NIOSSHPublicKey(openSSHPublicKey: hostPublicKey)
        let method = try SFTPKeyTools.makeAuthMethod(username: user, auth: auth)
        let newSSH = try await SSHClient.connect(
            host: host,
            port: port,
            authenticationMethod: method,
            hostKeyValidator: .trustedKeys([key]),
            reconnect: .never
        )
        do {
            let newSFTP = try await newSSH.openSFTP()
            let oldSSH: SSHClient? = stateLock.withLock {
                let previous = ssh
                ssh = newSSH
                sftp = newSFTP
                return previous
            }
            Task { try? await oldSSH?.close() }
            return newSFTP
        } catch {
            try? await newSSH.close()
            throw error
        }
    }

    func withClient<T>(_ body: (SFTPClient) async throws -> T) async throws -> T {
        let client: SFTPClient
        if let existing = currentSFTP() {
            client = existing
        } else {
            client = try await reconnect()
        }
        do {
            return try await body(client)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Do not reconnect on normal SFTP status errors (like permission denied / not found).
            if case SFTPError.errorStatus = error { throw error }
            if error is SFTPMessage.Status || error is ExplorerError { throw error }
            let fresh = try await reconnect()
            return try await body(fresh)
        }
    }

    func disconnect() async {
        let client: SSHClient? = stateLock.withLock {
            let previous = ssh
            ssh = nil
            sftp = nil
            return previous
        }
        try? await client?.close()
    }

    func child(_ base: String, _ name: String) -> String {
        base == "/" ? "/" + name : base + "/" + name
    }

    static func normalizedPath(_ path: String) -> String {
        let parts = path.split(separator: "/")
        return parts.isEmpty ? "/" : "/" + parts.joined(separator: "/")
    }

    static func normalizePath(_ path: String) -> String {
        normalizedPath(path)
    }

    static func samePath(_ a: String, _ b: String) -> Bool {
        normalizedPath(a) == normalizedPath(b)
    }

    static func isInside(_ path: String, _ folder: String) -> Bool {
        let inner = normalizedPath(path), outer = normalizedPath(folder)
        return inner != outer && (outer == "/" || inner.hasPrefix(outer + "/"))
    }

    func entries(_ path: String) async throws -> [Entry] {
        try await withClient { client in
            let rows = try await client.listDirectory(atPath: path)
            return rows.flatMap(\.components).compactMap { item -> Entry? in
                guard (try? safeName(item.filename)) != nil else { return nil }
                let kind = (item.attributes.permissions ?? 0) & 0o170000
                let isFolder = kind == 0o040000
                guard isFolder || kind == 0 || kind == 0o100000 else { return nil }
                let bytes = isFolder ? nil : item.attributes.size.map { Int64(min($0, UInt64(Int64.max))) }
                let modified = item.attributes.accessModificationTime?.modificationTime
                return Entry(id: item.filename, name: item.filename, isFolder: isFolder, bytes: bytes, date: modified)
            }
        }
    }

    func createDirectory(atPath path: String) async throws {
        try await withClient { try await $0.createDirectory(atPath: path) }
    }

    func rename(at oldPath: String, to newPath: String) async throws {
        try await withClient { try await $0.rename(at: oldPath, to: newPath) }
    }

    func removeRecursive(atPath path: String, isFolder: Bool) async throws {
        let clean = Self.normalizedPath(path)
        if isFolder {
            for childEntry in try await entries(clean) {
                try Task.checkCancellation()
                try await removeRecursive(atPath: child(clean, try safeName(childEntry.name)), isFolder: childEntry.isFolder)
            }
            try await withClient { try await $0.rmdir(at: clean) }
        } else {
            try await withClient { try await $0.remove(at: clean) }
        }
    }

    func removeRecursive(_ entry: Entry, in parent: String) async throws {
        let path = child(parent, try safeName(entry.name))
        try await removeRecursive(atPath: path, isFolder: entry.isFolder)
    }

    func downloadFile(atPath remotePath: String, to output: URL, meter: TransferMeter = TransferMeter()) async throws {
        try meter.check()
        try await withClient { client in
            try Data().write(to: output, options: .withoutOverwriting)
            do {
                try await client.withFile(filePath: remotePath, flags: .read) { file in
                    let writer = try FileHandle(forWritingTo: output)
                    defer { try? writer.close() }
                    var offset: UInt64 = 0
                    while true {
                        try meter.check()
                        try Task.checkCancellation()
                        let buffer = try await file.read(from: offset, length: 65536)
                        if buffer.readableBytes == 0 { break }
                        let chunk = Data(buffer.readableBytesView)
                        try writer.write(contentsOf: chunk)
                        offset += UInt64(chunk.count)
                        meter.add(Int64(chunk.count))
                    }
                    try writer.synchronize()
                }
            } catch {
                try? Files.fm.removeItem(at: output)
                throw error
            }
        }
    }

    func uploadFile(at localURL: URL, toPath remotePath: String, replacing: Bool, meter: TransferMeter = TransferMeter()) async throws {
        let clean = Self.normalizedPath(remotePath)
        let directory = (clean as NSString).deletingLastPathComponent
        let name = (clean as NSString).lastPathComponent
        try await uploadSingleFile(localURL, toDirectory: directory.isEmpty ? "/" : directory, as: name, replacing: replacing, meter: meter)
    }

    func download(_ entry: Entry, from parent: String, to output: URL, meter: TransferMeter) async throws {
        try meter.check()
        let remotePath = child(parent, try safeName(entry.name))
        if entry.isFolder {
            try Files.fm.createDirectory(at: output, withIntermediateDirectories: false)
            for childEntry in try await entries(remotePath) {
                try await download(childEntry, from: remotePath, to: output.appendingPathComponent(childEntry.name), meter: meter)
            }
            return
        }
        try await downloadFile(atPath: remotePath, to: output, meter: meter)
    }

    // Uploads a local file or directory to SFTP. Files stage to a hidden `.NX-` temp name and swap atomically
    // so the destination file is preserved untouched if the transfer fails or is cancelled.
    func upload(_ localURL: URL, toDirectory directory: String, as name: String, replacing: Bool, meter: TransferMeter) async throws {
        try meter.check()
        let info = try localURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey])
        if info.isSymbolicLink == true {
            throw ExplorerError("Uploading symbolic links is unsupported.")
        }
        let target = child(directory, try safeName(name))
        if info.isDirectory == true {
            if !replacing {
                try await createDirectory(atPath: target)
            } else {
                try? await createDirectory(atPath: target)
            }
            let children = try Files.fm.contentsOfDirectory(at: localURL, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey])
            for childURL in children where !childURL.lastPathComponent.hasPrefix(".NX-") {
                let cInfo = try? childURL.resourceValues(forKeys: [.isSymbolicLinkKey])
                if cInfo?.isSymbolicLink == true { continue }
                try await upload(childURL, toDirectory: target, as: childURL.lastPathComponent, replacing: replacing, meter: meter)
            }
            return
        }
        try await uploadSingleFile(localURL, toDirectory: directory, as: name, replacing: replacing, meter: meter)
    }

    func uploadSingleFile(_ localURL: URL, toDirectory directory: String, as name: String, replacing: Bool, meter: TransferMeter) async throws {
        let target = child(directory, try safeName(name))
        let temporary = child(directory, ".NX-" + UUID().uuidString)
        try await withClient { client in
            let remote = try await client.openFile(filePath: temporary, flags: [.write, .create, .forceCreate])
            do {
                let reader = try FileHandle(forReadingFrom: localURL)
                defer { try? reader.close() }
                var offset: UInt64 = 0
                while let data = try reader.read(upToCount: 65536), !data.isEmpty {
                    try meter.check()
                    try Task.checkCancellation()
                    try await remote.write(ByteBuffer(bytes: data), at: offset)
                    offset += UInt64(data.count)
                    meter.add(Int64(data.count))
                }
                try await remote.close()
                try meter.check()
                if replacing {
                    let backup = child(directory, ".NX-bak-" + UUID().uuidString)
                    var backedUp = false
                    if (try? await client.rename(at: target, to: backup)) != nil {
                        backedUp = true
                    }
                    do {
                        try await client.rename(at: temporary, to: target)
                        if backedUp { try? await client.remove(at: backup) }
                    } catch {
                        if backedUp { try? await client.rename(at: backup, to: target) }
                        throw error
                    }
                } else {
                    try await client.rename(at: temporary, to: target)
                }
            } catch {
                try? await remote.close()
                try? await client.remove(at: temporary)
                throw error
            }
        }
    }
}

struct SFTPConnectionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var saved = SavedSFTPServers.shared
    @State private var host: String
    @State private var port: String
    @State private var user: String
    @State private var authKind: SFTPAuthKind
    @State private var password = ""
    @State private var privateKey = ""
    @State private var passphrase = ""
    @State private var hostPublicKey: String
    @State private var remember = true
    @State private var busy = false
    @State private var error: String?
    @State private var challenge: SFTPHostKeyChallenge?
    @State private var pickingKeyFile = false
    @State private var attempt: Task<Void, Never>?
    let connected: (SFTPSession) -> Void

    init(prefill: SavedSFTPServer? = nil, connected: @escaping (SFTPSession) -> Void) {
        _host = State(initialValue: prefill?.host ?? "")
        _port = State(initialValue: String(prefill?.port ?? 22))
        _user = State(initialValue: prefill?.user ?? "")
        _authKind = State(initialValue: prefill?.authKind ?? .password)
        _hostPublicKey = State(initialValue: prefill?.hostPublicKey ?? "")
        self.connected = connected
    }

    var body: some View {
        NavigationStack {
            Form {
                if !saved.all.isEmpty {
                    Section {
                        ForEach(saved.all) { item in
                            Button { openSaved(item) } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Label(item.title, systemImage: "terminal")
                                    Text("\(item.authKind.title) · \(item.fingerprint)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .disabled(busy)
                        }
                        .onDelete { offsets in
                            for item in offsets.map({ saved.all[$0] }) { saved.forget(item) }
                        }
                    } header: { Text("Saved SFTP servers") } footer: {
                        Text("Swipe left to forget a server and its saved credentials.")
                    }
                }

                Section("Server") {
                    TextField("Hostname or IP address", text: $host)
                    TextField("Port", text: $port).keyboardType(.numberPad)
                    TextField("Username", text: $user).textContentType(.username)
                }

                Section {
                    Picker("Authentication", selection: $authKind) {
                        ForEach(SFTPAuthKind.allCases) { kind in
                            Text(kind.title).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)

                    if authKind == .password {
                        SecureField("Password", text: $password).textContentType(.password)
                    } else {
                        TextField("Paste OpenSSH private key (Ed25519 / RSA / ECDSA)", text: $privateKey, axis: .vertical)
                            .font(.system(.caption, design: .monospaced))
                            .lineLimit(3...6)
                        Button("Import key file…", systemImage: "key") { pickingKeyFile = true }
                        SecureField("Key passphrase (optional)", text: $passphrase)
                    }
                    Toggle("Remember this server", isOn: $remember)
                } header: { Text("Credentials") } footer: {
                    Text("Saved passwords and SSH private keys are stored in this iPhone’s Keychain.")
                }

                Section {
                    TextField("OpenSSH host public key (optional)", text: $hostPublicKey, axis: .vertical)
                        .font(.system(.caption, design: .monospaced))
                } header: { Text("Host identity") } footer: {
                    Text("Leave blank to verify the server’s SHA-256 fingerprint on first connection before credentials are sent.")
                }

                if let error { Text(error).foregroundStyle(.red).font(.callout) }

                Button {
                    startConnect(pinnedKey: hostPublicKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : hostPublicKey)
                } label: {
                    if busy { ProgressView() } else { Text("Connect") }
                }
                .disabled(busy || host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          || user.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .navigationTitle("SFTP server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { attempt?.cancel(); dismiss() }
                }
            }
            .fileImporter(isPresented: $pickingKeyFile, allowedContentTypes: [.item]) { result in
                if let url = try? result.get() {
                    let grant = FolderGrant(url)
                    defer { withExtendedLifetime(grant) {} }
                    if let content = try? String(contentsOf: url, encoding: .utf8) {
                        privateKey = content
                    }
                }
            }
            .alert(
                challenge?.isMismatch == true ? "Host Key Changed!" : "Verify Server Fingerprint",
                isPresented: Binding(get: { challenge != nil }, set: { if !$0 { challenge = nil } }),
                presenting: challenge
            ) { info in
                if info.isMismatch {
                    Button("Cancel", role: .cancel) { challenge = nil }
                    Button("Replace & Trust Key", role: .destructive) {
                        hostPublicKey = info.openSSHPublicKey
                        challenge = nil
                        startConnect(pinnedKey: info.openSSHPublicKey)
                    }
                } else {
                    Button("Trust & Connect") {
                        hostPublicKey = info.openSSHPublicKey
                        challenge = nil
                        startConnect(pinnedKey: info.openSSHPublicKey)
                    }
                    Button("Cancel", role: .cancel) { challenge = nil }
                }
            } message: { info in
                if info.isMismatch {
                    Text("WARNING: The host key for \(info.host):\(info.port) does not match the saved key. No credentials were sent.\n\n\(info.algorithm)\n\(info.fingerprint)")
                } else {
                    Text("No credentials have been sent yet. Confirm that this fingerprint matches \(info.host):\(info.port):\n\n\(info.algorithm)\n\(info.fingerprint)")
                }
            }
            .onDisappear { attempt?.cancel() }
        }
    }

    private func openSaved(_ item: SavedSFTPServer) {
        guard let auth = saved.auth(for: item) else {
            host = item.host
            port = String(item.port)
            user = item.user
            authKind = item.authKind
            hostPublicKey = item.hostPublicKey
            error = "Enter the credentials for \(item.title)."
            return
        }
        connectDirect(host: item.host, port: item.port, user: item.user, auth: auth,
                      pinnedKey: item.hostPublicKey, remembering: false, authKind: item.authKind,
                      secret: "", passphrase: nil)
    }

    private func startConnect(pinnedKey: String?) {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let portNum = Int(port.trimmingCharacters(in: .whitespacesAndNewlines)), (1...65535).contains(portNum) else {
            error = "Enter a port from 1 to 65535."
            return
        }
        let auth: SFTPAuth = authKind == .password
            ? .password(password)
            : .privateKey(pem: privateKey, passphrase: passphrase.isEmpty ? nil : passphrase)
        let secret = authKind == .password ? password : privateKey
        connectDirect(host: trimmedHost, port: portNum, user: trimmedUser, auth: auth,
                      pinnedKey: pinnedKey, remembering: remember, authKind: authKind,
                      secret: secret, passphrase: passphrase.isEmpty ? nil : passphrase)
    }

    private func connectDirect(host: String, port: Int, user: String, auth: SFTPAuth, pinnedKey: String?,
                               remembering: Bool, authKind: SFTPAuthKind, secret: String, passphrase: String?) {
        busy = true
        error = nil
        attempt = Task {
            defer { busy = false }
            do {
                let session = try await SFTPSession.connect(host: host, port: port, user: user, auth: auth, pinnedHostKey: pinnedKey)
                guard !Task.isCancelled else {
                    await session.disconnect()
                    return
                }
                if remembering, let pinnedKey, !pinnedKey.isEmpty {
                    let record = SavedSFTPServer(
                        host: host, port: port, user: user, authKind: authKind,
                        hostPublicKey: pinnedKey, fingerprint: SFTPKeyTools.fingerprint(for: pinnedKey)
                    )
                    saved.remember(record, secret: secret, passphrase: passphrase)
                }
                connected(session)
                dismiss()
            } catch let hostChallenge as SFTPHostKeyChallenge {
                challenge = hostChallenge
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}
