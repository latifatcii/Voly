import XCTest
@testable import VolyHost

final class ReleaseFeedTests: XCTestCase {
    private let digest = "8f79853d1d0d4b39722a60e84911d474edd0d546d070370328c460f1bc4576b1"

    /// The fields GitHub's "latest release" carries that Voly reads, with
    /// one asset; `changes` replaces or adds top-level fields.
    private func reply(asset: [String: Any]? = nil, _ changes: [String: Any] = [:]) -> Data {
        var asset = asset ?? [
            "name": "Voly-1.4.0.dmg", "size": 4_773_054, "state": "uploaded",
            "content_type": "application/x-apple-diskimage", "digest": "sha256:\(digest)",
            "browser_download_url": "https://github.com/example/Voly/releases/download/v1.4.0/Voly-1.4.0.dmg",
        ]
        asset["id"] = 1
        var release: [String: Any] = [
            "tag_name": "v1.4.0", "name": "Voly 1.4.0", "draft": false, "prerelease": false,
            "html_url": "https://github.com/example/Voly/releases/tag/v1.4.0",
            "body": "Device Hub.\n\n## Install\n…", "assets": [asset],
        ]
        release.merge(changes) { _, new in new }
        return try! JSONSerialization.data(withJSONObject: release)
    }

    func test_the_latest_release_is_read_with_its_disk_image() throws {
        let release = try ReleaseFeed.release(fromLatestReleaseJSON: reply())
        XCTAssertEqual(release.version, AppVersion("1.4"))
        XCTAssertEqual(release.notes, "Device Hub.\n\n## Install\n…")
        XCTAssertEqual(release.page.absoluteString, "https://github.com/example/Voly/releases/tag/v1.4.0")
        XCTAssertEqual(release.download, AvailableRelease.Download(
            url: URL(string: "https://github.com/example/Voly/releases/download/v1.4.0/Voly-1.4.0.dmg")!,
            name: "Voly-1.4.0.dmg", size: 4_773_054, sha256: digest))
    }

    func test_where_to_ask() {
        XCTAssertEqual(
            ReleaseFeed.latestReleaseURL(owner: "example", repository: "Voly").absoluteString,
            "https://api.github.com/repos/example/Voly/releases/latest")
    }

    func test_a_draft_or_a_pre_release_is_not_offered() {
        for field in ["draft", "prerelease"] {
            XCTAssertThrowsError(try ReleaseFeed.release(fromLatestReleaseJSON: reply([field: true]))) {
                XCTAssertEqual($0 as? ReleaseFeed.Failure, .notAPublishedRelease)
            }
        }
    }

    func test_a_release_whose_tag_is_not_a_version_is_not_offered() {
        XCTAssertThrowsError(try ReleaseFeed.release(fromLatestReleaseJSON: reply(["tag_name": "nightly"]))) {
            XCTAssertEqual($0 as? ReleaseFeed.Failure, .unreadableVersion("nightly"))
        }
    }

    func test_a_release_without_a_disk_image_has_a_page_but_nothing_to_install() throws {
        let source: [String: Any] = [
            "name": "Source.zip", "size": 10, "state": "uploaded",
            "browser_download_url": "https://github.com/example/Voly/releases/download/v1.4.0/Source.zip",
        ]
        XCTAssertNil(try ReleaseFeed.release(fromLatestReleaseJSON: reply(asset: source)).download)
        XCTAssertNil(try ReleaseFeed.release(fromLatestReleaseJSON: reply(["assets": [[String: Any]]()])).download)
    }

    func test_a_disk_image_still_uploading_or_served_from_elsewhere_is_not_installed() throws {
        var asset: [String: Any] = [
            "name": "Voly-1.4.0.dmg", "size": 100, "state": "starter",
            "browser_download_url": "https://github.com/example/Voly/releases/download/v1.4.0/Voly-1.4.0.dmg",
        ]
        XCTAssertNil(try ReleaseFeed.release(fromLatestReleaseJSON: reply(asset: asset)).download)
        asset["state"] = "uploaded"
        for location in ["http://github.com/example/Voly/x.dmg", "https://example.com/Voly.dmg", "file:///tmp/Voly.dmg"] {
            asset["browser_download_url"] = location
            XCTAssertNil(try ReleaseFeed.release(fromLatestReleaseJSON: reply(asset: asset)).download, location)
        }
    }

    func test_a_digest_that_is_not_a_sha256_is_left_out_not_trusted() throws {
        for digest in ["md5:0123", "sha256:xyz", "sha256:" + String(repeating: "a", count: 63)] {
            let asset: [String: Any] = [
                "name": "Voly-1.4.0.dmg", "size": 100, "state": "uploaded", "digest": digest,
                "browser_download_url": "https://github.com/example/Voly/releases/download/v1.4.0/Voly-1.4.0.dmg",
            ]
            let download = try XCTUnwrap(ReleaseFeed.release(fromLatestReleaseJSON: reply(asset: asset)).download)
            XCTAssertNil(download.sha256, digest)
        }
    }

    func test_a_release_page_anywhere_but_github_is_refused() {
        XCTAssertThrowsError(try ReleaseFeed.release(
            fromLatestReleaseJSON: reply(["html_url": "https://github.com.example.org/Voly"])))
    }

    func test_an_answer_that_is_not_a_release_is_an_error() {
        for text in ["", "[]", "{\"message\":\"Not Found\"}", "<html>rate limited</html>"] {
            XCTAssertThrowsError(try ReleaseFeed.release(fromLatestReleaseJSON: Data(text.utf8)), text) {
                XCTAssertEqual($0 as? ReleaseFeed.Failure, .unreadable)
            }
        }
    }

    func test_a_download_may_only_come_from_github_over_https() {
        for allowed in [
            "https://github.com/example/Voly/releases/download/v1.4.0/Voly-1.4.0.dmg",
            "https://release-assets.githubusercontent.com/github-production-release-asset/1/2?sig=3",
            "https://objects.githubusercontent.com/x",
        ] {
            XCTAssertTrue(ReleaseFeed.isAllowedDownloadLocation(URL(string: allowed)!), allowed)
        }
        for refused in [
            "http://github.com/example/Voly.dmg", "https://githubusercontent.com.example.org/x",
            "https://notgithub.com/x", "https://example.org/github.com/x", "file:///tmp/Voly.dmg",
        ] {
            XCTAssertFalse(ReleaseFeed.isAllowedDownloadLocation(URL(string: refused)!), refused)
        }
    }
}
