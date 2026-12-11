import XCTest
@testable import Newexplorer

// Fix 8 (build 49): one Keychain helper for Windows shares, SFTP and WebDAV.
final class KeychainStoreTests: XCTestCase {
    func testServiceNamesStayTheSameSoSavedPasswordsStillWork() {
        XCTAssertEqual(KeychainStore.windowsShares.service, "Newexplorer.WindowsShare")
        XCTAssertEqual(KeychainStore.sftp.service, "Newexplorer.SFTP")
        XCTAssertEqual(KeychainStore.webDAV.service, "Newexplorer.WebDAV")
    }

    func testSetGetReplaceRemove() throws {
        let store = KeychainStore(service: "Newexplorer.Tests." + UUID().uuidString)
        let account = "fixture"
        defer { store.remove(account: account) }
        guard store.set("first", account: account) else {
            throw XCTSkip("The simulator's Keychain refused the item")
        }
        XCTAssertEqual(store.get(account: account), "first")
        XCTAssertTrue(store.set("second", account: account))
        XCTAssertEqual(store.get(account: account), "second")
        store.remove(account: account)
        XCTAssertNil(store.get(account: account))
    }

    func testServicesAreSeparate() throws {
        let a = KeychainStore(service: "Newexplorer.Tests.A." + UUID().uuidString)
        let b = KeychainStore(service: "Newexplorer.Tests.B." + UUID().uuidString)
        defer { a.remove(account: "same"); b.remove(account: "same") }
        guard a.set("from a", account: "same") else { throw XCTSkip("The simulator's Keychain refused the item") }
        XCTAssertNil(b.get(account: "same"))
    }
}
