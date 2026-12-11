import Foundation
import Network
import XCTest
@testable import Newexplorer

/// A loopback TCP listener for tests, with its port once it is ready.
private final class LoopbackListener: @unchecked Sendable {
    let listener: NWListener
    private(set) var port: UInt16 = 0

    init(onConnection: @escaping @Sendable (NWConnection) -> Void) throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
        listener.newConnectionHandler = { conn in
            conn.start(queue: .global())
            onConnection(conn)
        }
    }

    func start() throws {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
        }
        listener.start(queue: .global())
        guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port?.rawValue else {
            throw ExplorerError("listener did not start")
        }
        self.port = port
    }

    deinit { listener.cancel() }
}

private final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

/// Reads until `marker` has arrived.
private func receive(_ conn: NWConnection, until marker: Data, got: Data = Data(), done: @escaping @Sendable (Data) -> Void) {
    conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, complete, error in
        var all = got
        if let data { all.append(data) }
        if all.range(of: marker) != nil || complete || error != nil {
            done(all)
        } else {
            receive(conn, until: marker, got: all, done: done)
        }
    }
}

final class Build50Tests: XCTestCase {
    private let target = PhoneWiFiLinkTarget(host: "192.168.1.20", port: 8088, token: "TOKEN-1",
                                             pinnedSHA256: "ab:cd", pcName: "DESKTOP")
    private let identity = PhoneWiFiLinkIdentity(id: "A1-B2", name: "Amine’s iPhone", version: "1.0.50")

    func testTunnelRequestCarriesTokenAndEncodedPhoneName() throws {
        let text = String(decoding: PhoneWiFiLink.tunnelRequest(target: target, identity: identity), as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("POST /_nx/v1/phone-tunnel HTTP/1.1\r\n"))
        XCTAssertTrue(text.contains("\r\nHost: 192.168.1.20:8088\r\n"))
        XCTAssertTrue(text.contains("\r\nAuthorization: Bearer TOKEN-1\r\n"))
        XCTAssertTrue(text.contains("\r\nX-NX-Phone-Name: Amine%E2%80%99s%20iPhone\r\n"))
        XCTAssertTrue(text.contains("\r\nX-NX-Phone-Version: 1.0.50\r\n"))
        XCTAssertTrue(text.hasSuffix("Content-Length: 0\r\n\r\n"))
        // Header values never hold raw non-ASCII or line breaks.
        XCTAssertTrue(text.unicodeScalars.allSatisfy(\.isASCII))
    }

    func testPinnedFingerprintIsCompareReady() {
        XCTAssertEqual(target.pinnedSHA256, "AB:CD")
        let fp = PhoneWiFiLink.fingerprint(of: Data("cert".utf8))
        XCTAssertEqual(fp.count, 32 * 3 - 1)
        XCTAssertEqual(fp, fp.uppercased())
    }

    func testStatusLineIsRead() {
        XCTAssertEqual(PhoneWiFiLink.status(ofHead: Data("HTTP/1.1 200 OK\r\n\r\n".utf8)), 200)
        XCTAssertEqual(PhoneWiFiLink.status(ofHead: Data("HTTP/1.1 401 Unauthorized\r\n".utf8)), 401)
        XCTAssertNil(PhoneWiFiLink.status(ofHead: Data("garbage".utf8)))
    }

    func testOnlyHTTPSCompanionsWithASavedCertificateCanBeUsed() {
        var server = SavedWebDAVServer(urlString: "https://192.168.1.20:8088", authKind: .token, username: "",
                                       displayName: "DESKTOP", pinnedCertSHA256: "AB:CD", isCompanion: true)
        XCTAssertTrue(PhoneWiFiLinkTarget.eligible(server))
        XCTAssertEqual(PhoneWiFiLinkTarget(server: server, token: "T")?.port, 8088)
        server.pinnedCertSHA256 = nil
        XCTAssertFalse(PhoneWiFiLinkTarget.eligible(server), "no saved certificate")
        let plain = SavedWebDAVServer(urlString: "http://192.168.1.20:8088", authKind: .token, username: "",
                                      pinnedCertSHA256: "AB:CD", isCompanion: true)
        XCTAssertFalse(PhoneWiFiLinkTarget.eligible(plain), "plain http")
        let other = SavedWebDAVServer(urlString: "https://nas.local", authKind: .basic, username: "u",
                                      pinnedCertSHA256: "AB:CD", isCompanion: false)
        XCTAssertFalse(PhoneWiFiLinkTarget.eligible(other), "not a Companion")
    }

    func testThePCReachesThisIPhonesServerThroughAWaitingConnection() throws {
        // This iPhone's own server: answers PING with PONG.
        let phoneServer = try LoopbackListener { conn in
            receive(conn, until: Data("PING".utf8)) { _ in
                conn.send(content: Data("PONG".utf8), contentContext: .finalMessage, isComplete: true,
                          completion: .contentProcessed { _ in })
            }
        }
        try phoneServer.start()

        // The PC: accepts the waiting connections, then uses the first one.
        let answered = expectation(description: "the PC got the iPhone server's answer")
        let checkedRequest = expectation(description: "the request carried the token")
        checkedRequest.assertForOverFulfill = false
        let used = NSLock()
        let usedOne = Box(false)
        let pc = try LoopbackListener { conn in
            receive(conn, until: Data("\r\n\r\n".utf8)) { head in
                let text = String(decoding: head, as: UTF8.self)
                if text.contains("Authorization: Bearer TOKEN-1"), text.contains("X-NX-Phone-Id: A1-B2") {
                    checkedRequest.fulfill()
                }
                conn.send(content: Data("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".utf8), completion: .contentProcessed { _ in })
                let first = used.withLock { () -> Bool in
                    defer { usedOne.value = true }
                    return !usedOne.value
                }
                guard first else { return }
                conn.send(content: Data("G".utf8), completion: .contentProcessed { _ in })
                receive(conn, until: Data("K".utf8)) { k in
                    XCTAssertEqual(k.first, UInt8(ascii: "K"))
                    conn.send(content: Data("PING".utf8), completion: .contentProcessed { _ in })
                    receive(conn, until: Data("PONG".utf8)) { reply in
                        if String(decoding: reply, as: UTF8.self).contains("PONG") { answered.fulfill() }
                    }
                }
            }
        }
        try pc.start()

        var lanTarget = PhoneWiFiLinkTarget(host: "127.0.0.1", port: pc.port, token: "TOKEN-1",
                                            pinnedSHA256: "", pcName: "TEST-PC")
        lanTarget.plainLoopbackForTests = true
        let states = NSLock()
        let seen = Box<[PhoneWiFiLinkState]>([])
        let link = PhoneWiFiLink(target: lanTarget, identity: identity, localPort: phoneServer.port, slots: 2) { state in
            states.withLock { seen.value.append(state) }
        }
        link.start()
        wait(for: [checkedRequest, answered], timeout: 15)
        // The used connection was replaced, so the PC still has one waiting on each lane.
        let deadline = Date().addingTimeInterval(5)
        while link.waitingCount() < 2, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertEqual(link.waitingCount(), 2)
        XCTAssertTrue(states.withLock { seen.value.contains { if case .ready = $0 { return true } else { return false } } })
        link.stop()
    }
}
