#if canImport(AppKit)
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import OSLog

nonisolated(unsafe) private let log = Logger(subsystem: "com.latifatci.Voly", category: "AXSimulatorLocator")

/// Production `SimulatorLocator`.
///
/// Both lookups target the simulator the user is working in — the device
/// window most recently focused, in Simulator.app or in Device Hub — not
/// just any window of theirs.
/// - The window *frame* (for docking) comes from the window server and
///   needs no permission.
/// - The iOS *screen region* inside it (for hover measurement) comes from
///   the Accessibility API and needs Voly to be granted Accessibility in
///   System Settings → Privacy & Security.
public final class AXSimulatorLocator: SimulatorLocator, @unchecked Sendable {
    public init() {}

    /// The app whose device window is in front, with that window when the
    /// window server lists one. Simulator.app and Device Hub can both be
    /// running; the one the user touched last wins.
    private func frontmostHost() -> (app: NSRunningApplication, window: OnScreenWindow?)? {
        let hosts = SimulatorHostApp.running()
        guard !hosts.isEmpty else { return nil }
        let window = SimulatorWindowPicker.frontmostDeviceWindow(
            in: SimulatorWindowPicker.onScreenWindows(),
            simulatorPIDs: Set(hosts.map(\.processIdentifier))
        )
        if let window, let owner = hosts.first(where: { $0.processIdentifier == window.ownerPID }) {
            return (owner, window)
        }
        return (hosts.first(where: \.isActive) ?? hosts[0], nil)
    }

    public func frontmostSimulatorFrame() -> CGRect? {
        guard let (app, frontmost) = frontmostHost() else { return nil }

        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        if let frontmost {
            return SimulatorWindowPicker.cocoaFrame(for: frontmost.bounds, primaryScreenHeight: primaryHeight)
        }

        // Nothing usable from the window server (e.g. an unexpected window
        // layout): fall back to Accessibility, if it is granted.
        let axApp = AXUIElementCreateApplication(app.processIdentifier)

        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement],
              let window = activeWindow(of: axApp, frontmost: nil, among: windows)
        else {
            return nil
        }

        guard let position = axPoint(window, attribute: kAXPositionAttribute),
              let size = axSize(window, attribute: kAXSizeAttribute)
        else {
            return nil
        }

        // AX returns top-left in screen coordinates (inverted Y). Convert to
        // Cocoa bottom-left by subtracting from the primary screen's height.
        let primary = NSScreen.screens.first?.frame ?? .zero
        let cocoaY = primary.height - position.y - size.height

        return CGRect(x: position.x, y: cocoaY, width: size.width, height: size.height)
    }

    /// The apps whose AX tree was already written to the log, once each
    /// per process, for diagnostics.
    nonisolated(unsafe) private static var dumpedTrees: Set<String> = []

    public func iosScreenRegionInScreen(displaySize: CGSize?) -> IosScreenBoundsOnScreen? {
        guard let (app, frontmost) = frontmostHost() else {
            log.info("iosScreenRegionInScreen: neither Simulator nor Device Hub is running")
            return nil
        }

        let axApp = AXUIElementCreateApplication(app.processIdentifier)

        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement]
        else {
            log.info("iosScreenRegionInScreen: AXWindows attribute unavailable (Accessibility denied?)")
            return nil
        }
        guard let window = activeWindow(of: axApp, frontmost: frontmost, among: windows) else {
            log.info("iosScreenRegionInScreen: no usable simulator window (found \(windows.count) window(s))")
            return nil
        }

        guard let windowRect = windowFrameTopLeft(window) else {
            log.info("iosScreenRegionInScreen: no position/size on the window")
            return nil
        }

        // One-shot dump of the AX tree so we can iterate on the heuristic
        // without guessing.
        let bundleID = app.bundleIdentifier ?? "?"
        if Self.dumpedTrees.insert(bundleID).inserted {
            log.notice("=== AX tree dump (\(bundleID, privacy: .public) window \(String(describing: windowRect), privacy: .public)) ===")
            dumpTree(window, depth: 0)
            log.notice("=== end AX tree dump ===")
        }

        let kind: IosScreenRegionFinder.WindowKind =
            bundleID == SimulatorHostApp.deviceHubBundleIdentifier ? .deviceAmongOtherContent : .deviceOnly
        guard let screenRect = IosScreenRegionFinder.displayFrame(
            inWindow: snapshot(of: window, depth: 0), displaySize: displaySize, kind: kind
        ) else {
            log.info("iosScreenRegionInScreen: nothing in the window looks like the device's display")
            return nil
        }

        // AX returns top-left origin; flip to Cocoa bottom-left.
        let primary = NSScreen.screens.first?.frame ?? .zero
        let cocoaY = primary.height - screenRect.origin.y - screenRect.height
        let cocoaRect = CGRect(
            x: screenRect.origin.x,
            y: cocoaY,
            width: screenRect.width,
            height: screenRect.height
        )
        return IosScreenBoundsOnScreen(frame: cocoaRect)
    }

    /// CGWindowName can be unavailable without Screen Recording access.
    /// Use existing Accessibility permission only, never prompt on focus.
    func deviceUDID(for front: OnScreenWindow, among devices: [SimDevice], deviceHub: Bool) -> String? {
        guard AccessibilityTrust.isTrusted(prompt: false) else { return nil }
        let app = AXUIElementCreateApplication(front.ownerPID)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &ref) == .success,
              let windows = ref as? [AXUIElement],
              let window = activeWindow(of: app, frontmost: front, among: windows)
        else { return nil }

        let labels = strings(of: window, attributes: [kAXTitleAttribute, kAXIdentifierAttribute, kAXDescriptionAttribute])
        if let id = SimulatorFocus.udid(among: devices, labels: labels) { return id }
        guard deviceHub else { return nil }
        return SimulatorFocus.udid(among: devices, labels: selectedDeviceLabels(in: window))
    }

    /// The Hub's main window can have a generic title. Only the selected
    /// sidebar row and display wrapper can identify its current device.
    /// Never walk unselected rows or the running app's accessibility tree.
    private func selectedDeviceLabels(in window: AXUIElement) -> [String] {
        var labels = [String]()
        var remaining = 80
        let deadline = ProcessInfo.processInfo.systemUptime + 0.15

        func visit(_ node: AXUIElement, selected: Bool, depth: Int) {
            guard remaining > 0, depth < 16, ProcessInfo.processInfo.systemUptime < deadline else { return }
            remaining -= 1
            let roles = strings(of: node, attributes: [kAXRoleAttribute, kAXSubroleAttribute])
            guard roles.count == 2 else { return }
            let role = roles[0], subrole = roles[1]
            if selected || subrole == IosScreenRegionFinder.displaySubrole {
                labels += strings(of: node, attributes: [
                    kAXTitleAttribute, kAXIdentifierAttribute, kAXDescriptionAttribute, kAXValueAttribute
                ]).filter { !$0.isEmpty }
            }
            guard subrole != IosScreenRegionFinder.displaySubrole else { return }
            let attribute: String
            switch role {
            case kAXOutlineRole, kAXTableRole: attribute = kAXSelectedRowsAttribute
            case kAXListRole: attribute = kAXSelectedChildrenAttribute
            default:
                guard IosScreenRegionFinder.isWorthLookingInto(role: role, subrole: subrole) else { return }
                attribute = kAXChildrenAttribute
            }
            var ref: CFTypeRef?
            guard AXUIElementCopyAttributeValue(node, attribute as CFString, &ref) == .success,
                  let children = ref as? [AXUIElement] else { return }
            for child in children.prefix(remaining) {
                visit(child, selected: selected || attribute != kAXChildrenAttribute, depth: depth + 1)
            }
        }
        visit(window, selected: false, depth: 0)
        return labels
    }

    private func strings(of element: AXUIElement, attributes: [String]) -> [String] {
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, [], &values) == .success,
              let values = values as? [Any] else { return [] }
        return values.map { $0 as? String ?? "" }
    }

    private func dumpTree(_ element: AXUIElement, depth: Int) {
        guard depth < 20 else { return }
        func string(_ attribute: String) -> String {
            var ref: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(element, attribute as CFString, &ref)
            return ref as? String ?? ""
        }
        let role = string(kAXRoleAttribute)
        let subrole = string(kAXSubroleAttribute)
        let axid = string(kAXIdentifierAttribute)
        // What it is called, for telling a device list from a display;
        // never what an app shows inside the display.
        let label = depth < 6 ? [string(kAXTitleAttribute), string(kAXDescriptionAttribute)]
            .filter { !$0.isEmpty }.joined(separator: " / ") : ""

        let pos = axPoint(element, attribute: kAXPositionAttribute)
        let size = axSize(element, attribute: kAXSizeAttribute)
        let indent = String(repeating: "  ", count: depth)
        let sizeStr = size.map { "\(Int($0.width))×\(Int($0.height))" } ?? "--×--"
        let posStr = pos.map { "(\(Int($0.x)),\(Int($0.y)))" } ?? "(?,?)"
        let idStr = axid.isEmpty ? "" : " id=\(axid)"
        let subStr = subrole.isEmpty ? "" : " sub=\(subrole)"
        let labelStr = label.isEmpty ? "" : " “\(label.prefix(60))”"
        log.notice("\(indent, privacy: .public)\(role.isEmpty ? "?" : role, privacy: .public)\(subStr, privacy: .public)\(idStr, privacy: .public)\(labelStr, privacy: .public) \(posStr, privacy: .public) \(sizeStr, privacy: .public)")

        guard IosScreenRegionFinder.isWorthLookingInto(role: role, subrole: subrole) else { return }
        var childrenRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
           let children = childrenRef as? [AXUIElement] {
            for child in children {
                dumpTree(child, depth: depth + 1)
            }
        }
    }

    /// Returns the window's top-left-origin frame in screen coords.
    private func windowFrameTopLeft(_ window: AXUIElement) -> CGRect? {
        guard let pos = axPoint(window, attribute: kAXPositionAttribute),
              let size = axSize(window, attribute: kAXSizeAttribute)
        else { return nil }
        return CGRect(origin: pos, size: size)
    }

    /// The element and everything under it, as `IosScreenRegionFinder` reads it.
    private func snapshot(of element: AXUIElement, depth: Int) -> AXElementSnapshot {
        var roleRef: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)
        var subroleRef: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef)
        var frame: CGRect?
        if let position = axPoint(element, attribute: kAXPositionAttribute),
           let size = axSize(element, attribute: kAXSizeAttribute) {
            frame = CGRect(origin: position, size: size)
        }
        let role = roleRef as? String ?? ""
        let subrole = subroleRef as? String ?? ""
        var children: [AXElementSnapshot] = []
        var childrenRef: CFTypeRef?
        // Every element is a round trip to the other app, and under the
        // display hangs the whole of the running iOS app.
        if depth < 20, IosScreenRegionFinder.isWorthLookingInto(role: role, subrole: subrole),
           AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
           let elements = childrenRef as? [AXUIElement] {
            children = elements.map { snapshot(of: $0, depth: depth + 1) }
        }
        return AXElementSnapshot(role: role, subrole: subrole, frame: frame, children: children)
    }

    /// AXWindows need not be in stacking order. In particular, two compact
    /// Device Hub windows can have identical frames, even on different Spaces.
    private func activeWindow(
        of axApp: AXUIElement, frontmost: OnScreenWindow?, among windows: [AXUIElement]
    ) -> AXUIElement? {
        func index(_ attribute: String) -> Int? {
            var ref: CFTypeRef?
            guard AXUIElementCopyAttributeValue(axApp, attribute as CFString, &ref) == .success,
                  let value = ref, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return windows.firstIndex { CFEqual($0, value) }
        }
        let frames = windows.map { isWindowUsable($0) ? windowFrameTopLeft($0) : nil }
        let selected = Self.activeWindowIndex(
            frames: frames, frontmost: frontmost?.bounds,
            focused: index(kAXFocusedWindowAttribute), main: index(kAXMainWindowAttribute)
        )
        return selected.map { windows[$0] }
    }

    static func activeWindowIndex(frames: [CGRect?], frontmost: CGRect?, focused: Int?, main: Int?) -> Int? {
        func matches(_ index: Int) -> Bool {
            guard frames.indices.contains(index), let frame = frames[index] else { return false }
            guard let frontmost else { return true }
            return abs(frame.minX - frontmost.minX) < 2 && abs(frame.minY - frontmost.minY) < 2
                && abs(frame.width - frontmost.width) < 2 && abs(frame.height - frontmost.height) < 2
        }
        if let focused, matches(focused) { return focused }
        if let main, matches(main) { return main }
        let candidates = frames.indices.filter(matches)
        // If AX gives no focus information, the first of two overlapping
        // windows could be a different device entirely.
        guard frontmost == nil || candidates.count == 1 else { return nil }
        return candidates.first
    }

    private func isWindowUsable(_ window: AXUIElement) -> Bool {
        var minimizedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minimizedRef) == .success,
           let minimized = minimizedRef as? Bool, minimized {
            return false
        }
        return true
    }

    private func axPoint(_ element: AXUIElement, attribute: String) -> CGPoint? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success,
              let value = ref, CFGetTypeID(value) == AXValueGetTypeID()
        else { return nil }
        var point = CGPoint.zero
        AXValueGetValue(value as! AXValue, .cgPoint, &point)
        return point
    }

    private func axSize(_ element: AXUIElement, attribute: String) -> CGSize? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success,
              let value = ref, CFGetTypeID(value) == AXValueGetTypeID()
        else { return nil }
        var size = CGSize.zero
        AXValueGetValue(value as! AXValue, .cgSize, &size)
        return size
    }
}

/// Helper: is the process trusted for Accessibility access?
public enum AccessibilityTrust {
    /// Returns true if trusted. `prompt=true` triggers macOS's "grant access"
    /// dialog the first time.
    public static func isTrusted(prompt: Bool) -> Bool {
        // `kAXTrustedCheckOptionPrompt` is a `var` in the C header and trips
        // Swift 6 strict concurrency. The documented value is stable, so we
        // inline the string literal.
        let key = "AXTrustedCheckOptionPrompt"
        let opts = [key: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }
}
#endif
