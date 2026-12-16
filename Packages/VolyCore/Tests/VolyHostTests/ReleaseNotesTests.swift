import XCTest
@testable import VolyHost

final class ReleaseNotesTests: XCTestCase {
    func test_the_section_on_installing_by_hand_is_left_out() {
        let notes = """
            Voly works next to Device Hub.

            ## New: Device Hub

            - Docks beside it.

            ## Install

            1. Download `Voly-1.4.0.dmg` below.
            2. Right-click Voly and choose **Open**.

            ### From a terminal

            ```sh
            xattr -dr com.apple.quarantine /Applications/Voly.app
            ```

            ## Notes

            - Tested on Xcode 27.2.
            """
        XCTAssertEqual(ReleaseNotes.forUpdatingInPlace(notes), """
            Voly works next to Device Hub.

            ## New: Device Hub

            - Docks beside it.

            ## Notes

            - Tested on Xcode 27.2.
            """)
    }

    func test_notes_without_such_a_section_are_kept_whole() {
        let notes = "Fixes a crash.\n\n## Notes\n\nInstalling the agent no longer relaunches the app. #install is not a heading."
        XCTAssertEqual(ReleaseNotes.forUpdatingInPlace(notes), notes)
        XCTAssertEqual(ReleaseNotes.forUpdatingInPlace(""), "")
        XCTAssertEqual(ReleaseNotes.forUpdatingInPlace("\n  Only this.\n\n"), "Only this.")
    }

    func test_an_install_section_at_the_end_takes_everything_under_it() {
        XCTAssertEqual(ReleaseNotes.forUpdatingInPlace("One fix.\n\n## Installation\n\nDrag it.\n\n### Gatekeeper\n\nOpen it."), "One fix.")
    }
}
