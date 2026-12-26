import CryptoKit
import Foundation
import XCTest
@testable import VoiceInputCore

final class UpdatePromiseTests: XCTestCase {
    private let trustedKey = Curve25519.Signing.PrivateKey()

    // docs/usage.md「アプリ内アップデート」
    func test_互換性のある新しい版だけを提示する() throws {
        XCTAssertEqual(try verify(signedUpdate(version: "1.10.0"))?.version, "1.10.0")
        XCTAssertNil(try verify(signedUpdate(version: "1.9.0")))
        XCTAssertNil(try verify(signedUpdate(version: "1.8.0")))
        XCTAssertNil(try verify(signedUpdate(version: "1.10.0", minimumOS: "15.0.0")))
    }

    // docs/usage.md「既知の制限」署名付き更新の検証
    func test_署名後に改変された更新を拒否する() throws {
        let original = try payload(version: "1.10.0")
        let envelope = try encode(payload: payload(version: "1.11.0"), signature: trustedKey.signature(for: original))

        assertRejected(envelope, as: .invalidSignature)
    }

    // docs/usage.md「既知の制限」署名付き更新の検証
    func test_信頼していない鍵で署名された更新を拒否する() throws {
        let payload = try payload(version: "1.10.0")
        let stranger = Curve25519.Signing.PrivateKey()

        assertRejected(try encode(payload: payload, signature: stranger.signature(for: payload)), as: .invalidSignature)
    }

    // docs/usage.md「アプリ内アップデート」
    func test_別のアプリ向けの更新を拒否する() throws {
        assertRejected(try signedUpdate(version: "1.10.0", bundle: "dev.other"), as: .invalidManifest)
    }

    // docs/usage.md「アプリ内アップデート」
    func test_プレリリース版の更新を拒否する() throws {
        assertRejected(try signedUpdate(version: "1.10.0-beta.1"), as: .invalidManifest)
    }

    private func assertRejected(_ envelope: Data, as expected: UpdateManifest.VerificationError,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try verify(envelope), file: file, line: line) {
            XCTAssertEqual($0 as? UpdateManifest.VerificationError, expected, file: file, line: line)
        }
    }

    private func signedUpdate(version: String, bundle: String = "dev.test", minimumOS: String = "14.0.0") throws -> Data {
        let payload = try payload(version: version, bundle: bundle, minimumOS: minimumOS)
        return try encode(payload: payload, signature: trustedKey.signature(for: payload))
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

    private func encode(payload: Data, signature: Data) throws -> Data {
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
