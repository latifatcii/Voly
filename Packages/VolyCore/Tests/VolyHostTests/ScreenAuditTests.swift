import Foundation
import VolyCodables
import VolyModels
import VolyProtocol
import XCTest
@testable import VolyHost

private func label(_ name: String = "title", id: ObjectID = 2, x: Double = 16, width: Double = 80) -> ViewDescription {
    var view = ViewDescription(id: id, className: "UILabel",
                               frame: .init(x: x, y: 10, width: width, height: 30),
                               isHidden: false, alpha: 1, clipsToBounds: false)
    view.accessibilityIdentifier = name
    view.text = "Confidential customer name"
    view.font = "System Regular 17"
    view.textColor = "#000000"
    return view
}

private func scene(_ children: [ViewDescription], truncated: Bool = false, subtree: Bool = false) -> ScreenDescription {
    var window = ViewDescription(id: 1, className: "UIWindow",
                                 frame: .init(x: 0, y: 0, width: 320, height: 640),
                                 isHidden: false, alpha: 1, clipsToBounds: false)
    window.children = children
    window.backgroundColor = "#ffffff"
    window.layout = .init(bounds: window.frame, usesAutoLayout: false, intrinsicWidth: nil, intrinsicHeight: nil,
                          huggingHorizontal: 0, huggingVertical: 0,
                          compressionResistanceHorizontal: 0, compressionResistanceVertical: 0,
                          safeAreaInsets: .init(top: 20, left: 0, bottom: 20, right: 0), layoutMargins: .zero)
    return ScreenDescription(appName: "Store", bundleIdentifier: "com.store", screenSize: .init(width: 320, height: 640),
                             scale: 2, orientation: .portrait, appearance: "light", contentSizeCategory: "L",
                             topViewController: "Checkout", roots: [window], ancestors: subtree ? [] : nil,
                             viewCount: children.count + 1, isTruncated: truncated)
}

private actor AuditInspector: MCPInspecting {
    let access: MCPAccess
    let app: MCPApp
    var screens: [ScreenDescription]
    var requests = 0
    var propertyRequests = 0

    init(_ screens: [ScreenDescription], platform: MCPPlatform = .iOS, access: MCPAccess = .readOnly) {
        self.screens = screens
        self.access = access
        app = .init(id: "store", name: "Store", bundleIdentifier: "com.store", pid: 50,
                    simulatorUDID: nil, simulatorName: nil, isShownInVoly: true, platform: platform)
    }
    func apps() -> [MCPApp] { [app] }
    func overview() -> MCPOverview { .init(simulators: [], apps: [app]) }
    func send(_ command: Command, to appID: String) throws -> Response {
        guard appID == app.id else { throw AuditError("Wrong app") }
        switch command {
        case .describeScreen(let request):
            if request.rootID != nil { throw AuditError("Details unavailable.") }
            requests += 1
            return .screenDescription(screens.count > 1 ? screens.removeFirst() : screens[0])
        case .getProperties(let objectID):
            propertyRequests += 1
            return .properties(.init(objectID: objectID, view: [:], layer: [:], custom: [
                .init(name: "isClickable", declaredType: .bool, isReadOnly: true, source: .registered, currentValue: .bool(true))
            ]))
        default: throw AuditError("Unexpected command.")
        }
    }
    func selection() -> (appID: String, viewID: ObjectID)? { nil }
    func select(view: ObjectID, in appID: String) { XCTFail("Audit must not change selection.") }
    func appDidChange(_ appID: String) { XCTFail("Audit must not change the app.") }
    func relaunch(bundleIdentifier: String, simulatorUDID: String) { XCTFail("Audit must not restart the app.") }
    func noteToolCall(_ name: String) {}
}

final class ScreenAuditTests: XCTestCase {
    func testAutomaticSignalsAreAdvisoryAndRedactUserText() throws {
        var a = label()
        a.flags = [.truncated, .ambiguousLayout]
        a.textColor = "#DDDDDD"
        var button = ViewDescription(id: 3, className: "UIButton", frame: a.frame,
                                     isHidden: false, alpha: 1, clipsToBounds: false)
        button.accessibilityIdentifier = "close"
        let report = ScreenAudit.run(scene([a, button]), platform: .iOS)
        XCTAssertEqual(Set(report.findings.map(\.rule)),
                       ["overlap", "truncated", "ambiguousLayout", "smallTarget", "missingLabel", "safeArea", "contrast"])
        XCTAssertEqual(report.violations, 0)
        XCTAssertEqual(report.warnings, 8)
        XCTAssertFalse(report.text.contains("Confidential"))
        XCTAssertFalse(report.junit.contains("Confidential"))
        XCTAssertFalse(report.junit.contains("<failure"))
    }

    func testHiddenContentAndTranslucentBackgroundDoNotRaiseFalseWarnings() {
        var a = label()
        a.frame.y = 100
        a.backgroundColor = "#00000080"
        var hidden = label("hidden", id: 3)
        hidden.alpha = 0
        hidden.flags = [.truncated]
        hidden.children = [label("other", id: 4)]
        XCTAssertEqual(ScreenAudit.run(scene([a, hidden]), platform: .iOS).warnings, 0)
    }

    func testTokenComparisonAndIgnoresDoNotSuppressAssertions() throws {
        var a = label()
        a.cornerRadius = 7
        a.flags = [.truncated]
        let config = try AuditConfig.read(Data("""
          {"tokens":{"colors":["#FFFFFF"],"fonts":["System Bold 14"],"radii":[8,12],"spacing":[8,16]},
           "checks":[{"id":"title","rule":"noTruncation"}],"ignore":{"title":["truncated","palette","noTruncation"]}}
          """.utf8))
        let report = ScreenAudit.run(scene([a, label("next", id: 3, x: 109)]), platform: .iOS, config: config)
        XCTAssertEqual(Set(report.findings.map(\.rule)), ["radius", "spacing", "font", "palette", "safeArea", "noTruncation"])
        XCTAssertEqual(report.violations, 1)
        XCTAssertFalse(report.findings.contains { $0.identifier == "title" && $0.rule == "palette" })
    }

    func testConfigRejectsUnknownFieldsAndInvalidRules() {
        let malformed = [
            #"{"chekcs":[]}"#, #"{"checks":[]}"#, #"{"tokens":{"colors":["not a color"]}}"#,
            #"{"checks":[{"rule":"madeUp","id":"title"}]}"#, #"{"checks":[{"rule":"exists","id":"title","viewID":2}]}"#,
            #"{"checks":[{"rule":"height","id":"title","expected":-40}]}"#,
            #"{"checks":[{"rule":"width","id":"title","expected":16,"tolerance":-1}]}"#,
            #"{"checks":[{"rule":"horizontalGap","id":"title","expected":12}]}"#
        ]
        for value in malformed {
            XCTAssertThrowsError(try AuditConfig.read(Data(value.utf8)), value)
        }
    }

    func testGeneratedCheckFollowsIdentifierAfterRelaunch() throws {
        let config = try ScreenAudit.makeCheck(scene([label()]), viewID: 2, rule: .width)
        XCTAssertEqual(config.checks?.first?.expected?.doubleValue, 80)
        XCTAssertEqual(config.screen, "Checkout")
        let decoded = try AuditConfig.read(config.jsonData())
        let passed = ScreenAudit.run(scene([label(id: 230, width: 80.4)]), platform: .iOS, config: decoded, checksOnly: true)
        XCTAssertEqual(passed.passed, 1)
        XCTAssertEqual(passed.findings.first?.viewID, 230)
        XCTAssertEqual(passed.findings.first?.expected?.doubleValue, 80)
        XCTAssertEqual(passed.findings.first?.observed?.doubleValue, 80.4)
        XCTAssertEqual(passed.findings.first?.unit, "pt")
        XCTAssertEqual(passed.findings.first?.confidence, "verified")
        XCTAssertEqual(ScreenAudit.run(scene([label(width: 81)]), platform: .iOS, config: decoded).violations, 1)
    }

    func testUncertainTargetsNeverPassAndNeverFail() throws {
        let config = try ScreenAudit.makeCheck(scene([label()]), viewID: 2, rule: .height)
        let duplicate = scene([label(), label(id: 3)])
        let truncated = scene([label()], truncated: true)
        for screen in [duplicate, truncated, scene([]), scene([label()], subtree: true)] {
            let result = ScreenAudit.run(screen, platform: .iOS, config: config, checksOnly: true)
            XCTAssertEqual(result.skipped, 1)
            XCTAssertTrue(result.incomplete)
            XCTAssertEqual(result.violations + result.passed, 0)
            XCTAssertThrowsError(try ScreenAudit.makeCheck(screen, viewID: 2, rule: .exists))
        }
    }

    func testExistenceOnlyFailsOnExplicitlyScopedScreen() {
        var config = AuditConfig(checks: [.init(id: "title", rule: .exists)])
        XCTAssertEqual(ScreenAudit.run(scene([]), platform: .iOS, config: config).skipped, 1)
        config.screen = "Loading"
        XCTAssertEqual(ScreenAudit.run(scene([label()]), platform: .iOS, config: config).skipped, 1)
        config.screen = "Checkout"
        XCTAssertEqual(ScreenAudit.run(scene([]), platform: .iOS, config: config).violations, 1)
        config.bundle = "com.other"
        XCTAssertEqual(ScreenAudit.run(scene([]), platform: .iOS, config: config).skipped, 1)
    }

    func testGapCaptureAndMinimumInsets() throws {
        let screen = scene([label(), label("next", id: 3, x: 112)])
        var config = try ScreenAudit.makeCheck(screen, viewID: 2, rule: .horizontalGap, other: "next")
        XCTAssertEqual(config.checks?.first?.expected?.doubleValue, 16)
        config.checks?.append(.init(id: "title", rule: .minHorizontalInset, expected: 15))
        config.checks?.append(.init(id: "title", rule: .textColor, expected: "#000000FF"))
        config.checks?.append(.init(id: "title", rule: .font, expected: "System Regular 17"))
        XCTAssertEqual(ScreenAudit.run(screen, platform: .iOS, config: config).passed, 4)
        XCTAssertThrowsError(try ScreenAudit.makeCheck(screen, viewID: 2, rule: .horizontalGap, other: "absent"))
        XCTAssertEqual(ScreenAudit.run(scene([label()]), platform: .iOS, config: config).skipped, 1)
    }

    func testSemanticTargetsPermitGeometryAndLabelsButSkipTextFit() throws {
        var view = label()
        view.accessibilityElements = [.init(id: 5, label: "Buy", value: nil, identifier: "buy",
                                            traits: ["button"], frame: view.frame)]
        let screen = scene([view])
        var config = try ScreenAudit.makeCheck(screen, viewID: 5, rule: .width)
        config.checks?.append(.init(id: "buy", rule: .labeled))
        config.checks?.append(.init(id: "buy", rule: .noTruncation))
        let report = ScreenAudit.run(screen, platform: .android, config: config)
        XCTAssertEqual(report.passed, 2)
        XCTAssertEqual(report.skipped, 1)
        XCTAssertTrue(report.findings.contains { $0.rule == "smallTarget" && $0.message.contains("48×48 dp") })
    }

    func testRedactionAndBoundaryContactDoNotCountAsVisibleContent() {
        var field = label(x: 320)
        field.state = ["secure"]
        field.text = "(secure text, 4 characters)"
        let config = AuditConfig(checks: [.init(id: "title", rule: .labeled), .init(id: "title", rule: .onScreen)])
        let report = ScreenAudit.run(scene([field]), platform: .android, config: config, checksOnly: true)
        XCTAssertEqual(report.findings.map(\.status), ["unsupported", "violation"])
    }

    func testJUnitEscapesIdentifiersAndSeparatesSkippedChecks() {
        let id = "A&<\"'\u{1}"
        let config = AuditConfig(checks: [.init(id: id, rule: .width, expected: 10),
                                          .init(id: id, rule: .radius, expected: 20)])
        let report = ScreenAudit.run(scene([label(id)]), platform: .iOS, config: config)
        XCTAssertTrue(report.junit.contains("A&amp;&lt;&quot;&apos;"))
        XCTAssertFalse(report.junit.contains("\u{1}"))
        XCTAssertTrue(report.junit.contains(#"tests="2" failures="1" skipped="1""#))
        XCTAssertTrue(report.junit.contains("<system-out>"))
    }

    func testReadOnlyToolsGenerateAndVerifyThroughStructuredResults() async throws {
        let inspector = AuditInspector([scene([label()]), scene([label(id: 50)])])
        let tools = MCPToolbox(inspector: inspector)
        let result = await tools.call("make_check", arguments: ["view": 2, "rule": "height"])
        let config = try XCTUnwrap(result?.structuredContent)
        let verified = await tools.call("verify_fix", arguments: ["config": config])
        let parsed = try MCPToolResult(json: XCTUnwrap(verified?.json))
        XCTAssertEqual(parsed?.structuredContent?["passed"]?.doubleValue, 1)
        let count = await inspector.requests
        XCTAssertEqual(count, 3)
    }

    func testOffAndMissingRulesDoNotReadAnything() async {
        let inspector = AuditInspector([], access: .off)
        let tools = MCPToolbox(inspector: inspector)
        for name in ["audit_screen", "make_check", "verify_fix"] {
            let result = await tools.call(name, arguments: [:])
            XCTAssertEqual(result?.isError, true)
        }
        let count = await inspector.requests
        XCTAssertEqual(count, 0)
        let invalid = await MCPToolbox(inspector: AuditInspector([])).call("verify_fix", arguments: ["config": [:]])
        XCTAssertEqual(invalid?.isError, true)
    }

    func testIsolatedDemoUsesRealToolsWithoutReadingLiveApp() async throws {
        let inspector = AuditInspector([])
        let tools = MCPToolbox(inspector: inspector)
        let initial = await tools.call("audit_screen", arguments: ["demo": true])
        XCTAssertEqual(initial?.structuredContent?["warnings"]?.doubleValue, 2)
        let generated = await tools.call("make_check", arguments: ["demo": true, "view": 12, "rule": "noTruncation"])
        let config = try XCTUnwrap(generated?.structuredContent)
        let failing = await tools.call("verify_fix", arguments: ["demo": true, "config": config])
        XCTAssertEqual(failing?.structuredContent?["violations"]?.doubleValue, 1)
        let fixed = await tools.call("verify_fix", arguments: ["demo": true, "config": config, "demo_fixes": ["product_title"]])
        XCTAssertEqual(fixed?.structuredContent?["passed"]?.doubleValue, 1)
        let mixed = await tools.call("audit_screen", arguments: ["demo": true, "app": "store"])
        XCTAssertEqual(mixed?.isError, true)
        let count = await inspector.requests
        XCTAssertEqual(count, 0)
    }

    func testAnimatedMeasurementIsInconclusive() async throws {
        let inspector = AuditInspector([80, 81, 80, 81, 80].map { scene([label(width: $0)]) })
        let result = await MCPToolbox(inspector: inspector).call("verify_fix", arguments: [
            "config": ["checks": [["rule": "width", "id": "title", "expected": 80]]]
        ])
        let data = try XCTUnwrap(result?.structuredContent)
        XCTAssertEqual(data["skipped"]?.doubleValue, 1)
        XCTAssertEqual(data["passed"]?.doubleValue, 0)
        XCTAssertEqual(data["violations"]?.doubleValue, 0)
    }

    func testAndroidClickableSupplementHasBoundedReads() async throws {
        let controls = (2...12).map { index in
            ViewDescription(id: ObjectID(index), className: "TextView",
                            frame: .init(x: 0, y: Double(index * 40), width: index == 12 ? 20 : 95, height: 35),
                            isHidden: false, alpha: 1, clipsToBounds: false)
        }
        let inspector = AuditInspector([scene(controls)], platform: .android)
        let result = await MCPToolbox(inspector: inspector).call("audit_screen", arguments: [:])
        let data = try XCTUnwrap(result?.structuredContent)
        let count = await inspector.propertyRequests
        XCTAssertEqual(count, 6)
        XCTAssertEqual(data["findings"]?.arrayValue?.filter { $0["rule"] == "smallTarget" }.count, 6)
        XCTAssertEqual(data["findings"]?.arrayValue?.contains { $0["rule"] == "smallTarget" && $0["viewID"] == 12 }, true)
    }
}
