import XCTest
@testable import Newexplorer

/// Build 51: pairing with the PC by its QR code, and the pairing token typed in any form.
final class Build51Tests: XCTestCase {
    private let fpHex = String(repeating: "ab", count: 32)

    private func link(url: String = "https%3A%2F%2F192.168.1.20%3A8088", token: String = "K7JK-8BAZ-577T",
                      fp: String? = nil, name: String = "DESKTOP%201") -> String {
        "nxcompanion://pair?v=1&url=\(url)&token=\(token)&fp=\(fp ?? fpHex)&name=\(name)"
    }

    func testTheQRCodeFromThePCIsRead() throws {
        let code = try XCTUnwrap(CompanionPairingCode(scanned: link()))
        XCTAssertEqual(code.url, "https://192.168.1.20:8088")
        XCTAssertEqual(code.token, "K7JK-8BAZ-577T")
        XCTAssertEqual(code.pcName, "DESKTOP 1")
        XCTAssertEqual(code.fingerprint.count, 32 * 3 - 1)
        XCTAssertTrue(code.fingerprint.hasPrefix("AB:AB:"))
    }

    func testOtherQRCodesAreRefused() {
        XCTAssertNil(CompanionPairingCode(scanned: "https://example.com/pair?url=x"))
        XCTAssertNil(CompanionPairingCode(scanned: link(url: "http%3A%2F%2F192.168.1.20%3A8088")))
        XCTAssertNil(CompanionPairingCode(scanned: link(fp: "abcd")))
        XCTAssertNil(CompanionPairingCode(scanned: link(token: "")))
    }

    func testTheTokenCanBeTypedInAnyForm() {
        XCTAssertEqual(CompanionPairingCode.normalizedToken("k7jk8baz577t"), "K7JK-8BAZ-577T")
        XCTAssertEqual(CompanionPairingCode.normalizedToken(" k7jk 8baz 577t "), "K7JK-8BAZ-577T")
        XCTAssertEqual(CompanionPairingCode.normalizedToken("K7JK-8BAZ-577T"), "K7JK-8BAZ-577T")
        XCTAssertEqual(CompanionPairingCode.normalizedToken(" my own secret "), "my own secret")
    }
}
