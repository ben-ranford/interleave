import Foundation

struct StableUpdateVersion: Comparable, CustomStringConvertible {
    let major: UInt32
    let minor: UInt32
    let patch: UInt32

    init?(_ value: String) {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ part in
            !part.isEmpty && (part.count == 1 || part.first != "0") &&
                part.utf8.allSatisfy { (48...57).contains($0) }
        }), let major = UInt32(parts[0]), let minor = UInt32(parts[1]), let patch = UInt32(parts[2]) else {
            return nil
        }
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    var description: String { "\(major).\(minor).\(patch)" }

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}

struct UpdateRelease: Equatable {
    static let repository = "https://github.com/ben-ranford/interleave"
    static let endpoint = URL(string: "https://api.github.com/repos/ben-ranford/interleave/releases/latest")!
    static let maxResponseBytes = 512 * 1024

    let version: StableUpdateVersion
    let sha256: String

    init?(version: StableUpdateVersion, sha256: String) {
        guard sha256.utf8.count == 64, sha256.utf8.allSatisfy({
            (48...57).contains($0) || (97...102).contains($0)
        }) else { return nil }
        self.version = version
        self.sha256 = sha256
    }

    var notesURL: URL { URL(string: Self.repository + "/releases/tag/v\(version)")! }
    var downloadURL: URL { URL(string: Self.repository + "/releases/download/v\(version)/" + assetName)! }
    private var assetName: String { "Interleave-\(version)-macOS.zip" }

    static func latest(after current: StableUpdateVersion, data: Data) throws -> Self? {
        guard data.count <= maxResponseBytes else { throw UpdateCheckError.invalidResponse }
        let response: GitHubRelease
        do {
            response = try JSONDecoder().decode(GitHubRelease.self, from: data)
        } catch {
            throw UpdateCheckError.invalidResponse
        }
        guard !response.draft, !response.prerelease, response.tag_name.first == "v",
              let version = StableUpdateVersion(String(response.tag_name.dropFirst())),
              response.html_url == repository + "/releases/tag/v\(version)" else {
            throw UpdateCheckError.invalidResponse
        }
        guard version > current else { return nil }
        let name = "Interleave-\(version)-macOS.zip"
        let assets = response.assets.filter { $0.name == name }
        guard assets.count == 1, let asset = assets.first, asset.state == "uploaded",
              let digest = asset.digest, digest.hasPrefix("sha256:"),
              let release = Self(version: version, sha256: String(digest.dropFirst("sha256:".count))),
              asset.browser_download_url == release.downloadURL.absoluteString else {
            throw UpdateCheckError.archiveUnavailable
        }
        return release
    }

    private struct GitHubRelease: Decodable {
        let draft: Bool
        let prerelease: Bool
        let tag_name: String
        let html_url: String
        let assets: [Asset]
    }

    private struct Asset: Decodable {
        let name: String
        let state: String
        let digest: String?
        let browser_download_url: String
    }
}

enum UpdateCheckError: LocalizedError, Equatable {
    case invalidResponse, archiveUnavailable, requestFailed

    var errorDescription: String? {
        switch self {
        case .invalidResponse: "Interleave couldn’t verify the release information."
        case .archiveUnavailable: "The Mac download isn’t ready. Try again later."
        case .requestFailed: "Interleave couldn’t check for updates. Try again later."
        }
    }
}

enum UpdateReleaseRequest {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    static func data() async throws -> Data {
        var request = URLRequest(url: UpdateRelease.endpoint)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Interleave", forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              response.url == UpdateRelease.endpoint, response.expectedContentLength <= UpdateRelease.maxResponseBytes else {
            throw UpdateCheckError.requestFailed
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < UpdateRelease.maxResponseBytes else { throw UpdateCheckError.invalidResponse }
            data.append(byte)
        }
        return data
    }
}
