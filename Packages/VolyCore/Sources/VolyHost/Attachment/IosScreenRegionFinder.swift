import CoreGraphics
import Foundation

/// An Accessibility element, reduced to what finding a device's display
/// among a window's contents needs. Frames use Accessibility's coordinates:
/// origin at the top left of the primary display, y growing downwards.
public struct AXElementSnapshot: Equatable, Sendable {
    public var role: String
    public var subrole: String
    public var frame: CGRect?
    public var children: [AXElementSnapshot]

    public init(role: String, subrole: String = "", frame: CGRect?, children: [AXElementSnapshot] = []) {
        self.role = role
        self.subrole = subrole
        self.frame = frame
        self.children = children
    }
}

/// Finds where iOS is drawn inside a window of Simulator.app or Device Hub.
///
/// Device Hub marks the display: a group of subrole `iOSContentGroup`,
/// the size of the display as drawn, in its main window (beside the device
/// list and the inspector) and in a device's compact window alike, bezel or
/// no bezel. Where nothing is marked, the display is recognised by its
/// shape: the largest element with the display's own proportions, which
/// leaves out a bezel, the display's shape only roughly.
public enum IosScreenRegionFinder {
    /// What the window holds besides the display.
    public enum WindowKind: Sendable {
        /// One device and its bezel: a Simulator.app window. Without the
        /// display's proportions to go by, the largest element is the display.
        case deviceOnly
        /// The display among lists and panels of at least its size: Device
        /// Hub. Should the mark ever be missing, only an element with the
        /// display's proportions will do.
        case deviceAmongOtherContent
    }

    /// Nothing smaller is a display; buttons and labels are.
    static let minimumSide: CGFloat = 100
    /// How far an element's proportions may be from the display's. Wide
    /// enough for a display scaled down to a few hundred whole points,
    /// narrow enough to tell a display from the bezel around it.
    static let proportionTolerance: CGFloat = 0.015

    /// - Parameters:
    ///   - window: the window's element, with everything under it.
    ///   - displaySize: the display's size in any unit; only its proportions
    ///     count. Nil when no app has told Voly yet.
    public static func displayFrame(
        inWindow window: AXElementSnapshot, displaySize: CGSize?, kind: WindowKind
    ) -> CGRect? {
        guard let windowFrame = window.frame else { return nil }
        var marked: [CGRect] = []
        var candidates: [CGRect] = []
        collect(window, isWindow: true, windowFrame: windowFrame, depth: 0, marked: &marked, into: &candidates)
        if let display = largest(marked) { return display }

        if let displaySize, displaySize.width > 0, displaySize.height > 0 {
            let wanted = displaySize.width / displaySize.height
            let matching = candidates.filter { abs($0.width / $0.height - wanted) <= wanted * proportionTolerance }
            if let display = largest(matching) { return display }
        }
        switch kind {
        case .deviceOnly: return largest(candidates)
        case .deviceAmongOtherContent: return nil
        }
    }

    private static func largest(_ frames: [CGRect]) -> CGRect? {
        // The first of equals: an element's own frame before a child's that fills it.
        var best: CGRect?
        for frame in frames where best == nil || frame.width * frame.height > best!.width * best!.height {
            best = frame
        }
        return best
    }

    /// The subrole Device Hub gives the element iOS is drawn in.
    static let displaySubrole = "iOSContentGroup"

    private static let chromeRoles: Set<String> = ["AXToolbar", "AXButton", "AXMenuBar", "AXStaticText"]
    /// Lists of devices; a display is never a row of one.
    private static let listRoles: Set<String> = ["AXOutline", "AXTable", "AXList"]

    /// Whether a display could be among an element's descendants. Reading a
    /// window element by element is slow, and under the display Device Hub
    /// and Simulator.app hang every element of the running iOS app; whoever
    /// reads the window for `displayFrame` stops where this says no.
    public static func isWorthLookingInto(role: String, subrole: String) -> Bool {
        subrole != displaySubrole && !chromeRoles.contains(role) && !listRoles.contains(role)
    }

    private static func collect(
        _ element: AXElementSnapshot, isWindow: Bool, windowFrame: CGRect, depth: Int,
        marked: inout [CGRect], into candidates: inout [CGRect]
    ) {
        guard depth < 20 else { return }
        // Device Hub has a second group of this subrole with no frame, holding
        // the app's own elements; only the one with a frame is the display.
        if element.subrole == displaySubrole, let frame = element.frame,
           frame.width > minimumSide, frame.height > minimumSide {
            marked.append(frame)
        }
        if !isWindow, !chromeRoles.contains(element.role), let frame = element.frame,
           frame.width > minimumSide, frame.height > minimumSide,
           // Inside the window, and not just the window's own content area again.
           windowFrame.contains(frame), frame.size != windowFrame.size {
            candidates.append(frame)
        }
        guard isWindow || isWorthLookingInto(role: element.role, subrole: element.subrole) else { return }
        for child in element.children {
            collect(
                child, isWindow: false, windowFrame: windowFrame, depth: depth + 1,
                marked: &marked, into: &candidates)
        }
    }
}
