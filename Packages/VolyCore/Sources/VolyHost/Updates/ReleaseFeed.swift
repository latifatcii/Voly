import Foundation

/// A published release of Voly, as much of it as updating needs.
public struct AvailableRelease: Equatable, Sendable {
    public struct Download: Equatable, Sendable {
        public let url: URL
        public let name: String
        public let size: Int
        /// Lowercase hex, when the host publishes one for the file.
        public let sha256: String?

        public init(url: URL, name: String, size: Int, sha256: String?) {
            self.url = url
            self.name = name
            self.size = size
            self.sha256 = sha256
        }
    }

    public let version: AppVersion
    /// The release's notes, as written (Markdown).
    public let notes: String
    /// The release's page, for reading about it or downloading by hand.
    public let page: URL
    /// The disk image to install from; nil when the release carries none.
    public let download: Download?

    public init(version: AppVersion, notes: String, page: URL, download: Download?) {
        self.version = version
        self.notes = notes
        self.page = page
        self.download = download
    }
}

/// Reads what GitHub says the latest release of a repository is.
///
/// Nothing here trusts the reply further than it must: the release has to
/// be a published, plainly numbered one, and its links have to be https
/// links to GitHub, since one of them is downloaded and installed.
public enum ReleaseFeed {
    public enum Failure: Error, Equatable, LocalizedError {
        case unreadable
        case notAPublishedRelease
        case unreadableVersion(String)

        public var errorDescription: String? {
            switch self {
            case .unreadable: "GitHub's answer could not be read."
            case .notAPublishedRelease: "The latest release is not published yet."
            case .unreadableVersion(let tag): "The latest release has a version Voly cannot read (\(tag))."
            }
        }
    }

    /// GitHub's "latest release": the newest one that is neither a draft
    /// nor a pre-release.
    public static func latestReleaseURL(owner: String, repository: String) -> URL {
        URL(string: "https://api.github.com/repos/\(owner)/\(repository)/releases/latest")!
    }

    public static func release(fromLatestReleaseJSON data: Data) throws -> AvailableRelease {
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else { throw Failure.unreadable }
        guard reply.draft != true, reply.prerelease != true else { throw Failure.notAPublishedRelease }
        guard let version = AppVersion(reply.tag_name) else { throw Failure.unreadableVersion(reply.tag_name) }
        guard let page = URL(string: reply.html_url), isGitHub(page) else { throw Failure.unreadable }

        let images = (reply.assets ?? []).compactMap { asset -> AvailableRelease.Download? in
            guard asset.name.lowercased().hasSuffix(".dmg"), asset.state ?? "uploaded" == "uploaded",
                  asset.size > 0, let url = URL(string: asset.browser_download_url), isGitHub(url)
            else { return nil }
            return AvailableRelease.Download(url: url, name: asset.name, size: asset.size, sha256: sha256(asset.digest))
        }
        return AvailableRelease(version: version, notes: reply.body ?? "", page: page, download: images.first)
    }

    /// Whether a download may be fetched from, or redirected to, `url`:
    /// https, and GitHub or the hosts it serves release files from.
    public static func isAllowedDownloadLocation(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return false }
        return host == "github.com" || host.hasSuffix(".github.com") || host.hasSuffix(".githubusercontent.com")
    }

    private static func isGitHub(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.lowercased() == "github.com"
    }

    /// `sha256:<64 hex digits>`, the form GitHub gives an asset's digest in.
    private static func sha256(_ digest: String?) -> String? {
        guard let digest, digest.lowercased().hasPrefix("sha256:") else { return nil }
        let hex = digest.dropFirst("sha256:".count).lowercased()
        guard hex.count == 64, hex.allSatisfy(\.isHexDigit) else { return nil }
        return hex
    }

    private struct Reply: Decodable {
        let tag_name: String
        let html_url: String
        let body: String?
        let draft: Bool?
        let prerelease: Bool?
        let assets: [Asset]?

        struct Asset: Decodable {
            let name: String
            let size: Int
            let browser_download_url: String
            let digest: String?
            let state: String?
        }
    }
}
