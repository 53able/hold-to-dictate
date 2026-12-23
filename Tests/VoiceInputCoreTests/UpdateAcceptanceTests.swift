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

    func testKeepsVerifiedReleaseVersionWhenInstallationIsUnavailable() throws {
        for version in ["1.9.0", "1.8.0"] {
            let release = try assessRelease(signedUpdate(version: version))
            XCTAssertEqual(release.manifest.version, version)
            XCTAssertFalse(release.canInstall)
            XCTAssertFalse(release.requiresNewerOS)
        }

        let incompatible = try assessRelease(signedUpdate(version: "1.10.0", minimumOS: "15.0.0"))
        XCTAssertEqual(incompatible.manifest.version, "1.10.0")
        XCTAssertFalse(incompatible.canInstall)
        XCTAssertTrue(incompatible.requiresNewerOS)

        let compatible = try assessRelease(signedUpdate(version: "1.10.0"))
        XCTAssertEqual(compatible.manifest.version, "1.10.0")
        XCTAssertTrue(compatible.canInstall)
    }

    func testSuccessfulFetchSeparatesPublishedVersionFromEligibility() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SignedReleaseAsset.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        for installed in ["1.9.0", "1.10.0", "1.11.0"] {
            let source = GitHubUpdateSource(publicKey: SignedReleaseAsset.key.publicKey.rawRepresentation,
                                            bundleIdentifier: "dev.test", currentVersion: installed)
            let result = try await source.check(using: session)
            XCTAssertEqual(result.version, "1.10.0")
            XCTAssertEqual(result.candidate?.manifest.version, installed == "1.9.0" ? result.version : nil)
        }
    }

    func testMissingReleaseAssetIsARequestFailure() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MissingReleaseAsset.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let source = GitHubUpdateSource(publicKey: trustedKey.publicKey.rawRepresentation,
                                        bundleIdentifier: "dev.test", currentVersion: "1.9.0")

        do {
            _ = try await source.check(using: session)
            XCTFail("A missing asset has no verified release version")
        } catch GitHubUpdateSource.FetchError.unexpectedResponse {
            // HTTP 404 cannot establish the latest published version.
        }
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

    private func assessRelease(_ envelope: Data) throws -> UpdateManifest.Release {
        try UpdateManifest.assessRelease(
            envelope,
            publicKey: trustedKey.publicKey.rawRepresentation,
            bundleIdentifier: "dev.test",
            currentVersion: "1.9.0",
            operatingSystem: OperatingSystemVersion(majorVersion: 14, minorVersion: 0, patchVersion: 0)
        )
    }
}

private final class MissingReleaseAsset: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class SignedReleaseAsset: URLProtocol {
    static let key = Curve25519.Signing.PrivateKey()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let payload = try JSONSerialization.data(withJSONObject: [
                "version": "1.10.0",
                "bundleIdentifier": "dev.test",
                "minimumOS": "14.0.0",
                "size": 12,
                "sha256": String(repeating: "a", count: 64),
            ])
            let signature = try Self.key.signature(for: payload)
            let data = try JSONSerialization.data(withJSONObject: [
                "payload": payload.base64EncodedString(),
                "signature": signature.base64EncodedString(),
            ])
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
