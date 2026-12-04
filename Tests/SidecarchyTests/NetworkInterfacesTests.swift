import XCTest
@testable import Sidecarchy

final class NetworkInterfacesTests: XCTestCase {
    func testTailscaleRange() {
        XCTAssertTrue(NetworkInterfaces.isTailscale("100.64.0.1"))
        XCTAssertTrue(NetworkInterfaces.isTailscale("100.127.255.254"))
        XCTAssertFalse(NetworkInterfaces.isTailscale("100.128.0.1"))
        XCTAssertFalse(NetworkInterfaces.isTailscale("100.63.255.255"))
        XCTAssertFalse(NetworkInterfaces.isTailscale("192.168.1.10"))
    }

    func testEnumerationExcludesLoopback() {
        XCTAssertFalse(NetworkInterfaces.ipv4Addresses().contains { $0.address.hasPrefix("127.") })
    }

    func testFingerprintParsingFromUserInput() {
        let b64 = "xqRfj6KFR_jWV771835IYLqcI7eJFiraxeqGyxH7WG0"
        XCTAssertNotNil(SPKIFingerprint(string: "  \(b64)\n"))
        XCTAssertNotNil(SPKIFingerprint(string: b64 + "="))
        XCTAssertNil(SPKIFingerprint(string: "not-a-fingerprint"))
        XCTAssertNil(SPKIFingerprint(string: String(b64.dropLast(2))))
        XCTAssertEqual(SPKIFingerprint(string: b64)?.short, "C6A4-5F8F")
    }
}
