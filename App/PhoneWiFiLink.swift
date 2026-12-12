import CryptoKit
import Foundation
import Network
import Security
import UIKit

// MARK: - "Let my PC browse over Wi-Fi"
//
// NewExplorer's server for the PC listens only on this iPhone's loopback (127.0.0.1), which the PC
// normally reaches through the USB cable. Over Wi-Fi the iPhone dials out instead: it keeps a few
// HTTPS connections open to NewExplorer Companion on the PC (`POST /_nx/v1/phone-tunnel`, with the
// Companion's token, and only to the certificate saved when the PC was added). When the PC's
// dashboard needs the iPhone, it sends "G" on one of them; the iPhone connects that connection to
// its own loopback server, answers "K", and passes the bytes through unchanged. Nothing listens on
// Wi-Fi, and the PC still needs the pairing PIN.

/// Where the Wi-Fi link goes: a NewExplorer Companion saved in NewExplorer over https.
struct PhoneWiFiLinkTarget: Sendable, Equatable {
    var host: String
    var port: UInt16
    var token: String
    /// SHA-256 of the PC's certificate, as saved when it was added ("AB:CD:…").
    var pinnedSHA256: String
    var pcName: String
    /// Plain TCP, for tests against this iPhone's own loopback only.
    var plainLoopbackForTests = false

    /// The saved Companions the link can use: https, a token, and a saved certificate.
    static func eligible(_ server: SavedWebDAVServer) -> Bool {
        guard server.isCompanion, server.authKind == .token,
              let url = URL(string: server.urlString), url.scheme?.lowercased() == "https",
              url.host?.isEmpty == false,
              let pin = server.pinnedCertSHA256, !pin.isEmpty else { return false }
        return true
    }

    init(host: String, port: UInt16, token: String, pinnedSHA256: String, pcName: String, plainLoopbackForTests: Bool = false) {
        self.host = host
        self.port = port
        self.token = token
        self.pinnedSHA256 = pinnedSHA256.uppercased()
        self.pcName = pcName
        self.plainLoopbackForTests = plainLoopbackForTests
    }

    init?(server: SavedWebDAVServer, token: String) {
        guard Self.eligible(server), let url = URL(string: server.urlString), let host = url.host else { return nil }
        self.init(host: host, port: UInt16(url.port ?? 443), token: token,
                  pinnedSHA256: server.pinnedCertSHA256 ?? "", pcName: server.title)
    }
}

/// This iPhone, as the PC shows it.
struct PhoneWiFiLinkIdentity: Sendable, Equatable {
    var id: String
    var name: String
    var version: String

    @MainActor
    static func current(defaults: UserDefaults = .standard) -> PhoneWiFiLinkIdentity {
        let key = "wifiLinkPhoneID.v1"
        let id: String
        if let saved = defaults.string(forKey: key), !saved.isEmpty {
            id = saved
        } else {
            id = UUID().uuidString
            defaults.set(id, forKey: key)
        }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        return PhoneWiFiLinkIdentity(id: id, name: UIDevice.current.name, version: version)
    }
}

enum PhoneWiFiLinkState: Sendable, Equatable {
    case off
    case connecting
    /// Connections waiting at the PC right now.
    case ready(Int)
    case failed(String)
}

/// Keeps `slots` connections waiting at the PC and serves each one when the PC asks.
final class PhoneWiFiLink: @unchecked Sendable {
    /// Enough waiting connections for a page of photo thumbnails (the PC loads 6 at a time).
    static let defaultSlots = 8

    let target: PhoneWiFiLinkTarget
    private let identity: PhoneWiFiLinkIdentity
    private let localPort: UInt16
    private let slots: Int
    private let onState: @Sendable (PhoneWiFiLinkState) -> Void
    private let queue = DispatchQueue(label: "newexplorer.wifi-link")

    // Touched only on `queue`.
    private var stopped = false
    private var waiting = Set<Int>()
    private var connections: [Int: [NWConnection]] = [:]
    private var nextID = 0
    private var failures = 0
    private var lastState: PhoneWiFiLinkState = .off

    init(target: PhoneWiFiLinkTarget, identity: PhoneWiFiLinkIdentity, localPort: UInt16,
         slots: Int = PhoneWiFiLink.defaultSlots,
         onState: @escaping @Sendable (PhoneWiFiLinkState) -> Void) {
        self.target = target
        self.identity = identity
        self.localPort = localPort
        self.slots = max(1, slots)
        self.onState = onState
    }

    func start() {
        queue.async {
            self.publish(.connecting)
            for lane in 0..<self.slots {
                self.open(lane: lane, after: Double(lane) * 0.1)
            }
        }
    }

    func stop() {
        queue.async {
            self.stopped = true
            for list in self.connections.values { list.forEach { $0.cancel() } }
            self.connections.removeAll()
            self.waiting.removeAll()
            self.lastState = .off
            self.onState(.off)
        }
    }

    // MARK: Request

    /// The request that leaves a connection at the PC. The name is percent-encoded, since it can hold any character.
    static func tunnelRequest(target: PhoneWiFiLinkTarget, identity: PhoneWiFiLinkIdentity) -> Data {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let enc: (String) -> String = { $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? "" }
        let hostHeader = target.host.contains(":") ? "[\(target.host)]:\(target.port)" : "\(target.host):\(target.port)"
        let text = "POST /_nx/v1/phone-tunnel HTTP/1.1\r\n"
            + "Host: \(hostHeader)\r\n"
            + "Authorization: Bearer \(target.token)\r\n"
            + "X-NX-Phone-Id: \(enc(identity.id))\r\n"
            + "X-NX-Phone-Name: \(enc(identity.name))\r\n"
            + "X-NX-Phone-Version: \(enc(identity.version))\r\n"
            + "Content-Length: 0\r\n\r\n"
        return Data(text.utf8)
    }

    /// SHA-256 of a certificate in the "AB:CD:…" form NewExplorer saves.
    static func fingerprint(of der: Data) -> String {
        SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    /// The PC's answer, from its status line: 200 to wait for "G", anything else is an error.
    static func status(ofHead head: Data) -> Int? {
        guard let line = String(data: head.prefix(64), encoding: .utf8)?.split(separator: "\r\n").first else { return nil }
        let parts = line.split(separator: " ")
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/1.") else { return nil }
        return Int(parts[1])
    }

    // MARK: Connections
    //
    // Each of the `slots` lanes keeps one connection waiting at the PC. When the PC uses it, the lane
    // opens the next one at once, and the used connection carries its exchange until it ends.

    private func parameters() -> NWParameters {
        if target.plainLoopbackForTests, target.host == "127.0.0.1" {
            return .tcp
        }
        let tls = NWProtocolTLS.Options()
        let pinned = target.pinnedSHA256
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
            let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate], let leaf = chain.first else {
                complete(false)
                return
            }
            // Only the certificate saved when this PC was added; nothing else is trusted.
            complete(Self.fingerprint(of: SecCertificateCopyData(leaf) as Data) == pinned)
        }, queue)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 8
        return NWParameters(tls: tls, tcp: tcp)
    }

    private func open(lane: Int, after delay: Double) {
        queue.asyncAfter(deadline: .now() + delay) {
            guard !self.stopped, let port = NWEndpoint.Port(rawValue: self.target.port) else { return }
            self.nextID += 1
            let id = self.nextID
            let conn = NWConnection(host: NWEndpoint.Host(self.target.host), port: port, using: self.parameters())
            self.connections[id] = [conn]
            conn.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    conn.send(content: Self.tunnelRequest(target: self.target, identity: self.identity),
                              completion: .contentProcessed { _ in })
                    self.readHead(lane: lane, id: id, conn: conn, head: Data())
                case let .failed(error), let .waiting(error):
                    // .waiting: no route (Wi-Fi off, PC away); try again later instead of waiting forever.
                    // A certificate that doesn't match won't fix itself soon, so that waits longer.
                    var badCertificate = false
                    if case .tls = error { badCertificate = true }
                    self.retry(lane: lane, id: id, reason: Self.describe(error), slow: badCertificate)
                default:
                    break
                }
            }
            conn.start(queue: self.queue)
        }
    }

    private func readHead(lane: Int, id: Int, conn: NWConnection, head: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] data, _, done, error in
            guard let self, !self.stopped else { return }
            var head = head
            if let data { head.append(data) }
            guard let end = head.range(of: Data("\r\n\r\n".utf8)) else {
                if done || error != nil || head.count > 8192 {
                    self.retry(lane: lane, id: id, reason: nil)
                } else {
                    self.readHead(lane: lane, id: id, conn: conn, head: head)
                }
                return
            }
            let code = Self.status(ofHead: head) ?? 0
            guard code == 200 else {
                let reason = code == 401 ? "The PC didn't accept this iPhone's saved token. Add the PC again in NewExplorer."
                    : "NewExplorer Companion on the PC is too old for Wi-Fi browsing. Update it to 1.0.50 or later."
                self.retry(lane: lane, id: id, reason: reason, slow: true)
                return
            }
            self.failures = 0
            self.waiting.insert(id)
            self.publishReady()
            self.waitForGo(lane: lane, id: id, conn: conn, early: Data(head[end.upperBound...]))
        }
    }

    private func waitForGo(lane: Int, id: Int, conn: NWConnection, early: Data) {
        if let first = early.first {
            serve(lane: lane, id: id, tunnel: conn, go: first)
            return
        }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] data, _, _, _ in
            guard let self, !self.stopped else { return }
            guard let first = data?.first else {
                // The PC closed a connection it didn't need (it closes unused ones after a while).
                self.drop(id: id)
                self.open(lane: lane, after: 0.2)
                return
            }
            self.serve(lane: lane, id: id, tunnel: conn, go: first)
        }
    }

    private func serve(lane: Int, id: Int, tunnel: NWConnection, go: UInt8) {
        waiting.remove(id)
        publishReady()
        // The PC always gets a fresh waiting connection.
        open(lane: lane, after: 0)
        guard go == UInt8(ascii: "G"), let port = NWEndpoint.Port(rawValue: localPort) else {
            drop(id: id)
            return
        }
        let local = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        connections[id] = [tunnel, local]
        var answered = false
        local.stateUpdateHandler = { [weak self] state in
            guard let self, !answered else { return }
            switch state {
            case .ready:
                answered = true
                tunnel.send(content: Data("K".utf8), completion: .contentProcessed { _ in })
                self.pipe(id: id, from: tunnel, to: local, endsExchange: false)
                self.pipe(id: id, from: local, to: tunnel, endsExchange: true)
            case .failed, .waiting:
                answered = true
                tunnel.send(content: Data("N".utf8), completion: .contentProcessed { [weak self] _ in self?.drop(id: id) })
            default:
                break
            }
        }
        local.start(queue: queue)
    }

    /// Passes bytes one way. The iPhone's answer ending (`endsExchange`) ends the whole exchange.
    private func pipe(id: Int, from: NWConnection, to: NWConnection, endsExchange: Bool) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, done, error in
            guard let self else { return }
            let over = done || error != nil
            guard let data, !data.isEmpty else {
                if over {
                    self.closeWrite(id: id, to: to, endsExchange: endsExchange || error != nil)
                } else {
                    self.pipe(id: id, from: from, to: to, endsExchange: endsExchange)
                }
                return
            }
            to.send(content: data, completion: .contentProcessed { sendError in
                if sendError != nil {
                    self.drop(id: id)
                } else if over {
                    self.closeWrite(id: id, to: to, endsExchange: endsExchange)
                } else {
                    self.pipe(id: id, from: from, to: to, endsExchange: endsExchange)
                }
            })
        }
    }

    private func closeWrite(id: Int, to: NWConnection, endsExchange: Bool) {
        to.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            if endsExchange { self?.drop(id: id) }
        })
    }

    /// Closes a connection (and its exchange) without opening another.
    private func drop(id: Int) {
        queue.async {
            if self.waiting.remove(id) != nil { self.publishReady() }
            self.connections[id]?.forEach { $0.stateUpdateHandler = nil; $0.cancel() }
            self.connections[id] = nil
        }
    }

    // MARK: State

    private func retry(lane: Int, id: Int, reason: String?, slow: Bool = false) {
        guard !stopped else { return }
        drop(id: id)
        failures += 1
        queue.async {
            if self.waiting.isEmpty {
                self.publish(reason.map { .failed($0) } ?? .connecting)
            }
        }
        let delay = slow ? 30 : min(15, 1.5 * Double(min(failures, 10)))
        open(lane: lane, after: delay)
    }

    private func publishReady() {
        publish(waiting.isEmpty ? .connecting : .ready(waiting.count))
    }

    private func publish(_ state: PhoneWiFiLinkState) {
        guard !stopped, state != lastState else { return }
        // A failure message stays until a connection succeeds.
        if case .failed = lastState, state == .connecting { return }
        lastState = state
        onState(state)
    }

    /// How many connections wait at the PC (for tests).
    func waitingCount() -> Int { queue.sync { waiting.count } }

    static func describe(_ error: NWError) -> String {
        if case .tls = error {
            return "The PC's certificate doesn't match the one saved in NewExplorer, so nothing was sent."
        }
        return "Can't reach the PC over Wi-Fi. Check that both are on the same network and NewExplorer Companion has Share over Wi-Fi on."
    }
}
