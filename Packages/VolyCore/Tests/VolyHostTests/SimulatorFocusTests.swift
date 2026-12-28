import XCTest
@testable import VolyHost

final class SimulatorFocusTests: XCTestCase {
    private let bounds = CGRect(x: 80, y: 100, width: 420, height: 880)
    private let pro = SimDevice(udid: "83849440-63DF-4F3E-BC96-35CEA80EC01D", name: "iPhone 18 Pro",
                                state: "Booted", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-2")
    private let base = SimDevice(udid: "632761BF-BF60-4E80-BF0B-ED46FB01E141", name: "iPhone 18",
                                 state: "Booted", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-2")

    func testIdenticalWindowBoundsPreferFocusOverAXWindowOrdering() {
        XCTAssertEqual(AXSimulatorLocator.activeWindowIndex(
            frames: [bounds, bounds], frontmost: bounds, focused: 1, main: 0
        ), 1)
        XCTAssertEqual(AXSimulatorLocator.activeWindowIndex(
            frames: [bounds, bounds], frontmost: bounds, focused: nil, main: 1
        ), 1)
    }

    func testOverlappingWindowsWithoutAnyFocusSignalRemainUnresolved() {
        XCTAssertNil(AXSimulatorLocator.activeWindowIndex(
            frames: [bounds, bounds], frontmost: bounds, focused: nil, main: nil
        ))
    }

    func testWindowServerOrderWinsIfFocusIsStaleOrUnavailable() {
        let behind = bounds.offsetBy(dx: 500, dy: 0)
        XCTAssertEqual(AXSimulatorLocator.activeWindowIndex(
            frames: [behind, bounds.offsetBy(dx: 1, dy: -1)], frontmost: bounds, focused: 0, main: 0
        ), 1)
        XCTAssertNil(AXSimulatorLocator.activeWindowIndex(
            frames: [behind, nil], frontmost: bounds, focused: 0, main: 1
        ))
        XCTAssertNil(AXSimulatorLocator.activeWindowIndex(
            frames: [nil], frontmost: nil, focused: 0, main: 0
        ))
    }

    func testSwitchingTwoIdenticallyPlacedHubWindowsUsesOnlyTheWindowInFront() {
        let first = OnScreenWindow(ownerPID: 20, layer: 0, alpha: 1, bounds: bounds, number: 1, title: base.name)
        let second = OnScreenWindow(ownerPID: 20, layer: 0, alpha: 1, bounds: bounds, number: 2, title: pro.name)
        let other = OnScreenWindow(ownerPID: 99, layer: 0, alpha: 1, bounds: bounds, number: 3, title: base.name)
        let emulator = OnScreenWindow(ownerPID: 30, layer: 0, alpha: 1, bounds: bounds, number: 4)
        func focused(_ windows: [OnScreenWindow]) -> DeviceWindowFocus {
            DeviceWindowLocator.focusedDevice(
                among: [base, pro], in: windows, simulatorPIDs: [20], emulatorPIDs: [30]
            ) { _ in
                XCTFail("Known titles and Android or unrelated windows need no AX query")
                return nil
            }
        }
        XCTAssertEqual(focused([other, first, second]), .simulator(base.udid))
        XCTAssertEqual(focused([other, second, first]), .simulator(pro.udid))
        XCTAssertEqual(focused([emulator, second, first]), .android)
        XCTAssertEqual(focused([other]), .none)
    }

    func testHubSelectionCanChangeWithoutWindowMovementAndNeverFallsThroughToOtherWindows() {
        let hub = OnScreenWindow(ownerPID: 20, layer: 0, alpha: 1, bounds: bounds, number: 1, title: "Device Hub")
        let behind = OnScreenWindow(ownerPID: 21, layer: 0, alpha: 1, bounds: bounds, number: 2, title: pro.name)
        func focused(_ labels: [String]) -> DeviceWindowFocus {
            DeviceWindowLocator.focusedDevice(
                among: [pro, base], in: [hub, behind], simulatorPIDs: [20, 21], emulatorPIDs: []
            ) { window in
                XCTAssertEqual(window, hub)
                return SimulatorFocus.udid(among: [pro, base], labels: labels)
            }
        }
        XCTAssertEqual(focused([pro.name]), .simulator(pro.udid))
        XCTAssertEqual(focused([base.name]), .simulator(base.udid))
        XCTAssertEqual(focused([]), .unidentifiedSimulator)
        XCTAssertEqual(focused(["Unrecognized iPhone"]), .unidentifiedSimulator)
    }

    func testFocusWhileSimulatorInventoryIsLoadingStillRecognizesAndroid() {
        let emulator = OnScreenWindow(ownerPID: 30, layer: 0, alpha: 1, bounds: bounds)
        let hub = OnScreenWindow(ownerPID: 20, layer: 0, alpha: 1, bounds: bounds, title: pro.name)
        func focused(_ windows: [OnScreenWindow], simulatorPIDs: Set<pid_t>) -> DeviceWindowFocus {
            DeviceWindowLocator.focusedDevice(
                among: [], in: windows, simulatorPIDs: simulatorPIDs, emulatorPIDs: [30]
            ) { _ in
                XCTFail("AX cannot match a simulator without an inventory")
                return nil
            }
        }
        XCTAssertEqual(focused([emulator], simulatorPIDs: []), .android)
        XCTAssertEqual(focused([hub, emulator], simulatorPIDs: [20]), .unidentifiedSimulator)
        XCTAssertEqual(focused([], simulatorPIDs: [20]), .none)
    }

    func testUnknownTitleWithoutAccessibilityNeverGuessesEvenFromSingleDevice() {
        let hub = OnScreenWindow(ownerPID: 20, layer: 0, alpha: 1, bounds: bounds)
        for stale in [nil, base.udid] {
            let result = DeviceWindowLocator.focusedDevice(
                among: [pro], in: [hub], simulatorPIDs: [20], emulatorPIDs: []
            ) { _ in stale }
            XCTAssertEqual(result, .unidentifiedSimulator)
        }
    }

    func testFocusedIdentityFollowsDeviceTitleWithoutSelectingPrefix() {
        let devices = [base, pro]
        XCTAssertEqual(SimulatorFocus.udid(among: devices, labels: ["iPhone 18 Pro – iOS 27.2"]), pro.udid)
        XCTAssertEqual(SimulatorFocus.udid(among: devices, labels: ["iPhone 18 (iOS 27.2)"]), base.udid)
        XCTAssertEqual(SimulatorFocus.udid(among: devices, labels: ["Device Hub", "iPhone 18 Pro"]), pro.udid)
        XCTAssertNil(SimulatorFocus.udid(among: devices, labels: ["iPhone 18 Pro Max"]))
        XCTAssertNil(SimulatorFocus.udid(among: devices, labels: ["Device Hub"]))
        XCTAssertNil(SimulatorFocus.udid(among: devices, labels: [pro.name, base.name]))
    }

    func testShutDownDeviceAndUnrelatedHostLabelsDoNotStealFocus() {
        let inactive = SimDevice(udid: base.udid, name: pro.name, state: "Shutdown", runtime: pro.runtime)
        XCTAssertEqual(SimulatorFocus.udid(among: [inactive, pro], labels: [pro.name]), pro.udid)
        XCTAssertNil(SimulatorFocus.udid(among: [inactive], labels: [inactive.udid]))
        XCTAssertNil(SimulatorFocus.udid(among: [pro, base], labels: ["Account for iPhone 18 Pro"]))
        XCTAssertEqual(SimulatorFocus.udid(
            among: [pro, base], labels: ["Device Hub — iPhone 18 Pro", "iOS 27.2"]
        ), pro.udid)
    }

    func testIdenticalNamesRequireUniqueIdentifierOrRuntime() {
        let twin = SimDevice(udid: base.udid, name: pro.name, state: "Booted",
                             runtime: "com.apple.CoreSimulator.SimRuntime.iOS-26-2")
        XCTAssertNil(SimulatorFocus.udid(among: [pro, twin], labels: [pro.name]))
        XCTAssertEqual(SimulatorFocus.udid(among: [pro, twin], labels: ["iPhone 18 Pro — iOS 26.2"]), twin.udid)
        XCTAssertEqual(SimulatorFocus.udid(
            among: [pro, twin], labels: ["Device Hub", "device-\(pro.udid.lowercased())"]
        ), pro.udid)
        XCTAssertNil(SimulatorFocus.udid(among: [pro, twin], labels: [pro.udid, twin.udid]))
        XCTAssertNil(SimulatorFocus.udid(among: [pro], labels: ["iPhone 18 Pro — iOS 26.2"]))
    }
}
