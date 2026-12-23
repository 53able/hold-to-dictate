import CryptoKit
import Foundation
import XCTest
@testable import VoiceInputCore

final class UpdateAcceptanceTests: XCTestCase {
    private let trustedKey = Curve25519.Signing.PrivateKey()

    func testOffersOnlyCompatibleNewerVersions() throws {
        XCTAssertEqual(try verify(signedUpdate(version: "1.10.0"))?.version, "1.10.0")
        XCTAssertNil(try verify(signedUpdate(version: "1.9.0")))
        XCTAssertNil(try verify(signedUpdate(version: "1.8.0")))
        XCTAssertNil(try verify(signedUpdate(version: "1.10.0", minimumOS: "15.0.0")))
    }

    func testRejectsASignedPrerelease() throws {
        let envelope = try signedUpdate(version: "1.10.0-beta.1")

        XCTAssertThrowsError(try verify(envelope)) { error in
            XCTAssertEqual(error as? UpdateManifest.VerificationError, .invalidManifest)
        }
    }

    func testRejectsAWellFormedPayloadChangedAfterSigning() throws {
        let original = try payload(version: "1.10.0")
        let changed = try payload(version: "1.11.0")
        let envelope = try encodeEnvelope(payload: changed, signature: trustedKey.signature(for: original))

        XCTAssertThrowsError(try verify(envelope)) { error in
            XCTAssertEqual(error as? UpdateManifest.VerificationError, .invalidSignature)
        }
    }

    func testRejectsAnUpdateSignedWithAnUntrustedKey() throws {
        let payload = try payload(version: "1.10.0")
        let stranger = Curve25519.Signing.PrivateKey()
        let envelope = try encodeEnvelope(payload: payload, signature: stranger.signature(for: payload))

        XCTAssertThrowsError(try verify(envelope)) { error in
            XCTAssertEqual(error as? UpdateManifest.VerificationError, .invalidSignature)
        }
    }

    func testRejectsATrustedUpdateForAnotherBundle() throws {
        let envelope = try signedUpdate(version: "1.10.0", bundle: "dev.other")

        XCTAssertThrowsError(try verify(envelope)) { error in
            XCTAssertEqual(error as? UpdateManifest.VerificationError, .invalidManifest)
        }
    }

    private func signedUpdate(version: String, bundle: String = "dev.test", minimumOS: String = "14.0.0") throws -> Data {
        let payload = try payload(version: version, bundle: bundle, minimumOS: minimumOS)
        return try encodeEnvelope(payload: payload, signature: trustedKey.signature(for: payload))
    }

    private func payload(version: String, bundle: String = "dev.test", minimumOS: String = "14.0.0") throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "version": version,
            "bundleIdentifier": bundle,
            "minimumOS": minimumOS,
            "size": 12,
            "sha256": String(repeating: "a", count: 64),
        ])
    }

    private func encodeEnvelope(payload: Data, signature: Data) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "payload": payload.base64EncodedString(),
            "signature": signature.base64EncodedString(),
        ])
    }

    private func verify(_ envelope: Data) throws -> UpdateManifest? {
        try UpdateManifest.verify(
            envelope,
            publicKey: trustedKey.publicKey.rawRepresentation,
            bundleIdentifier: "dev.test",
            currentVersion: "1.9.0",
            operatingSystem: OperatingSystemVersion(majorVersion: 14, minorVersion: 0, patchVersion: 0)
        )
    }
}
