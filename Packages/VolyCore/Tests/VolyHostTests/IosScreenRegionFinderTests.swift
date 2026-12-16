import XCTest
@testable import VolyHost

final class IosScreenRegionFinderTests: XCTestCase {
    private typealias Element = AXElementSnapshot

    private func element(
        _ role: String, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ children: [Element] = []
    ) -> Element {
        Element(role: role, frame: CGRect(x: x, y: y, width: w, height: h), children: children)
    }

    /// iPhone 17 Pro: 402 × 874 points.
    private let phone = CGSize(width: 402, height: 874)

    // MARK: Simulator.app — a window holds one device

    /// A device window with its bezel: the display, the hardware buttons
    /// around it, and the app's own elements inside it.
    private var simulatorWindow: Element {
        element("AXWindow", 551, 33, 456, 972, [
            element("AXGroup", 578, 82, 402, 874, [
                element("AXButton", 598, 400, 362, 120),
                element("AXGroup", 578, 82, 402, 874),          // the app's root view, same frame
            ]),
            element("AXButton", 551, 250, 12, 110),             // a volume button
            element("AXToolbar", 551, 33, 456, 28),
        ])
    }

    func test_simulator_window_gives_the_display_not_the_window() {
        let found = IosScreenRegionFinder.displayFrame(inWindow: simulatorWindow, displaySize: phone, kind: .deviceOnly)
        XCTAssertEqual(found, CGRect(x: 578, y: 82, width: 402, height: 874))
    }

    func test_simulator_window_still_works_before_any_app_reported_its_size() {
        let found = IosScreenRegionFinder.displayFrame(inWindow: simulatorWindow, displaySize: nil, kind: .deviceOnly)
        XCTAssertEqual(found, CGRect(x: 578, y: 82, width: 402, height: 874))
    }

    func test_simulator_window_falls_back_to_the_largest_element_when_nothing_has_the_shape() {
        // An iPad app in a window of its own reports that window, not the display.
        let found = IosScreenRegionFinder.displayFrame(
            inWindow: simulatorWindow, displaySize: CGSize(width: 600, height: 500), kind: .deviceOnly)
        XCTAssertEqual(found, CGRect(x: 578, y: 82, width: 402, height: 874))
    }

    // MARK: Device Hub — the display is one thing among several

    /// Where Device Hub draws iPhone 18 Pro (402 × 874) at its default zoom.
    private let hubDisplay = CGRect(x: 1259, y: 388, width: 283, height: 615)

    /// The main window as Device Hub 27.2 reports it, bezels on: the device
    /// list on the left and the display in a detail area that claims the
    /// whole window. `display` nil is a window with no simulator selected.
    private func deviceHubWindow(display: CGRect?) -> Element {
        var detail: [Element] = []
        if let display {
            detail = [
                element("AXGroup", display.minX, display.minY, display.width, display.height, [
                    Element(role: "AXGroup", subrole: "iOSContentGroup", frame: display),
                ]),
                // The running app's elements hang off a second group that has no frame.
                Element(role: "AXGroup", subrole: "iOSContentGroup", frame: nil, children: [
                    element("AXButton", 1276, 450, 118.5, 134.4),
                    element("AXSlider", 1373, 883, 55, 21),
                ]),
                element("AXButton", 1328, 1051, 32, 28),                        // Home
            ]
        }
        return element("AXWindow", 730, 291, 1100, 800, [
            element("AXGroup", 730, 291, 1100, 800, [
                element("AXSplitGroup", 730, 291, 1100, 800, [
                    element("AXGroup", 730, 291, 1100, 800, [
                        element("AXSplitGroup", 730, 291, 1100, 800, [
                            element("AXGroup", 730, 291, 240, 800, [
                                element("AXScrollArea", 730, 389, 240, 702, [
                                    element("AXOutline", 730, 389, 240, 702),   // devices
                                ]),
                            ]),
                            element("AXSplitter", 969, 343, 1, 748),
                            element("AXGroup", 730, 291, 1100, 800, detail),
                        ]),
                    ]),
                    element("AXSplitter", 1829, 343, 1, 748),
                ]),
            ]),
            element("AXToolbar", 730, 291, 1100, 52),
        ])
    }

    /// A device in a window of its own ("Switch to compact window").
    private var deviceHubCompactWindow: Element {
        element("AXWindow", 1112, 308, 337, 745, [
            element("AXGroup", 1112, 308, 337, 745, [
                element("AXGroup", 1139, 373, 283, 615, [
                    Element(role: "AXGroup", subrole: "iOSContentGroup",
                            frame: CGRect(x: 1139, y: 373, width: 283, height: 615)),
                ]),
                Element(role: "AXGroup", subrole: "iOSContentGroup", frame: nil),
                element("AXButton", 1321, 1009, 36, 36),                        // Rotate Left
            ]),
            element("AXToolbar", 1112, 308, 337, 52),
        ])
    }

    func test_device_hub_gives_the_display_among_larger_panels() {
        let found = IosScreenRegionFinder.displayFrame(
            inWindow: deviceHubWindow(display: hubDisplay), displaySize: phone, kind: .deviceAmongOtherContent)
        XCTAssertEqual(found, hubDisplay)
    }

    func test_device_hub_gives_the_display_before_any_app_reported_its_size() {
        let found = IosScreenRegionFinder.displayFrame(
            inWindow: deviceHubWindow(display: hubDisplay), displaySize: nil, kind: .deviceAmongOtherContent)
        XCTAssertEqual(found, hubDisplay)
    }

    func test_device_hub_gives_the_marked_display_whatever_size_the_app_reported() {
        // An app that has not followed a rotation yet, or runs in a window of its own.
        let found = IosScreenRegionFinder.displayFrame(
            inWindow: deviceHubWindow(display: hubDisplay), displaySize: CGSize(width: 874, height: 402),
            kind: .deviceAmongOtherContent)
        XCTAssertEqual(found, hubDisplay)
    }

    func test_device_hub_compact_window_gives_the_display() {
        let found = IosScreenRegionFinder.displayFrame(
            inWindow: deviceHubCompactWindow, displaySize: phone, kind: .deviceAmongOtherContent)
        XCTAssertEqual(found, CGRect(x: 1139, y: 373, width: 283, height: 615))
    }

    func test_device_hub_with_no_display_gives_nothing_rather_than_a_panel() {
        // A physical phone is selected, or no device at all.
        let window = deviceHubWindow(display: nil)
        XCTAssertNil(IosScreenRegionFinder.displayFrame(
            inWindow: window, displaySize: phone, kind: .deviceAmongOtherContent))
        XCTAssertNil(IosScreenRegionFinder.displayFrame(
            inWindow: window, displaySize: nil, kind: .deviceAmongOtherContent))
    }

    // MARK: No mark to go by — the display is known by its shape

    func test_an_unmarked_display_is_found_by_its_shape_not_the_bezel_around_it() {
        // The bezel is the display's shape only roughly: 338 × 698 against 301.5 × 655.5.
        let window = element("AXWindow", 0, 0, 1100, 800, [
            element("AXOutline", 0, 52, 240, 748),
            element("AXGroup", 366, 77, 338, 698, [element("AXGroup", 384, 99, 301.5, 655.5)]),
        ])
        let found = IosScreenRegionFinder.displayFrame(
            inWindow: window, displaySize: phone, kind: .deviceAmongOtherContent)
        XCTAssertEqual(found, CGRect(x: 384, y: 99, width: 301.5, height: 655.5))
    }

    func test_an_unmarked_display_is_followed_when_the_device_rotates() {
        let window = element("AXWindow", 0, 0, 1100, 800, [
            element("AXOutline", 0, 52, 240, 748),
            element("AXGroup", 300, 200, 655.5, 301.5),
        ])
        let found = IosScreenRegionFinder.displayFrame(
            inWindow: window, displaySize: CGSize(width: 874, height: 402), kind: .deviceAmongOtherContent)
        XCTAssertEqual(found, CGRect(x: 300, y: 200, width: 655.5, height: 301.5))
    }

    // MARK: Either

    func test_reading_a_window_stops_at_the_display_toolbars_and_device_lists() {
        // Under the display hangs every element of the running iOS app.
        XCTAssertFalse(IosScreenRegionFinder.isWorthLookingInto(role: "AXGroup", subrole: "iOSContentGroup"))
        XCTAssertFalse(IosScreenRegionFinder.isWorthLookingInto(role: "AXToolbar", subrole: ""))
        XCTAssertFalse(IosScreenRegionFinder.isWorthLookingInto(role: "AXOutline", subrole: ""))
        XCTAssertTrue(IosScreenRegionFinder.isWorthLookingInto(role: "AXGroup", subrole: "AXHostingView"))
        XCTAssertTrue(IosScreenRegionFinder.isWorthLookingInto(role: "AXSplitGroup", subrole: ""))
        XCTAssertTrue(IosScreenRegionFinder.isWorthLookingInto(role: "AXScrollArea", subrole: ""))
    }

    func test_small_elements_of_the_displays_shape_are_not_the_display() {
        let window = element("AXWindow", 0, 0, 1100, 800, [
            element("AXImage", 20, 60, 46, 100),                // a device's picture in the list
            element("AXGroup", 400, 100, 301.5, 655.5),
        ])
        let found = IosScreenRegionFinder.displayFrame(
            inWindow: window, displaySize: phone, kind: .deviceAmongOtherContent)
        XCTAssertEqual(found?.minX, 400)
    }

    func test_an_element_without_a_frame_is_looked_into_not_taken() {
        let window = element("AXWindow", 0, 0, 500, 1000, [
            Element(role: "AXGroup", frame: nil, children: [element("AXGroup", 49, 63, 402, 874)]),
        ])
        let found = IosScreenRegionFinder.displayFrame(inWindow: window, displaySize: phone, kind: .deviceOnly)
        XCTAssertEqual(found, CGRect(x: 49, y: 63, width: 402, height: 874))
    }
}
