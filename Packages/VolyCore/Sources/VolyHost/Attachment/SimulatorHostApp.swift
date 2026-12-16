#if canImport(AppKit)
import AppKit
import Foundation

/// The Mac apps that show an iOS simulator's display.
///
/// Through Xcode 26 that is Simulator.app, one window per device. Xcode 27
/// ships Device Hub instead: one window with a device list beside the
/// selected device's display, plus a window of its own for any device the
/// user opens separately. Both can be installed (two Xcodes) and running.
public enum SimulatorHostApp {
    public static let simulatorBundleIdentifier = "com.apple.iphonesimulator"
    public static let deviceHubBundleIdentifier = "com.apple.dt.Devices"

    public static let bundleIdentifiers: Set<String> = [simulatorBundleIdentifier, deviceHubBundleIdentifier]

    public static func isHost(_ app: NSRunningApplication) -> Bool {
        app.bundleIdentifier.map(bundleIdentifiers.contains) ?? false
    }

    /// Every running copy, in no particular order.
    public static func running() -> [NSRunningApplication] {
        bundleIdentifiers.flatMap(NSRunningApplication.runningApplications(withBundleIdentifier:))
            .filter { !$0.isTerminated }
    }

    public static func processIDs() -> Set<pid_t> {
        Set(running().map(\.processIdentifier))
    }
}
#endif
