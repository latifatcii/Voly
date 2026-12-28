#if canImport(UIKit)
import UIKit
import XCTest
#if !VOLY_UNIFIED_BUILD
import VolyModels
import VolyProtocol
@testable import VolyAgent
#endif

@MainActor
private final class TestHostingView: UIView {}

final class AccessibilitySelectionTests: XCTestCase {
    @MainActor
    func testExitRestoresEachWindowOnceWithoutChangingOtherWindows() {
        let registry = ObjectRegistry()
        let pick = PickEngine(registry: registry, overlay: nil)
        let enabled = UIWindow(frame: .zero)
        let disabled = UIWindow(frame: .zero)
        disabled.isUserInteractionEnabled = false
        let overlay = UIWindow(frame: .zero)
        overlay.accessibilityIdentifier = SnapshotBuilder.overlayIdentifier
        pick.suspendInteraction(in: [enabled, disabled, overlay])
        pick.suspendInteraction(in: [enabled])
        XCTAssertFalse(enabled.isUserInteractionEnabled)
        XCTAssertFalse(disabled.isUserInteractionEnabled)
        XCTAssertTrue(overlay.isUserInteractionEnabled)
        pick.exit()
        XCTAssertTrue(enabled.isUserInteractionEnabled)
        XCTAssertFalse(disabled.isUserInteractionEnabled)
        // A queued exit and socket teardown may both reach the same app.
        // Do not replay the original state over intervening app changes.
        enabled.isUserInteractionEnabled = false
        disabled.isUserInteractionEnabled = true
        pick.exit()
        XCTAssertFalse(enabled.isUserInteractionEnabled)
        XCTAssertTrue(disabled.isUserInteractionEnabled)
    }

    @MainActor
    func testExitRevokesThePickerSessionAndPreservesTheKeyWindow() {
        let registry = ObjectRegistry()
        let overlay = OverlayHost(registry: registry)
        let pick = PickEngine(registry: registry, overlay: overlay)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let initialKeyWindows = scenes.flatMap(\.windows).filter(\.isKeyWindow)
        pick.enter()
        XCTAssertTrue(pick.isRequested)
        let first = pick.activeSession
        pick.enter()
        XCTAssertEqual(first, pick.activeSession)
        pick.exit()
        XCTAssertNil(pick.activeSession)
        XCTAssertFalse(pick.isRequested, "Also cancel entry deferred for a scene in a headless test host")
        pick.enter()
        XCTAssertTrue(pick.isRequested)
        if let first { XCTAssertNotEqual(first, pick.activeSession) }
        pick.exit()
        pick.exit()
        XCTAssertNil(pick.activeSession)
        XCTAssertFalse(pick.isRequested)
        XCTAssertTrue(initialKeyWindows.allSatisfy(\.isKeyWindow))
    }

    @MainActor
    func testSearchLabelNeverIncludesSecureTextOrPrivateChildren() throws {
        let registry = ObjectRegistry()
        let builder = SnapshotBuilder(registry: registry)
        let field = UITextField()
        field.isSecureTextEntry = true
        field.text = "secret"
        field.placeholder = "secret"
        field.accessibilityLabel = "secret"
        let child = UILabel()
        child.text = "secret"
        field.addSubview(child)
        XCTAssertNil(builder.snapshot(view: field, remainingDepth: 0).label)
        XCTAssertNil(builder.snapshot(view: child, remainingDepth: 0).label)
        for editor in [field, child] as [UIView] {
            var describer = ScreenDescriber(registry: registry)
            let detail = try describer.describe(.init(rootID: registry.id(for: editor)), topViewController: nil)
            let root = try XCTUnwrap(detail.roots.first)
            XCTAssertTrue(root.state.contains("secure"))
            XCTAssertEqual(root.text, editor === field ? "(secure text, 6 characters)" : nil)
            XCTAssertNil(root.placeholder)
            XCTAssertNil(root.accessibilityLabel)
            let bag = try builder.propertyBag(for: registry.id(for: editor))
            XCTAssertTrue(bag.custom.allSatisfy { $0.name == "text" && $0.currentValue == .null })
        }
        try MutationExecutor(registry: registry).applyProperty(.init(
            objectID: registry.id(for: field), scope: .custom, change: .init(property: "text", value: .string("test input"))))
        XCTAssertEqual(field.text, "test input")
        XCTAssertEqual(RuntimeScanner.scan(view: field).first?.currentValue, .null)
        child.removeFromSuperview()
        child.text = "Search me"
        XCTAssertEqual(builder.snapshot(view: child, remainingDepth: 0).label, "Search me")
    }

    @MainActor
    func testSwiftUIElementsAreOptInReadOnlyAndRefreshByIdentifier() throws {
        let registry = ObjectRegistry()
        let builder = SnapshotBuilder(registry: registry)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 812))
        let host = TestHostingView(frame: CGRect(x: 4, y: 10, width: 240, height: 180))
        window.addSubview(host)
        defer { host.removeFromSuperview() }
        let button = UIAccessibilityElement(accessibilityContainer: host)
        button.accessibilityIdentifier = "shop.pay"
        button.accessibilityLabel = "Pay"
        button.accessibilityTraits = .button
        button.accessibilityFrame = CGRect(x: 19, y: 33, width: 160, height: 48)
        host.accessibilityElements = [button]
        XCTAssertTrue(builder.snapshot(view: host, remainingDepth: 2).childIDs.isEmpty)

        registry.includesSwiftUI = true
        let child = try XCTUnwrap(builder.snapshot(view: host, remainingDepth: 2).childrenInline?.first)
        XCTAssertEqual(child.label, "Pay")
        XCTAssertEqual(child.className, "SwiftUI.Button")
        XCTAssertEqual(child.accessibilityIdentifier, "shop.pay")
        let bag = try builder.propertyBag(for: child.id)
        XCTAssertTrue(bag.layer.isEmpty && bag.view.isEmpty && !bag.custom.isEmpty)
        XCTAssertTrue(bag.custom.allSatisfy(\.isReadOnly))
        XCTAssertEqual(try builder.constraints(for: child.id), [])

        button.accessibilityLabel = "Pay now"
        button.accessibilityFrame.origin.y += 10
        let refreshed = try builder.snapshot(for: child.id, maxDepth: 0)
        XCTAssertEqual(refreshed.id, child.id)
        XCTAssertEqual(refreshed.label, "Pay now")
        XCTAssertEqual(refreshed.frame.y, child.frame.y + 10, accuracy: 0.1)
        var describer = ScreenDescriber(registry: registry)
        let detail = try describer.describe(.init(rootID: child.id), topViewController: nil)
        XCTAssertEqual(detail.roots.first?.accessibilityIdentifier, "shop.pay")
        XCTAssertEqual(detail.ancestors?.last?.id, registry.id(for: host))
        host.accessibilityElements = []
        XCTAssertThrowsError(try builder.snapshot(for: child.id, maxDepth: 1))
    }

    @MainActor
    func testHitTestsFindCoverWithoutDispatchingAndPreservePickMode() throws {
        let registry = ObjectRegistry()
        let pick = PickEngine(registry: registry, overlay: nil)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 812))
        window.windowLevel = .alert + 5
        let root = UIViewController()
        window.rootViewController = root
        window.isHidden = false
        defer { pick.exit(); window.isHidden = true }

        var count = 0
        let button = UIButton(frame: CGRect(x: 20, y: 100, width: 160, height: 44))
        button.addAction(UIAction { _ in count += 1 }, for: .touchUpInside)
        let cover = UIView(frame: button.frame)
        cover.backgroundColor = .clear
        root.view.addSubview(button)
        root.view.addSubview(cover)
        let id = registry.id(for: button)
        pick.suspendInteraction(in: [window])
        XCTAssertFalse(window.isUserInteractionEnabled)
        let covered = try pick.diagnoseTap(id, windows: [window], space: window)
        XCTAssertEqual(covered.samples.count, 5)
        XCTAssertTrue(covered.findings.contains { $0.contains("Pick mode") })
        XCTAssertTrue(covered.samples.allSatisfy { !$0.insideTarget && $0.candidateID == registry.id(for: cover) })
        XCTAssertFalse(window.isUserInteractionEnabled)
        cover.isUserInteractionEnabled = false
        let clear = try pick.diagnoseTap(id, windows: [window], space: window)
        XCTAssertTrue(clear.samples.allSatisfy(\.insideTarget))
        button.isEnabled = false
        XCTAssertTrue(try pick.diagnoseTap(id, windows: [window], space: window).findings.contains { $0.contains("disabled") })
        let smallParent = UIView(frame: CGRect(x: 0, y: 0, width: 50, height: 50))
        root.view.addSubview(smallParent)
        smallParent.addSubview(button)
        XCTAssertTrue(try pick.diagnoseTap(id, windows: [window], space: window).findings.contains { $0.contains("outside") })
        XCTAssertEqual(count, 0)
    }
}
#endif
