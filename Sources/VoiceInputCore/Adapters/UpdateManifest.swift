import CryptoKit
import Foundation

struct UpdateManifest: Decodable {
    struct Envelope: Decodable {
        let payload: Data
        let signature: Data
    }

    let version: String
    let bundleIdentifier: String
    let minimumOS: String
    let size: Int64
    let sha256: String

    var downloadURL: URL {
        URL(string: "https://github.com/53able/hold-to-dictate/releases/download/v\(version)/HoldToDictate-\(version)-macos.dmg")!
    }

    static func verify(_ data: Data, publicKey: Data, bundleIdentifier: String,
                       currentVersion: String, operatingSystem: OperatingSystemVersion) throws -> Self? {
        let release = try assessRelease(data, publicKey: publicKey, bundleIdentifier: bundleIdentifier,
                                        currentVersion: currentVersion, operatingSystem: operatingSystem)
        return release.canInstall ? release.manifest : nil
    }

    struct Release {
        let manifest: UpdateManifest
        let isNewer: Bool
        let requiresNewerOS: Bool

        var canInstall: Bool { isNewer && !requiresNewerOS }
    }

    static func assessRelease(_ data: Data, publicKey: Data, bundleIdentifier: String,
                              currentVersion: String, operatingSystem: OperatingSystemVersion) throws -> Release {
        let decoder = JSONDecoder()
        let envelope = try decoder.decode(Envelope.self, from: data)
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: publicKey)
        guard key.isValidSignature(envelope.signature, for: envelope.payload) else {
            throw VerificationError.invalidSignature
        }

        let manifest = try decoder.decode(Self.self, from: envelope.payload)
        guard manifest.bundleIdentifier == bundleIdentifier,
              let version = components(manifest.version),
              let installed = components(currentVersion),
              let minimumOS = components(manifest.minimumOS),
              manifest.size > 0,
              manifest.sha256.utf8.count == 64,
              manifest.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw VerificationError.invalidManifest
        }

        let system = [operatingSystem.majorVersion, operatingSystem.minorVersion, operatingSystem.patchVersion]
        return Release(manifest: manifest, isNewer: installed.lexicographicallyPrecedes(version),
                       requiresNewerOS: system.lexicographicallyPrecedes(minimumOS))
    }

    private static func components(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let numbers = parts.compactMap { part -> Int? in
            guard let number = Int(part), number >= 0, String(number) == part else { return nil }
            return number
        }
        return numbers.count == 3 ? numbers : nil
    }

    enum VerificationError: Error {
        case invalidSignature
        case invalidManifest
    }
}
