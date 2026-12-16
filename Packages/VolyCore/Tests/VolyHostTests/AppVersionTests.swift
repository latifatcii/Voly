import XCTest
@testable import VolyHost

final class AppVersionTests: XCTestCase {
    func test_a_tag_and_a_bundle_version_of_the_same_release_are_equal() {
        XCTAssertEqual(AppVersion("v1.3.0"), AppVersion("1.3"))
        XCTAssertEqual(AppVersion("1.3.0"), AppVersion("1.3"))
        XCTAssertEqual(AppVersion(" V2 "), AppVersion("2.0.0"))
        XCTAssertEqual(AppVersion("1.3")?.hashValue, AppVersion("1.3.0")?.hashValue)
    }

    func test_versions_compare_by_number_not_by_text() throws {
        let ordered = ["1.2.1", "1.3", "1.3.1", "1.4", "1.10", "2.0", "10.0"].compactMap(AppVersion.init)
        XCTAssertEqual(ordered.count, 7)
        XCTAssertEqual(ordered, ordered.sorted())
        XCTAssertLessThan(try XCTUnwrap(AppVersion("1.9")), try XCTUnwrap(AppVersion("1.10")))
        XCTAssertFalse(try XCTUnwrap(AppVersion("1.4")) < XCTUnwrap(AppVersion("1.4.0")))
    }

    func test_anything_that_is_not_a_plain_numbered_version_is_not_one() {
        for text in ["", "v", "1.4.0-beta", "1.4b1", "latest", "1..4", "1.4.", "-1.4", "1.2.3.4.5", "１.４", "1.4 rc"] {
            XCTAssertNil(AppVersion(text), text)
        }
    }

    func test_a_version_is_written_the_way_releases_are_named() {
        XCTAssertEqual(AppVersion("1.4")?.description, "1.4.0")
        XCTAssertEqual(AppVersion("v1.4.2")?.description, "1.4.2")
        XCTAssertEqual(AppVersion("2")?.description, "2.0.0")
        XCTAssertEqual(AppVersion("1.4.2.7")?.description, "1.4.2.7")
    }
}
