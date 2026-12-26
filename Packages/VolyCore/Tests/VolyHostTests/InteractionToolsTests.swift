import XCTest
import VolyModels
import VolyCodables
import VolyProtocol
@testable import VolyHost

private struct InteractionInspector: MCPInspecting {
    let platform: MCPPlatform
    let response: @Sendable (Command) throws -> Response
    var access: MCPAccess { .readOnly }

    func apps() async -> [MCPApp] {
        [MCPApp(id: "p", name: "Sample", bundleIdentifier: nil, pid: nil,
                simulatorUDID: nil, simulatorName: nil, isShownInVoly: true, platform: platform)]
    }
    func overview() async -> MCPOverview { MCPOverview(simulators: [], apps: await apps()) }
    func send(_ command: Command, to appID: String) async throws -> Response {
        guard appID == "p" else { throw InspectorError.unavailable("Wrong process") }
        return try response(command)
    }
    func selection() async -> (appID: String, viewID: ObjectID)? { nil }
    func select(view: ObjectID, in appID: String) async throws { XCTFail("Unexpected selection") }
    func appDidChange(_ appID: String) async { XCTFail("Unexpected mutation") }
    func relaunch(bundleIdentifier: String, simulatorUDID: String) async throws { XCTFail("Unexpected launch") }
    func noteToolCall(_ name: String) async {}
}

final class InteractionToolsTests: XCTestCase {
    private static func node(_ id: ObjectID, className: String = "View",
                             frame: CGRect = CGRect(x: 0, y: 0, width: 120, height: 60),
                             label: String? = nil, hidden: Bool = false, children: [ViewNode] = []) -> ViewNode {
        ViewNode(id: id, className: className, moduleName: nil,
                 accessibilityIdentifier: "example.\(id)", owningViewControllerID: nil,
                 frame: .init(frame), bounds: .init(frame), center: .init(.zero), isHidden: hidden, alpha: 1,
                 layer: LayerProps(cornerRadius: 0, borderWidth: 0, borderColor: nil,
                                   shadowColor: nil, shadowOpacity: 0, shadowRadius: 0,
                                   shadowOffset: .init(.zero), masksToBounds: false, shouldRasterize: false,
                                   rasterizationScale: 1, opacity: 1, isOpaque: false, backgroundColor: nil, contentsScale: 1),
                 tintColor: nil, clipsToBounds: false, contentMode: 0, constraintIDs: [],
                 childIDs: children.map(\.id), childrenInline: children, windowFrame: .init(frame), label: label)
    }

    private static func snapshot(_ children: [ViewNode]) -> HierarchySnapshot {
        let root = node(1, children: children)
        return HierarchySnapshot(scenes: [.init(id: 10, role: "", title: nil, windowIDs: [1],
                                                windowsInline: [root])], issuedAt: Date())
    }

    func testSearchFindsCollapsedTextIdentifiersAndSwiftUIRoles() {
        let tree = Self.snapshot([Self.node(2, children: [
            Self.node(3, className: "SwiftUI.Button", label: "Save changes"),
            Self.node(4, className: "UILabel", label: "Saved items")
        ])])
        XCTAssertEqual(tree.matchingNodes(" save ").map(\.id), [3, 4])
        XCTAssertEqual(tree.matchingNodes("EXAMPLE.4").map(\.id), [4])
        XCTAssertEqual(tree.matchingNodes("swiftui.").map(\.id), [3])
        XCTAssertEqual(tree.matchingNodes("  "), [])
    }

    func testAndroidPartialOverlapAndDisabledTarget() async throws {
        let tree = Self.snapshot([
            Self.node(2, className: "Button", children: [Self.node(3, className: "Text")]),
            Self.node(4, frame: CGRect(x: 80, y: 0, width: 40, height: 60)), Self.node(5, hidden: true)
        ])
        let tools = MCPToolbox(inspector: InteractionInspector(platform: .android) { command in
            switch command {
            case .getHierarchy: return .hierarchy(tree)
            case .getProperties(2):
                return .properties(PropertyBag(objectID: 2, view: ["isEnabled": .bool(false)], layer: [:], custom: []))
            default: throw InspectorError.invalidCommand("Android must not receive diagnoseTap")
            }
        })
        let result = await tools.call("diagnose_tap", arguments: ["view": 2])
        let report = try JSONDecoder().decode(TapDiagnosis.self, from: XCTUnwrap(result?.structuredContent).encoded())
        XCTAssertEqual(report.method, .androidGeometry)
        XCTAssertEqual(report.samples.map(\.candidateID), [3, 3, 4, 3, 4])
        XCTAssertEqual(report.samples.filter(\.insideTarget).count, 3)
        XCTAssertTrue(report.findings.contains { $0.contains("disabled") })
        XCTAssertTrue(result?.text.contains("Estimated") == true)
    }

    func testTapProbeFramingAndReadOnlyMCP() async throws {
        let probe = TapDiagnosis.Sample(position: "center", point: .zero, candidateID: 22,
                                         candidateClass: "CoverView", insideTarget: false)
        let original = TapDiagnosis(viewID: 7, method: .uiKit, findings: [], samples: [probe])
        let response = try Framing.decodeResponse(Framing.encodeResponse(.tapDiagnosis(original), id: 1))
        let tools = MCPToolbox(inspector: InteractionInspector(platform: .iOS) { command in
            guard case .diagnoseTap(7) = try Framing.decodeCommand(Framing.encodeCommand(command, id: 2))
            else { throw InspectorError.invalidCommand("Unexpected command") }
            return response
        })
        let result = await tools.call("diagnose_tap", arguments: ["view": "#7"])
        XCTAssertTrue(result?.text.contains("CoverView #22") == true)
        XCTAssertEqual(try JSONDecoder().decode(TapDiagnosis.self, from: XCTUnwrap(result?.structuredContent).encoded()),
                       original)
        let missing = await tools.call("diagnose_tap", arguments: [:])
        XCTAssertTrue(missing?.isError == true)
    }

    func testProbesRejectUnusableFrames() {
        XCTAssertTrue(TapDiagnosis.probes(in: .zero).isEmpty)
        XCTAssertTrue(TapDiagnosis.probes(in: .infinite).isEmpty)
        let rect = CGRect(x: 12, y: 30, width: 80, height: 20)
        let probes = TapDiagnosis.probes(in: rect)
        XCTAssertEqual(probes.count, 5)
        XCTAssertTrue(probes.allSatisfy { rect.contains($0.1) })
        XCTAssertEqual(probes.first?.1, CGPoint(x: 52, y: 40))
    }

    func testAndroidStaleIDRefused() {
        let tree = Self.snapshot([])
        let properties = PropertyBag(objectID: 88, view: [:], layer: [:], custom: [])
        XCTAssertThrowsError(try TapDiagnosis.android(tree, properties: properties)) { error in
            XCTAssertEqual(error as? InspectorError, .objectGone(88))
        }
    }

    func testAXItemIDsAndPresentationFramesSurviveWireRoundTrip() throws {
        let frame = CGRectCodable(CGRect(x: 10, y: 20, width: 100, height: 40))
        let element = AccessibilityElementDescription(id: 98, label: "Checkout", value: nil,
                                                      identifier: "cart.checkout", traits: ["button"], frame: frame)
        var host = ViewDescription(id: 1, className: "_UIHostingView<Content>", frame: frame,
                                   isHidden: false, alpha: 1, clipsToBounds: false)
        let legacy = try Framing.decoder.decode(ViewDescription.self, from: Framing.encoder.encode(host))
        XCTAssertNil(legacy.presentationFrame)
        host.presentationFrame = .init(CGRect(x: 14, y: 20, width: 100, height: 40))
        host.accessibilityElements = [element]
        let decoded = try Framing.decoder.decode(ViewDescription.self, from: Framing.encoder.encode(host))
        XCTAssertEqual(decoded, host)
        XCTAssertTrue(ScreenDescriptionFormatter().line(for: element).contains("~ #98"))
    }
}
