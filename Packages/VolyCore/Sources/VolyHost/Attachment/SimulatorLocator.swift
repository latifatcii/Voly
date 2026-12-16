import CoreGraphics
import Foundation

/// Rectangle on screen where the iOS "device screen" is rendered inside
/// a window of Simulator.app or Device Hub. Cocoa bottom-left screen
/// coordinates.
public struct IosScreenBoundsOnScreen: Sendable, Hashable {
    public let frame: CGRect
    public init(frame: CGRect) { self.frame = frame }
}

/// Locates the frontmost window showing a simulator, in Simulator.app or
/// Device Hub. Implementations may be AX-based, process-based, or fake
/// (for tests).
public protocol SimulatorLocator: Sendable {
    /// Returns that window's frame in Cocoa screen coordinates (origin =
    /// bottom-left of primary screen), or nil if neither app is running or
    /// has a window.
    func frontmostSimulatorFrame() -> CGRect?

    /// Returns the iOS screen region inside that window (the area where iOS
    /// actually renders, excluding toolbars, bezel and whatever else the
    /// window shows), in Cocoa bottom-left screen coords. Nil on any lookup
    /// failure, e.g. without the Accessibility permission.
    ///
    /// - Parameter displaySize: the device display's size in any unit, when
    ///   known; its proportions tell the display from what is around it.
    func iosScreenRegionInScreen(displaySize: CGSize?) -> IosScreenBoundsOnScreen?
}

/// Test-friendly stub whose return values can be set directly.
public final class StubSimulatorLocator: SimulatorLocator, @unchecked Sendable {
    public var frame: CGRect?
    public var screenRegion: IosScreenBoundsOnScreen?
    public private(set) var frameCallCount: Int = 0
    public private(set) var regionCallCount: Int = 0

    public init(frame: CGRect? = nil, screenRegion: IosScreenBoundsOnScreen? = nil) {
        self.frame = frame
        self.screenRegion = screenRegion
    }

    public func frontmostSimulatorFrame() -> CGRect? {
        frameCallCount += 1
        return frame
    }

    public func iosScreenRegionInScreen(displaySize: CGSize?) -> IosScreenBoundsOnScreen? {
        regionCallCount += 1
        return screenRegion
    }
}
