import Foundation

struct GitHubUpdateSource {
    private static let manifestURL = URL(
        string: "https://github.com/53able/hold-to-dictate/releases/latest/download/update.json"
    )!

    struct Candidate {
        let manifest: UpdateManifest
        let envelope: Data
    }

    let publicKey: Data
    let bundleIdentifier: String
    let currentVersion: String

    func check(using session: URLSession = .shared) async throws -> Candidate? {
        // GitHub's latest asset redirect can remain cached across publications.
        var url = Self.manifestURL
        url.append(queryItems: [URLQueryItem(name: "check", value: UUID().uuidString)])
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.timeoutInterval = 20
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse,
              response.url?.scheme == "https" else { throw FetchError.unexpectedResponse }
        if response.statusCode == 404 { return nil }
        guard response.statusCode == 200 else { throw FetchError.unexpectedResponse }

        // The signed envelope contains metadata only. Bound memory use before decoding it.
        let maximumBytes = 16 * 1024
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumBytes else { throw FetchError.oversizedManifest }
            data.append(byte)
        }
        guard let manifest = try UpdateManifest.verify(data, publicKey: publicKey, bundleIdentifier: bundleIdentifier,
                                         currentVersion: currentVersion,
                                         operatingSystem: ProcessInfo.processInfo.operatingSystemVersion) else { return nil }
        return Candidate(manifest: manifest, envelope: data)
    }

    enum FetchError: Error {
        case unexpectedResponse
        case oversizedManifest
    }
}
