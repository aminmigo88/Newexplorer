import Citadel
import Foundation
import NIOCore
import NIOSSH
import SwiftUI
import UniformTypeIdentifiers

struct SFTPBrowser: View {
    @Environment(\.dismiss) private var dismiss
    @State private var host = ""
    @State private var port = "22"
    @State private var user = ""
    @State private var password = ""
    @State private var publicKey = ""
    @State private var ssh: SSHClient?
    @State private var session: SFTPClient?
    @State private var directory = "."
    @State private var entries: [SFTPPathComponent] = []
    @State private var busy = false
    @State private var choosing = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                if let session {
                    Section(directory) {
                        if directory != "/" {
                            Button("Parent folder") { run { try await list(session, path: (directory as NSString).deletingLastPathComponent) } }
                        }
                        Button("Upload file…") { choosing = true }
                        ForEach(entries, id: \.filename) { item in
                            let kind = (item.attributes.permissions ?? 0) & 0o170000
                            let isFolder = kind == 0o040000
                            Button {
                                run {
                                    let path = try SFTPFiles.child(item.filename, in: directory)
                                    if isFolder { try await list(session, path: path) }
                                    else { try await download(session, name: item.filename, path: path) }
                                }
                            } label: { Label(item.filename, systemImage: isFolder ? "folder" : "arrow.down.doc") }
                            .disabled(kind != 0o100000 && !isFolder)
                        }
                    }
                } else {
                    Section("Server") {
                        TextField("Hostname or IP address", text: $host)
                        TextField("Port", text: $port).keyboardType(.numberPad)
                        TextField("Username", text: $user)
                        SecureField("Account password", text: $password)
                    }
                    Section("Server identity") {
                        TextField("OpenSSH host public key", text: $publicKey, axis: .vertical)
                        Text("Paste the server’s host public key from its administrator. NewExplorer checks it before signing in.")
                            .font(.footnote)
                    }
                    Button("Connect") { run { try await connect() } }
                        .disabled(host.isEmpty || user.isEmpty || publicKey.isEmpty)
                }
            }
            .textInputAutocapitalization(.never).autocorrectionDisabled().disabled(busy)
            .navigationTitle("SFTP")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() }.disabled(busy) }
                if busy { ToolbarItem(placement: .primaryAction) { ProgressView() } }
            }
            .interactiveDismissDisabled(busy)
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.item]) { result in
                if let session { run { try await upload(try result.get(), to: session) } }
            }
            .alert("SFTP", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("OK") { message = nil }
            } message: { Text(message ?? "") }
            .onDisappear {
                let connection = ssh
                Task { try? await connection?.close() }
            }
        }
    }

    @MainActor private func run(_ body: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do { try await body() } catch { message = error.localizedDescription }
        }
    }
    @MainActor private func connect() async throws {
        guard let port = Int(port), (1...65535).contains(port) else { throw ExplorerError("Enter a port from 1 to 65535.") }
        let client = try await SFTPFiles.connect(host: host, port: port, user: user, password: password, publicKey: publicKey)
        do {
            let sftp = try await client.openSFTP()
            try await list(sftp, path: ".")
            ssh = client
            session = sftp
            password = ""
        } catch { try? await client.close(); throw error }
    }
    @MainActor private func list(_ session: SFTPClient, path: String) async throws {
        let resolved = try await session.getRealPath(atPath: path)
        let rows = try await session.listDirectory(atPath: resolved)
        entries = rows.flatMap(\.components).filter { (try? safeName($0.filename)) != nil }
            .sorted { $0.filename.localizedStandardCompare($1.filename) == .orderedAscending }
        directory = resolved
    }
    @MainActor private func download(_ session: SFTPClient, name: String, path: String) async throws {
        let chosen = try await SFTPFiles.download(session, name: name, path: path, into: Location.documents)
        message = "Saved " + chosen + " in App files."
    }
    @MainActor private func upload(_ url: URL, to session: SFTPClient) async throws {
        try await SFTPFiles.upload(url, to: session, directory: directory)
        try await list(session, path: directory)
    }
}

enum SFTPFiles {
    static func child(_ name: String, in directory: String) throws -> String {
        (directory == "/" ? "/" : directory + "/") + (try safeName(name))
    }
    static func connect(host: String, port: Int, user: String, password: String, publicKey: String) async throws -> SSHClient {
        let key = try NIOSSHPublicKey(openSSHPublicKey: publicKey.trimmingCharacters(in: .whitespacesAndNewlines))
        return try await SSHClient.connect(host: host, port: port, authenticationMethod: .passwordBased(username: user, password: password),
                                                 hostKeyValidator: .trustedKeys([key]), reconnect: .never)
    }

    static func download(_ session: SFTPClient, name: String, path: String, into folder: URL) async throws -> String {
        let staging = try Files.staging(in: folder)
        defer { try? Files.fm.removeItem(at: staging) }
        let output = staging.appendingPathComponent("download")
        try Data().write(to: output)
        try await session.withFile(filePath: path, flags: .read) { file in
            let writer = try FileHandle(forWritingTo: output)
            defer { try? writer.close() }
            var offset: UInt64 = 0
            while true {
                let buffer = try await file.read(from: offset, length: 32768)
                if buffer.readableBytes == 0 { break }
                try writer.write(contentsOf: Data(buffer.readableBytesView))
                offset += UInt64(buffer.readableBytes)
            }
            try writer.synchronize()
        }
        let chosen = Files.uniqueName(name, isFolder: false) { Files.fm.fileExists(atPath: folder.appendingPathComponent($0).path) }
        try Files.publish(output, into: folder, as: chosen, replacing: false)
        return chosen
    }

    static func upload(_ url: URL, to session: SFTPClient, directory: String) async throws {
        let grant = FolderGrant(url)
        defer { withExtendedLifetime(grant) {} }
        let target = try child(url.lastPathComponent, in: directory)
        let temporary = try child(".NX-" + UUID().uuidString, in: directory)
        let remote = try await session.openFile(filePath: temporary, flags: [.write, .create, .forceCreate])
        do {
            let reader = try FileHandle(forReadingFrom: url)
            defer { try? reader.close() }
            var offset: UInt64 = 0
            while let data = try reader.read(upToCount: 32768), !data.isEmpty {
                try await remote.write(ByteBuffer(bytes: data), at: offset)
                offset += UInt64(data.count)
            }
            try await remote.close()
            try await session.rename(at: temporary, to: target)
        } catch {
            try? await remote.close()
            try? await session.remove(at: temporary)
            throw error
        }
    }
}
