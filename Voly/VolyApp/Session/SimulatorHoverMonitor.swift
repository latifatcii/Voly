import AppKit
import Foundation
import Observation
import OSLog
import VolyCodables
import VolyHost
import VolyModels

nonisolated(unsafe) private let log = Logger(subsystem: "com.latifatci.Voly", category: "SimulatorHoverMonitor")

/// Captures Mac mouse-move events globally (while the iOS Simulator or
/// Device Hub is frontmost) and turns them into iOS-scene hover targets.
/// Written to `session.measurement.hoverID`.
///
/// This exists because `UIHoverGestureRecognizer` and `UIPointerInteraction`
/// do NOT fire in iPhone iOS Simulator — pointer events are only delivered
/// to iPad targets. The Mac-side monitor works for every target.
@MainActor
@Observable
final class SimulatorHoverMonitor {
    weak var session: InspectorSession?

    private let locator: SimulatorLocator
    /// Android emulators: their display is found from the window alone.
    private let emulators = DeviceWindowLocator()
    private var eventMonitor: Any?
    private var throttleTask: Task<Void, Never>?
    private var pendingLocation: NSPoint?
    private var cachedRegion: Region?
    private var regionRefreshTask: Task<Void, Never>?
    /// The agent may already have drawn guides before it replies.
    private var hoverAnchor: ObjectID?
    /// Reset on every Voly launch. We prompt at most once per session — if the
    /// user dismisses the dialog we don't re-spam them when they toggle Pick
    /// again, but we still guide them the first time hover is needed after a
    /// fresh install where TCC hasn't been granted yet.
    private var hasPromptedThisSession = false

    init(locator: SimulatorLocator = AXSimulatorLocator()) {
        self.locator = locator
    }

    /// Called by `InspectorSession.enterPickMode`. Returns false if
    /// Accessibility permission is not granted; the caller should silently
    /// proceed with click-only pick (no hover measurement).
    ///
    /// - Parameter announceIfUntrusted: explain the missing permission (and
    ///   prompt once per session). Off when pick mode starts by itself, so
    ///   merely showing Voly never nags about a permission that only hover
    ///   measurement needs.
    func start(announceIfUntrusted: Bool = true) -> Bool {
        // Only an iOS simulator's screen needs Accessibility to be found.
        // An emulator's doesn't, and which app is being inspected can
        // change while pick mode is on: without the permission the monitor
        // still runs, for Android alone.
        let trusted = AccessibilityTrust.isTrusted(prompt: false)
        if !trusted, session?.isActiveAgentAndroid != true {
            log.error("start: Accessibility not trusted — cannot find the Simulator's screen")
            if announceIfUntrusted {
                session?.lastError = "Voly needs Accessibility to track the cursor for live measurements. Grant Voly in System Settings → Privacy & Security → Accessibility, then restart Voly. Clicks still work without it."
                if !hasPromptedThisSession {
                    hasPromptedThisSession = true
                    // `prompt: true` shows the system dialog + deep-links into
                    // Privacy settings. One nudge per session keeps it helpful
                    // without being spammy if the grant isn't sticking.
                    _ = AccessibilityTrust.isTrusted(prompt: true)
                }
            }
        }
        guard regionRefreshTask == nil else { return trusted }
        refreshRegion()
        startRegionRefreshLoop()
        installMonitor()
        log.notice("start: monitor installed, region=\(String(describing: self.cachedRegion?.screenFrame), privacy: .public)")
        return trusted || session?.isActiveAgentAndroid == true
    }

    func stop() {
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        eventMonitor = nil
        regionRefreshTask?.cancel()
        regionRefreshTask = nil
        invalidateRegion()
        session?.measurement.hoverID = nil
        log.notice("stop: monitor removed")
    }

    /// Object IDs and display geometry belong to one connection. The
    /// session clears that agent's overlays separately when switching.
    func invalidateRegion() {
        cachedRegion = nil
        cancelHover()
    }

    private func cancelHover() {
        throttleTask?.cancel()
        throttleTask = nil
        pendingLocation = nil
        hoverAnchor = nil
    }

    private func leaveDisplay() {
        guard hoverAnchor != nil || throttleTask != nil else { return }
        let needsClear = hoverAnchor != nil
        cancelHover()
        if needsClear { session?.clearHoverMeasurement() }
    }

    // MARK: - Region

    private struct Region: Equatable {
        let screenFrame: CGRect   // Cocoa bottom-left, where iOS is rendered on screen
        let iosPointSize: CGSize  // e.g. 393 × 852
        let sceneID: ObjectID
    }

    private func refreshRegion() {
        guard let session, session.canMeasureHover,
              let firstScene = session.state.hierarchy?.scenes.first,
              let firstWindow = firstScene.windowsInline.first
        else {
            leaveDisplay()
            cachedRegion = nil
            return
        }
        let pointSize = (firstWindow.windowFrame ?? firstWindow.frame).cg.size
        let screenFrame: CGRect?
        if session.isActiveAgentAndroid {
            // The app's window is the whole display, in dp; the emulator
            // shows the display under its title bar.
            screenFrame = emulators.androidDisplayFrame(displaySize: pointSize, cursor: currentLocation())
        } else if AccessibilityTrust.isTrusted(prompt: false) {
            screenFrame = locator.iosScreenRegionInScreen(displaySize: pointSize)?.frame
        } else {
            screenFrame = nil
        }
        guard let screenFrame, !screenFrame.isEmpty else {
            if cachedRegion != nil { log.info("refreshRegion: the device's screen was not found on this Mac's screen") }
            leaveDisplay()
            cachedRegion = nil
            return
        }
        let newRegion = Region(
            screenFrame: screenFrame,
            iosPointSize: pointSize,
            sceneID: firstScene.id
        )
        if cachedRegion != newRegion {
            leaveDisplay()
            cachedRegion = newRegion
            log.notice("refreshRegion: screen=\(String(describing: newRegion.screenFrame), privacy: .public) pt=\(String(describing: newRegion.iosPointSize), privacy: .public) scene=\(newRegion.sceneID)")
            // A move during a focus switch may have preceded this region.
            if session.state.selectedViewID != nil { pointerMoved() }
        } else if let hoverAnchor,
                  hoverAnchor != session.state.selectedViewID || !screenFrame.contains(currentLocation()) {
            // The global monitor doesn't receive moves over Voly's own window.
            leaveDisplay()
        }
    }

    private func startRegionRefreshLoop() {
        regionRefreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if Task.isCancelled { return }
                self?.refreshRegion()
                #if DEBUG
                // A scripted run has no hand on the mouse.
                if let self, ScriptedRun.hoverLocation != nil {
                    self.pointerMoved()
                }
                #endif
            }
        }
    }

    // MARK: - Monitor

    /// Where the pointer is, in Cocoa screen coordinates.
    private func currentLocation() -> NSPoint {
        #if DEBUG
        if let scripted = ScriptedRun.hoverLocation { return scripted }
        #endif
        return NSEvent.mouseLocation
    }

    private func installMonitor() {
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pointerMoved()
            }
        }
        if eventMonitor == nil {
            log.error("installMonitor: NSEvent.addGlobalMonitorForEvents returned nil (Accessibility permission denied?)")
        } else {
            log.notice("installMonitor: NSEvent monitor installed")
        }
    }

    private func pointerMoved() {
        guard regionRefreshTask != nil, session?.canMeasureHover == true else { return }
        let location = currentLocation()
        guard cachedRegion?.screenFrame.contains(location) == true else {
            leaveDisplay()
            return
        }
        pendingLocation = location
        guard throttleTask == nil else { return }
        // Coalesce while the response is outstanding too. A slow agent
        // must never build up a queue of obsolete hit tests.
        throttleTask = Task { @MainActor [weak self] in
            while let self {
                do { try await Task.sleep(for: .milliseconds(33)) } catch { return }
                guard !Task.isCancelled else { return }
                await self.emitHover()
                // stop(), leaveDisplay() or a switch may already have
                // installed another task. Don't clear its handle.
                guard !Task.isCancelled else { return }
                if self.pendingLocation == nil {
                    self.throttleTask = nil
                    return
                }
            }
        }
    }

    private var emitCount: Int = 0

    private func emitHover() async {
        guard let loc = pendingLocation else { return }
        pendingLocation = nil
        guard let session, session.canMeasureHover,
              let anchor = session.state.selectedViewID,
              let region = cachedRegion, region.screenFrame.contains(loc)
        else {
            leaveDisplay()
            return
        }
        let relX = loc.x - region.screenFrame.minX
        let relY = region.screenFrame.maxY - loc.y
        let scaleX = region.iosPointSize.width  / region.screenFrame.width
        let scaleY = region.iosPointSize.height / region.screenFrame.height
        let iosPoint = CGPoint(x: relX * scaleX, y: relY * scaleY)

        // Live end-to-end measurement on the agent. Bypasses client-side
        // FrameMeasurement + snapshot frames (stale / wrong for views in
        // reused collection cells, orthogonal scroll sections, etc.).
        hoverAnchor = anchor
        let result = await session.liveMeasureHover(
            anchor: anchor,
            x: iosPoint.x,
            y: iosPoint.y,
            sceneID: region.sceneID
        )
        guard !Task.isCancelled, session.canMeasureHover else { return }
        guard anchor == session.state.selectedViewID, region.screenFrame.contains(currentLocation()) else {
            leaveDisplay()
            return
        }
        emitCount += 1
        if emitCount == 1 || emitCount % 20 == 0 {
            log.notice("emitHover #\(self.emitCount): loc=\(String(describing: loc), privacy: .public) → iosPt=\(String(describing: iosPoint), privacy: .public) → other=\(result.otherID.map(String.init) ?? "nil", privacy: .public) kind=\(result.summary.map { String(describing: $0.kind) } ?? "nil", privacy: .public)")
        }
        session.measurement.hoverID = result.otherID
        session.lastMeasurementSummary = result.summary
    }
}
