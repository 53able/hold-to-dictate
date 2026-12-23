import CryptoKit
import Foundation
import XCTest
@testable import VoiceInputCore

final class UpdateManifestTests: XCTestCase {
    private let key = Curve25519.Signing.PrivateKey()
    private let os = OperatingSystemVersion(majorVersion: 14, minorVersion: 0, patchVersion: 0)

    private func envelope(version: String, bundle: String = "dev.test", minimumOS: String = "14.0.0",
                          tampered: Bool = false) throws -> Data {
        let payload = try JSONSerialization.data(withJSONObject: [
            "version": version, "bundleIdentifier": bundle, "minimumOS": minimumOS,
            "size": 12, "sha256": String(repeating: "a", count: 64),
        ])
        let signature = try key.signature(for: payload)
        return try JSONSerialization.data(withJSONObject: [
            "payload": (tampered ? payload + Data([32]) : payload).base64EncodedString(),
            "signature": signature.base64EncodedString(),
        ])
    }

    private func verify(_ envelope: Data, current: String = "1.9.0") throws -> UpdateManifest? {
        try UpdateManifest.verify(envelope, publicKey: key.publicKey.rawRepresentation,
                                  bundleIdentifier: "dev.test", currentVersion: current, operatingSystem: os)
    }

    func testOnlyNewerCompatibleStableVersionsAreOffered() throws {
        XCTAssertEqual(try verify(envelope(version: "1.10.0"))?.version, "1.10.0")
        XCTAssertNil(try verify(envelope(version: "1.9.0")))
        XCTAssertNil(try verify(envelope(version: "1.8.0")))
        XCTAssertNil(try verify(envelope(version: "1.10.0", minimumOS: "15.0.0")))
        XCTAssertThrowsError(try verify(envelope(version: "1.10.0-beta.1")))
    }

    func testRejectsModifiedPayloadAndDifferentBundle() throws {
        XCTAssertThrowsError(try verify(envelope(version: "1.10.0", tampered: true)))
        XCTAssertThrowsError(try verify(envelope(version: "1.10.0", bundle: "dev.other")))
    }
}
