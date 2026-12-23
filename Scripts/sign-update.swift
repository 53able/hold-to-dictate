import CryptoKit
import Foundation

enum SigningError: Error { case invalidConfiguration }

guard CommandLine.arguments.count == 5,
      let encoded = ProcessInfo.processInfo.environment["UPDATE_PRIVATE_KEY"],
      let raw = Data(base64Encoded: encoded),
      let expected = ProcessInfo.processInfo.environment["UPDATE_PUBLIC_KEY"]
else { throw SigningError.invalidConfiguration }
let key = try Curve25519.Signing.PrivateKey(rawRepresentation: raw)
guard key.publicKey.rawRepresentation.base64EncodedString() == expected else {
    throw SigningError.invalidConfiguration
}

let url = URL(fileURLWithPath: CommandLine.arguments[1])
let input = try FileHandle(forReadingFrom: url)
defer { try? input.close() }
var hash = SHA256()
var size: Int64 = 0
while let data = try input.read(upToCount: 1024 * 1024), !data.isEmpty {
    size += Int64(data.count)
    hash.update(data: data)
}

struct Manifest: Encodable {
    let version: String
    let bundleIdentifier: String
    let minimumOS = "14.0.0"
    let size: Int64
    let sha256: String
}

struct Envelope: Encodable {
    let payload: Data
    let signature: Data
}

let encoder = JSONEncoder()
encoder.outputFormatting = [.sortedKeys]
let manifest = Manifest(version: CommandLine.arguments[2], bundleIdentifier: CommandLine.arguments[3],
                        size: size, sha256: hash.finalize().map { String(format: "%02x", $0) }.joined())
let payload = try encoder.encode(manifest)
let envelope = Envelope(payload: payload, signature: try key.signature(for: payload))
try encoder.encode(envelope).write(to: URL(fileURLWithPath: CommandLine.arguments[4]), options: .atomic)
