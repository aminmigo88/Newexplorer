import XCTest
import Security
@testable import Newexplorer

// Fix 8 (build 49): one Keychain helper for Windows shares, SFTP and WebDAV.
final class KeychainStoreTests: XCTestCase {
    func testServiceNamesStayTheSameSoSavedPasswordsStillWork() {
        XCTAssertEqual(KeychainStore.windowsShares.service, "Newexplorer.WindowsShare")
        XCTAssertEqual(KeychainStore.sftp.service, "Newexplorer.SFTP")
        XCTAssertEqual(KeychainStore.webDAV.service, "Newexplorer.WebDAV")
    }

    // The simulator test host has no Keychain access, so these check the keys each secret is stored under.
    func testEachSecretIsKeyedByServiceAndAccount() {
        let item = KeychainStore.sftp.item("fixture")
        XCTAssertEqual(item[kSecClass as String] as? String, kSecClassGenericPassword as String)
        XCTAssertEqual(item[kSecAttrService as String] as? String, "Newexplorer.SFTP")
        XCTAssertEqual(item[kSecAttrAccount as String] as? String, "fixture")
        XCTAssertEqual(item.count, 3, "No extra keys, so items saved by older builds are still found")
    }

    func testServicesAreSeparate() {
        let a = KeychainStore.webDAV.item("same"), b = KeychainStore.windowsShares.item("same")
        XCTAssertNotEqual(a[kSecAttrService as String] as? String, b[kSecAttrService as String] as? String)
    }
}
