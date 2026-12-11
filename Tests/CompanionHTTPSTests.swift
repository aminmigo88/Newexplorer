import XCTest
@testable import Newexplorer

/// Build 49: the Companion answers Wi-Fi requests only over HTTPS, pinned by its SHA-256 fingerprint.
final class CompanionHTTPSTests: XCTestCase {
    private func response(_ status: Int, url: String, companion: Bool) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: url)!, statusCode: status, httpVersion: "HTTP/1.1",
                        headerFields: companion ? ["X-NewExplorer-Companion": "1"] : [:])!
    }

    func testOnlyTheCompanionsRefusalOverPlainHTTPMovesToHTTPS() {
        let http = URL(string: "http://192.168.1.20:8080")!
        let https = URL(string: "https://192.168.1.20:8080")!
        XCTAssertTrue(WebDAVSession.companionWantsHTTPS(response(426, url: "http://192.168.1.20:8080", companion: true), url: http))
        XCTAssertFalse(WebDAVSession.companionWantsHTTPS(response(426, url: "http://192.168.1.20:8080", companion: false), url: http))
        XCTAssertFalse(WebDAVSession.companionWantsHTTPS(response(200, url: "http://192.168.1.20:8080", companion: true), url: http))
        XCTAssertFalse(WebDAVSession.companionWantsHTTPS(response(426, url: "https://192.168.1.20:8080", companion: true), url: https))
    }

    func testHTTPSCompanionAsksToTrustItsCertificateThenConnects() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["NX_WEBDAV_PORT"].flatMap(Int.init),
              let token = env["NX_WEBDAV_TOKEN"], !token.isEmpty else {
            throw XCTSkip("Requires the loopback newexplorer-companion fixture (NX_WEBDAV_PORT / NX_WEBDAV_TOKEN)")
        }
        let url = "https://127.0.0.1:\(port)"

        var challenge: WebDAVCertificateChallenge?
        do {
            _ = try await WebDAVSession.connect(url: url, auth: .token(token))
            XCTFail("A self-signed Companion certificate must be confirmed first")
        } catch let cert as WebDAVCertificateChallenge {
            challenge = cert
        }
        let fingerprint = try XCTUnwrap(challenge?.fingerprint)
        XCTAssertEqual(fingerprint.count, 95, "32 bytes as upper-case hex pairs joined by colons")
        XCTAssertFalse(challenge?.isMismatch ?? true)

        let session = try await WebDAVSession.connect(url: url, auth: .token(token), pinnedCertSHA256: fingerprint)
        defer { session.disconnect() }
        XCTAssertTrue(session.capabilities.isCompanion)
        XCTAssertTrue(session.baseURLString.lowercased().hasPrefix("https://"))

        do {
            _ = try await WebDAVSession.connect(url: url, auth: .token(token),
                                                pinnedCertSHA256: String(repeating: "00:", count: 31) + "00")
            XCTFail("A different pinned fingerprint must be refused")
        } catch let cert as WebDAVCertificateChallenge {
            XCTAssertTrue(cert.isMismatch)
            XCTAssertEqual(cert.fingerprint, fingerprint)
        }
    }
}
