#if canImport(UIKit)
import UIKit
import OSLog
#if !VOLY_UNIFIED_BUILD
import VolyModels
#endif
#if !VOLY_UNIFIED_BUILD
import VolyProtocol
#endif

nonisolated(unsafe) private let log = Logger(subsystem: "com.latifatci.VolyAgent", category: "PickEngine")

@MainActor
public final class PickEngine {
    public enum Notification {
        public static let didPick = Foundation.Notification.Name("voly.pick.didPick")
        public static let didCancel = Foundation.Notification.Name("voly.pick.didCancel")
    }

    unowned let registry: ObjectRegistry
    private weak var overlay: OverlayHost?
    private var pickWindow: UIWindow?
    private weak var previousKeyWindow: UIWindow?
    private var activationObserver: NSObjectProtocol?
    private(set) var activeSession: UUID?
    var isRequested: Bool { activeSession != nil || activationObserver != nil }
    /// When pick mode is active, we set `isUserInteractionEnabled = false` on every
    /// non-overlay window in the scene. This dict remembers the previous value so
    /// we can restore it on exit.
    private var suspendedWindowInteraction: [UIWindow: Bool] = [:]

    public init(registry: ObjectRegistry, overlay: OverlayHost?) {
        self.registry = registry
        self.overlay = overlay
    }

    public func enter() {
        guard !isRequested else { return }
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) {
            beginPicking(in: scene)
            return
        }
        // Injection can finish before the app has an active scene. An exit or
        // disconnection must also cancel this deferred entry.
        activationObserver = NotificationCenter.default.addObserver(
            forName: UIScene.didActivateNotification, object: nil, queue: .main
        ) { [weak self] note in
            let scene = note.object as? UIWindowScene
            MainActor.assumeIsolated {
                guard let self, self.activationObserver != nil, let scene else { return }
                self.cancelPendingEntry()
                self.beginPicking(in: scene)
            }
        }
    }

    private func cancelPendingEntry() {
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
        activationObserver = nil
    }

    private func beginPicking(in scene: UIWindowScene) {
        previousKeyWindow = scene.windows.first(where: { $0.isKeyWindow && !$0.isVolyOverlay })
        let session = UUID()
        activeSession = session
        let w = UIWindow(windowScene: scene)
        w.accessibilityIdentifier = SnapshotBuilder.overlayIdentifier
        w.windowLevel = UIWindow.Level.alert + 1
        // Explicit frame = scene bounds so taps anywhere on screen hit us.
        w.frame = scene.coordinateSpace.bounds
        // Light tint so the user knows they're in pick mode.
        w.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.08)
        let root = PickRootVC { [weak self, weak scene] point in
            guard let self, self.activeSession == session, let scene else { return }
            self.handleTap(at: point, in: scene)
        }
        w.rootViewController = root
        w.isUserInteractionEnabled = true
        w.makeKeyAndVisible()
        pickWindow = w

        // Freeze event delivery to every non-overlay window so buttons, gestures,
        // and navigation don't fire while the user is tapping to pick.
        suspendInteraction(in: scene.windows)
    }

    func suspendInteraction(in windows: [UIWindow]) {
        for other in windows where !other.isVolyOverlay && other !== pickWindow && suspendedWindowInteraction[other] == nil {
            suspendedWindowInteraction[other] = other.isUserInteractionEnabled
            other.isUserInteractionEnabled = false
        }
    }

    public func exit() {
        cancelPendingEntry()
        activeSession = nil
        let scene = pickWindow?.windowScene
        let ownedKey = pickWindow?.isKeyWindow == true
        pickWindow?.isHidden = true
        pickWindow?.resignKey()
        pickWindow = nil

        // Restore each window's previous interaction state.
        for (window, wasEnabled) in suspendedWindowInteraction {
            window.isUserInteractionEnabled = wasEnabled
        }
        suspendedWindowInteraction.removeAll(keepingCapacity: true)

        // Never steal focus from a new window presented by the app, another
        // scene, or a window that was already key when a repeated exit arrived.
        if ownedKey, let scene, let previousKeyWindow,
           previousKeyWindow.windowScene === scene, !previousKeyWindow.isHidden {
            previousKeyWindow.makeKey()
        }
        previousKeyWindow = nil
        // Picks stay active across taps. Explicit exit and disconnection are
        // both terminal, including when only a tree selection was highlighted.
        overlay?.clear()
    }

    /// Sample UIKit's own hit-test path. No UIEvent or target action is
    /// dispatched. Restore pick-mode suspension before yielding the main actor.
    func diagnoseTap(_ id: ObjectID) throws -> TapDiagnosis {
        guard let scene = try registry.target(for: id).view.window?.windowScene else {
            throw InspectorError.unavailable("The target has no visible window.")
        }
        return try diagnoseTap(id, windows: scene.windows, space: scene.coordinateSpace)
    }

    /// Explicit windows also let an XCTest host exercise real UIKit hit-testing
    /// without taking over its key window or requiring a connected scene.
    func diagnoseTap(_ id: ObjectID, windows input: [UIWindow], space: UICoordinateSpace) throws -> TapDiagnosis {
        let target = try registry.target(for: id)
        let view = target.view
        guard let window = view.window else { throw InspectorError.unavailable("The target has no visible window.") }
        let suspended = suspendedWindowInteraction
        for (other, originallyEnabled) in suspended where originallyEnabled {
            other.isUserInteractionEnabled = true
        }
        defer {
            for (other, originallyEnabled) in suspended where originallyEnabled {
                other.isUserInteractionEnabled = false
            }
        }

        var findings: [String] = []
        if suspended[window] != nil {
            findings.append("Pick mode intercepts touches. Exit it before tapping in the app.")
        }
        if (view as? UIControl)?.isEnabled == false || target.element?.traits.contains("disabled") == true {
            findings.append("The selected control is disabled.")
        }
        let probes = TapDiagnosis.probes(in: target.localBounds)
        if probes.isEmpty { findings.append("The selected area has no measurable size.") }
        var reportedBounds = false
        var ancestor: UIView? = view
        while let current = ancestor {
            let name = "\(String(describing: type(of: current))) #\(registry.id(for: current))"
            if current.isHidden { findings.append("\(name) is hidden.") }
            if current.alpha <= 0.01 { findings.append("\(name) has near-zero alpha.") }
            if !current.isUserInteractionEnabled { findings.append("\(name) has user interaction disabled.") }
            if current !== view, (current as? UIControl)?.isEnabled == false {
                findings.append("Parent control \(name) is disabled.")
            }
            if !reportedBounds, let center = probes.first?.1,
               !current.bounds.contains(view.convert(center, to: current)) {
                findings.append("The center lies outside \(name)’s bounds. UIKit normally skips its children there.")
                reportedBounds = true
            }
            ancestor = current.superview
        }

        // Exclude Voly's overlays, including the transparent pick window.
        let windows = input.reversed().filter {
            !$0.isVolyOverlay && !$0.isHidden && $0.alpha > 0.01 && $0.isUserInteractionEnabled
        }.sorted { $0.windowLevel.rawValue > $1.windowLevel.rawValue }
        let samples: [TapDiagnosis.Sample] = probes.map { position, local in
            let point = view.convert(local, to: window)
            let inScene = window.convert(point, to: space)
            var hit: UIView?
            if space.bounds.contains(inScene) {
                for other in windows {
                    if let found = other.hitTest(other.convert(point, from: window), with: nil) {
                        hit = found
                        break
                    }
                }
            }
            return TapDiagnosis.Sample(position: position, point: point,
                candidateID: hit.map { registry.id(for: $0) },
                candidateClass: hit.map { String(describing: type(of: $0)) },
                insideTarget: hit === view || hit?.isDescendant(of: view) == true)
        }
        return TapDiagnosis(viewID: id, method: target.element == nil ? .uiKit : .accessibilityHost,
                            findings: findings, samples: samples)
    }

    public func select(at point: CGPoint, sceneID: ObjectID) throws -> ObjectID {
        guard let scene = registry.object(for: sceneID) as? UIWindowScene else {
            throw InspectorError.objectGone(sceneID)
        }
        return hit(at: point, in: scene)
    }

    private func handleTap(at point: CGPoint, in scene: UIWindowScene) {
        let id = hit(at: point, in: scene)
        log.notice("handleTap at \(String(describing: point), privacy: .public) → picked id=\(id)")
        // Pass id as the `object` so Foundation's bridging can't silently mangle
        // the UInt64 through NSNumber shortening.
        NotificationCenter.default.post(name: Notification.didPick, object: NSNumber(value: id))
    }

    private func hit(at point: CGPoint, in scene: UIWindowScene) -> ObjectID {
        SelectionHitTest.hitTest(in: scene, at: point, registry: registry)
    }
}

private final class PickRootVC: UIViewController {
    private let onTap: (CGPoint) -> Void
    init(onTap: @escaping (CGPoint) -> Void) {
        self.onTap = onTap
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func loadView() {
        let v = PickRootView()
        v.backgroundColor = .clear
        v.isUserInteractionEnabled = true
        // Use a single-tap recognizer that cancels touches in view so they never
        // leak to underlying app buttons/controls.
        let g = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        g.cancelsTouchesInView = true
        v.addGestureRecognizer(g)
        view = v
    }
    @objc private func tapped(_ g: UITapGestureRecognizer) {
        onTap(g.location(in: view))
    }
}

/// Greedy overlay: every touch inside my bounds belongs to me. Underlying app
/// windows never see the event.
private final class PickRootView: UIView {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { true }
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { self }
}
#endif
