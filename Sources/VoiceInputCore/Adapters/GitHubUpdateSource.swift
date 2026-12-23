import Foundation

struct GitHubUpdateSource {
    private static let manifestURL = URL(
        string: "https://github.com/53able/hold-to-dictate/releases/latest/download/update.json"
    )!

    struct Candidate {
        let manifest: UpdateManifest
        let envelope: Data
    }

    struct CheckResult {
        let version: String
        let candidate: Candidate?
        let requiresNewerOS: Bool
    }

    let publicKey: Data
    let bundleIdentifier: String
    let currentVersion: String

    func check(using session: URLSession = .shared) async throws -> CheckResult {
        // GitHub's latest asset redirect can remain cached across publications.
        var url = Self.manifestURL
        url.append(queryItems: [URLQueryItem(name: "check", value: UUID().uuidString)])
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.timeoutInterval = 20
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse,
              response.url?.scheme == "https" else { throw FetchError.unexpectedResponse }
        guard response.statusCode == 200 else { throw FetchError.unexpectedResponse }

        // The signed envelope contains metadata only. Bound memory use before decoding it.
        let maximumBytes = 16 * 1024
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumBytes else { throw FetchError.oversizedManifest }
            data.append(byte)
        }
        let release = try UpdateManifest.assessRelease(data, publicKey: publicKey, bundleIdentifier: bundleIdentifier,
                                                       currentVersion: currentVersion,
                                                       operatingSystem: ProcessInfo.processInfo.operatingSystemVersion)
        let candidate = release.canInstall ? Candidate(manifest: release.manifest, envelope: data) : nil
        return CheckResult(version: release.manifest.version, candidate: candidate,
                           requiresNewerOS: release.requiresNewerOS)
    }

    enum FetchError: Error {
        case unexpectedResponse
        case oversizedManifest
    }
}
