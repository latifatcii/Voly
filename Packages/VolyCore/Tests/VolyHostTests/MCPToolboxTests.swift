import Network
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
import VolyCodables
import VolyModels
import VolyProtocol
@testable import VolyHost

/// Stands in for a running Voly: canned apps, scripted answers, and a
/// record of everything the tools asked for.
private final class FakeInspector: MCPInspecting, @unchecked Sendable {
    private let lock = NSLock()
    var accessLevel = MCPAccess.full
    var permissionModes: [MCPPermission: MCPPermissionMode] = [:]
    var temporaryWriteTarget: String?
    var showsPreferenceValues = true
    var allowsNetworkRead = false
    var allowsRequestExport = false
    var networkFilterLibrary: NetworkFilterLibrary?
    var allowsNetworkDetails = false
    var repeatConfirmation: (@Sendable (String) throws -> Void)?
    func confirmNetworkRepeat(_ preview: String, for app: MCPApp) async throws {
        guard let repeatConfirmation else { throw InspectorError.unavailable("Repeat cancelled.") }
        try repeatConfirmation(preview)
    }
    var allowsNetworkChanges = false
    var allowsDeviceControls = false
    var allowsPerformance = false
    var allowsReports = false
    var allowsConsole = false
    var appList: [MCPApp] = [FakeInspector.shop]
    var simulators: [MCPSimulator] = [FakeInspector.phone]
    var selected: (appID: String, viewID: ObjectID)?
    var answer: @Sendable (Command, String) async throws -> Response = { _, _ in .ack }

    private(set) var sent: [(command: Command, appID: String)] = []
    private(set) var selections: [(ObjectID, String)] = []
    private(set) var changedApps: [String] = []
    private(set) var relaunches: [(String, String)] = []
    private(set) var toolCalls: [String] = []

    static let shop = MCPApp(
        id: "peer-shop", name: "Shop", bundleIdentifier: "com.example.shop", pid: 100,
        simulatorUDID: "SIM-1", simulatorName: "iPhone 16", isShownInVoly: false
    )
    static let notes = MCPApp(
        id: "peer-notes", name: "Notes", bundleIdentifier: "com.example.notes", pid: 200,
        simulatorUDID: "SIM-1", simulatorName: "iPhone 16", isShownInVoly: false
    )
    static let phone = MCPSimulator(
        udid: "SIM-1", name: "iPhone 16", runtime: "iOS 18.3", integration: "apps launched here are inspectable",
        isIntegrationActive: true, appsWithoutAgent: ["com.example.legacy"]
    )

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    var access: MCPAccess { get async { accessLevel } }
    func apps() async -> [MCPApp] { appList }
    func overview() async -> MCPOverview { MCPOverview(simulators: simulators, apps: appList) }

    func send(_ command: Command, to appID: String) async throws -> Response {
        locked { sent.append((command, appID)) }
        return try await answer(command, appID)
    }

    func selection() async -> (appID: String, viewID: ObjectID)? { selected }
    func select(view: ObjectID, in appID: String) async throws { locked { selections.append((view, appID)) } }
    func appDidChange(_ appID: String) async { locked { changedApps.append(appID) } }
    func captureLaunch(bundleIdentifier: String, simulatorUDID: String) async throws {
        locked { relaunches.append((bundleIdentifier, simulatorUDID)) }
    }

    func relaunch(bundleIdentifier: String, simulatorUDID: String) async throws {
        locked {
            relaunches.append((bundleIdentifier, simulatorUDID))
            // A relaunch is a new process: new pid, new handle.
            appList = appList.map { app in
                guard app.bundleIdentifier == bundleIdentifier else { return app }
                return MCPApp(
                    id: app.id + "-relaunched", name: app.name, bundleIdentifier: app.bundleIdentifier, pid: 4242,
                    simulatorUDID: app.simulatorUDID, simulatorName: app.simulatorName, isShownInVoly: false
                )
            }
        }
    }
    func noteToolCall(_ name: String) async { locked { toolCalls.append(name) } }
}

final class MCPToolboxTests: XCTestCase {
    private let inspector = FakeInspector()

    private func toolbox(timeout: Duration = .seconds(5)) -> MCPToolbox {
        MCPToolbox(
            inspector: inspector,
            commandTimeout: timeout,
            resolveSource: { info in
                SourceLookup(locations: [SourceLocation(
                    className: info.className, moduleName: "Shop", role: .viewController,
                    path: "/src/CartViewController.swift", line: 42, lineOrigin: .declaration, method: .debugInfo
                )], note: nil)
            },
            captureSimulator: { _ in MCPToolboxTests.png(width: 120, height: 260) }
        )
    }

    private func call(_ name: String, _ arguments: JSONValue = [:], timeout: Duration = .seconds(5)) async throws -> MCPToolResult {
        let result = await toolbox(timeout: timeout).call(name, arguments: arguments)
        return try XCTUnwrap(result)
    }

    // MARK: Fixtures

    private static func node(
        _ id: ObjectID, _ className: String, _ frame: (Double, Double, Double, Double),
        children: [ViewDescription] = [], configure: (inout ViewDescription) -> Void = { _ in }
    ) -> ViewDescription {
        var node = ViewDescription(
            id: id, className: className,
            frame: CGRectCodable(x: frame.0, y: frame.1, width: frame.2, height: frame.3),
            isHidden: false, alpha: 1, clipsToBounds: false
        )
        node.children = children
        configure(&node)
        return node
    }

    private static func cartScreen(ancestors: [ViewAncestor]? = nil, roots: [ViewDescription]? = nil) -> ScreenDescription {
        let tree = node(1, "UIWindow", (0, 0, 393, 852), children: [
            node(2, "UIView", (0, 0, 393, 852), children: [
                node(3, "UILabel", (16, 100, 200, 24)) {
                    $0.text = "Your cart"
                    $0.font = "System Bold 20"
                    $0.accessibilityIdentifier = "cart.title"
                },
                node(4, "UIButton", (16, 700, 361, 50)) {
                    $0.text = "Check out"
                    $0.backgroundColor = "#007AFFFF"
                    $0.flags = [.truncated]
                },
                node(5, "_UIHostingView<CartRow>", (16, 140, 361, 60)) {
                    $0.accessibilityElements = [AccessibilityElementDescription(
                        label: "Espresso beans", value: "2", identifier: "row.beans", traits: ["staticText"],
                        frame: CGRectCodable(x: 16, y: 140, width: 361, height: 60)
                    )]
                },
            ]) { $0.viewController = "CartViewController" },
        ])
        return ScreenDescription(
            appName: "Shop", bundleIdentifier: "com.example.shop", screenSize: CGSizeCodable(width: 393, height: 852),
            scale: 3, orientation: .portrait, appearance: "light", contentSizeCategory: "L",
            topViewController: "CartViewController", roots: roots ?? [tree], ancestors: ancestors,
            viewCount: 5, isTruncated: false
        )
    }

    static func png(width: Int, height: Int) -> Data {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    private func describeRequests() -> [ScreenDescriptionRequest] {
        inspector.sent.compactMap { entry -> ScreenDescriptionRequest? in
            if case .describeScreen(let request) = entry.command { return request }
            return nil
        }
    }

    // MARK: Access

    func test_nothing_reaches_an_app_while_access_is_off() async throws {
        inspector.accessLevel = .off
        let result = try await call("get_screen")
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("turned off"), result.text)
        XCTAssertTrue(inspector.sent.isEmpty)
        XCTAssertTrue(inspector.toolCalls.isEmpty)
    }

    func test_read_only_access_reads_but_does_not_change() async throws {
        inspector.accessLevel = .readOnly
        inspector.answer = { _, _ in .screenDescription(Self.cartScreen()) }
        let read = try await call("get_screen")
        XCTAssertFalse(read.isError, read.text)

        for tool in MCPToolbox.definitions where tool.changesApp {
            let sentBefore = inspector.sent.count
            let result = try await call(tool.name, ["view": 3, "property": "alpha", "value": 0.5, "action": "pop",
                                                    "language": "fr", "url": "shop://cart", "key": "k", "bundle_id": "b",
                                                    "constraint": 9, "constant": 1])
            XCTAssertTrue(result.isError, tool.name)
            XCTAssertTrue(result.text.contains("read-only"), result.text)
            XCTAssertEqual(inspector.sent.count, sentBefore, "\(tool.name) reached the app")
        }
        XCTAssertTrue(inspector.relaunches.isEmpty)
    }

    func test_every_reading_tool_is_marked_as_such() {
        let changing = Set(MCPToolbox.definitions.filter(\.changesApp).map(\.name))
        XCTAssertEqual(changing, ["set_property", "set_constraint", "navigate", "set_language", "open_url",
                                  "set_user_default", "relaunch_app", "test_localizations",
                                  "apply_source_change", "undo_changes", "redo_changes", "run_ui_matrix", "device_control",
                                  "trace_pause", "trace_clear", "curl_capture", "network_capture", "network_pin", "network_repeat", "network_save_filter", "trace_mark", "capture_launch", "mock_set", "mock_clear",
                                  "throttle", "response_contract", "run_scenario", "save_link"])
        XCTAssertEqual(Set(MCPToolbox.definitions.map(\.name)).count, MCPToolbox.definitions.count)
    }

    func test_an_unknown_tool_is_nil_and_tool_calls_are_noted() async throws {
        let nothing = await toolbox().call("teleport", arguments: [:])
        XCTAssertNil(nothing)
        _ = try await call("list_apps")
        XCTAssertEqual(inspector.toolCalls, ["list_apps"])
    }

    // MARK: Choosing the app

    func test_the_only_app_is_used_without_being_named() async throws {
        inspector.answer = { _, _ in .screenDescription(Self.cartScreen()) }
        _ = try await call("get_screen")
        XCTAssertEqual(inspector.sent.map(\.appID), ["peer-shop"])
    }

    func test_with_several_apps_the_one_shown_in_voly_is_the_default() async throws {
        let shownNotes = MCPApp(
            id: "peer-notes", name: "Notes", bundleIdentifier: "com.example.notes", pid: 200,
            simulatorUDID: "SIM-1", simulatorName: "iPhone 16", isShownInVoly: true
        )
        inspector.appList = [FakeInspector.shop, shownNotes]
        inspector.answer = { _, _ in .screenDescription(Self.cartScreen()) }
        _ = try await call("get_screen")
        _ = try await call("get_screen", ["app": "com.example.shop"])
        _ = try await call("get_screen", ["app": "NOTES"])
        _ = try await call("get_screen", ["app": 100])
        XCTAssertEqual(inspector.sent.map(\.appID), ["peer-notes", "peer-shop", "peer-notes", "peer-shop"])
    }

    func test_several_apps_and_none_shown_asks_which() async throws {
        inspector.appList = [FakeInspector.shop, FakeInspector.notes]
        let result = try await call("get_screen")
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("com.example.shop") && result.text.contains("com.example.notes"), result.text)
        let wrong = try await call("get_screen", ["app": "com.example.nope"])
        XCTAssertTrue(wrong.isError)
        XCTAssertTrue(wrong.text.contains("No inspectable app matches"), wrong.text)
    }

    func test_no_app_explains_how_to_get_one() async throws {
        inspector.appList = []
        let result = try await call("get_screen")
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("No inspectable app is running"), result.text)
    }

    func test_list_apps_shows_simulators_apps_and_what_needs_a_relaunch() async throws {
        let text = try await call("list_apps").text
        XCTAssertTrue(text.contains("- iPhone 16, iOS 18.3 (SIM-1): apps launched here are inspectable"), text)
        XCTAssertTrue(text.contains("com.example.legacy"), text)
        XCTAssertTrue(text.contains("- Shop  bundle=com.example.shop  pid=100  simulator=iPhone 16"), text)
    }

    // MARK: Reading

    func test_get_screen_passes_its_options_on_and_reports_tree_and_problems() async throws {
        inspector.answer = { _, _ in .screenDescription(Self.cartScreen()) }
        let text = try await call("get_screen", ["root": "#2", "max_depth": 3, "include_hidden": true]).text
        XCTAssertEqual(describeRequests(), [ScreenDescriptionRequest(rootID: 2, maxDepth: 3, includeHidden: true)])
        XCTAssertTrue(text.hasPrefix("Shop (com.example.shop) in iPhone 16\n"), text)
        XCTAssertTrue(text.contains("UILabel #3 16,100 200×24 \"Your cart\" font=System Bold 20 id=cart.title"), text)
        XCTAssertTrue(text.contains("~ \"Espresso beans\" value=\"2\" staticText"), text)
        XCTAssertTrue(text.contains("Possible problems (1):\n- text truncated: UIButton #4 \"Check out\""), text)
    }

    func test_get_view_gathers_layout_constraints_properties_and_source() async throws {
        var label = Self.node(3, "UILabel", (16, 100, 200, 24)) { $0.text = "Your cart" }
        label.layout = LayoutDetails(
            bounds: CGRectCodable(x: 0, y: 0, width: 200, height: 24), usesAutoLayout: true,
            intrinsicWidth: 96, intrinsicHeight: 24, huggingHorizontal: 251, huggingVertical: 250,
            compressionResistanceHorizontal: 750, compressionResistanceVertical: 750,
            safeAreaInsets: .zero, layoutMargins: .zero
        )
        let screen = Self.cartScreen(
            ancestors: [ViewAncestor(id: 1, className: "UIWindow", viewController: nil),
                        ViewAncestor(id: 2, className: "UIView", viewController: "CartViewController")],
            roots: [label]
        )
        inspector.answer = { command, _ in
            switch command {
            case .describeScreen: return .screenDescription(screen)
            case .getConstraints:
                return .constraints([
                    ConstraintNode(id: 60, firstItemID: 3, firstAttribute: .leading, relation: .equal, secondItemID: 2,
                                   secondAttribute: .leading, constant: 16, multiplier: 1, priority: 750, identifier: "title-leading",
                                   isActive: true, ownerID: 2, isSystemGenerated: false,
                                   summary: "UILabel.leading = UIView.leading × 1.0 + 16.0 @750.0"),
                    ConstraintNode(id: 61, firstItemID: 4, firstAttribute: .top, relation: .greaterThanOrEqual, secondItemID: 3,
                                   secondAttribute: .bottom, constant: 8, multiplier: 1, priority: 1000, identifier: nil,
                                   isActive: false, ownerID: 2, isSystemGenerated: true,
                                   summary: "UIButton.top >= UILabel.bottom × 1.0 + 8.0 @1000.0"),
                ])
            case .getProperties:
                return .properties(PropertyBag(
                    objectID: 3,
                    view: ["alpha": .double(1), "backgroundColor": .null],
                    layer: ["cornerRadius": .double(4)],
                    custom: [
                        CustomPropDescriptor(name: "numberOfLines", declaredType: .int, isReadOnly: false,
                                             source: .runtimeObjC, currentValue: .int(1)),
                        CustomPropDescriptor(name: "hasContent", declaredType: .bool, isReadOnly: true,
                                             source: .runtimeObjC, currentValue: .bool(true)),
                        CustomPropDescriptor(name: "attributedText", declaredType: .unknown, isReadOnly: false,
                                             source: .runtimeObjC, currentValue: .null),
                    ]
                ))
            case .resolveSource:
                return .sourceInfo(SourceInfo(className: "CartViewController", moduleName: "Shop", dsymUUID: nil,
                                              guessedRelativePath: nil))
            default: return .ack
            }
        }
        let text = try await call("get_view", ["view": 3]).text
        XCTAssertEqual(describeRequests(), [ScreenDescriptionRequest(rootID: 3, maxDepth: 1)])
        XCTAssertTrue(text.contains("Inside: UIWindow #1 › UIView #2 (CartViewController)"), text)
        XCTAssertTrue(text.contains("View controller: CartViewController"), text)
        XCTAssertTrue(text.contains("Layout: Auto Layout; bounds 0,0 200×24; intrinsic size 96×24; hugging H251 V250"), text)
        XCTAssertTrue(text.contains("- #60 Leading to UIView.leading + 16 (view #2) @750 \"title-leading\""), text)
        XCTAssertTrue(text.contains("- #61 (of view #4) Top ≥ UILabel.bottom + 8 (this view) [system] [inactive]"), text)
        XCTAssertTrue(text.contains("view: alpha=1, backgroundColor=nil"), text)
        XCTAssertTrue(text.contains("layer: cornerRadius=4"), text)
        XCTAssertTrue(text.contains("class-specific: numberOfLines=1, hasContent=true (read-only)"), text)
        XCTAssertFalse(text.contains("attributedText"), "unset values are left out")
        XCTAssertTrue(text.contains("- /src/CartViewController.swift:42  CartViewController (the view controller that owns it)"), text)

        let withoutSource = try await call("get_view", ["view": 3, "source": false]).text
        XCTAssertFalse(withoutSource.contains("Source"), withoutSource)
    }

    func test_text_typed_into_a_secure_field_is_not_passed_on() async throws {
        let field = Self.node(9, "UITextField", (16, 300, 361, 34)) {
            $0.text = "(secure text, 7 characters)"
            $0.state = ["secure"]
        }
        inspector.answer = { command, _ in
            switch command {
            case .describeScreen: return .screenDescription(Self.cartScreen(roots: [field]))
            case .getProperties:
                return .properties(PropertyBag(objectID: 9, view: [:], layer: [:], custom: [
                    CustomPropDescriptor(name: "text", declaredType: .string, isReadOnly: false,
                                         source: .runtimeObjC, currentValue: .string("hunter2")),
                    CustomPropDescriptor(name: "placeholder", declaredType: .string, isReadOnly: false,
                                         source: .runtimeObjC, currentValue: .string("Password")),
                ]))
            default: return .constraints([])
            }
        }
        let text = try await call("get_view", ["view": 9, "source": false]).text
        XCTAssertFalse(text.contains("hunter2"), text)
        XCTAssertTrue(text.contains("text=(hidden: secure text), placeholder=\"Password\""), text)
        XCTAssertTrue(text.contains("[secure]"), text)
    }

    // MARK: Apps still running an older agent

    /// What an agent from before screen descriptions answers to one.
    private static let cannotDecode = InspectorError.internal("The data couldn’t be read because it isn’t in the correct format.")

    private func describeCommandsSent() -> Int {
        inspector.sent.filter {
            if case .describeScreen = $0.command { return true } else { return false }
        }.count
    }

    func test_list_apps_marks_an_app_whose_agent_cannot_describe_screens() async throws {
        inspector.appList = [FakeInspector.shop, FakeInspector.notes]
        inspector.answer = { command, appID in
            guard case .describeScreen(let request) = command else { return .ack }
            XCTAssertEqual(request.rootID, .max, "the check must not walk or change anything in the app")
            XCTAssertFalse(request.includeAccessibility)
            if appID == "peer-shop" { throw Self.cannotDecode }
            throw InspectorError.objectGone(.max)       // a current agent: "no such view"
        }
        let text = try await call("list_apps").text
        XCTAssertTrue(text.contains("bundle=com.example.shop  pid=100  simulator=iPhone 16  [older Voly agent: relaunch to read its screen]"), text)
        XCTAssertFalse(text.contains("bundle=com.example.notes  pid=200  simulator=iPhone 16  ["), text)
        XCTAssertTrue(text.contains("Run from Xcode") && text.contains("relaunch_app"), text)
    }

    func test_list_apps_says_nothing_when_every_agent_is_current_or_silent() async throws {
        inspector.appList = [FakeInspector.shop, FakeInspector.notes]
        inspector.answer = { _, appID in
            if appID == "peer-shop" { throw InspectorError.objectGone(.max) }
            try await Task.sleep(for: .seconds(30))     // paused in the debugger: unknown, not outdated
            return .ack
        }
        let started = Date()
        let text = try await call("list_apps").text
        XCTAssertFalse(text.contains("older Voly agent"), text)
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    func test_reading_the_screen_of_an_outdated_app_explains_and_stops_asking_it() async throws {
        inspector.answer = { command, _ in
            if case .describeScreen = command { throw Self.cannotDecode }
            return .ack
        }
        // One toolbox throughout: what it learns about an app is remembered.
        let tools = toolbox()
        let first = await tools.call("get_screen", arguments: [:])
        XCTAssertEqual(first?.isError, true)
        XCTAssertTrue(first?.text.contains("from before Voly was updated") ?? false, first?.text ?? "")
        XCTAssertTrue(first?.text.contains("Run it again from Xcode") ?? false)
        XCTAssertTrue(first?.text.contains("relaunch_app") ?? false)
        let sentAfterFirst = describeCommandsSent()

        for tool in ["get_screen", "find_views", "get_view"] {
            let again = await tools.call(tool, arguments: ["view": 3, "text": "cart"])
            XCTAssertEqual(again?.isError, true, tool)
            XCTAssertTrue(again?.text.contains("from before Voly was updated") ?? false, tool)
        }
        XCTAssertEqual(describeCommandsSent(), sentAfterFirst, "an app known to be outdated is not asked again")

        // What an older agent can do still goes through.
        let state = await tools.call("get_app_state", arguments: [:])
        XCTAssertEqual(state?.isError, false)
    }

    func test_a_failure_inside_a_current_agent_is_not_mistaken_for_an_old_one() async throws {
        inspector.answer = { command, _ in
            guard case .describeScreen(let request) = command else { return .ack }
            if request.rootID == .max { throw InspectorError.objectGone(.max) }
            throw InspectorError.internal("layout pass failed")
        }
        let result = try await call("get_screen")
        XCTAssertTrue(result.isError)
        XCTAssertEqual(result.text, "Shop couldn't describe its screen: layout pass failed")
    }

    func test_a_view_that_is_gone_says_to_read_the_screen_again() async throws {
        inspector.answer = { _, _ in throw InspectorError.objectGone(77) }
        let result = try await call("get_view", ["view": 77])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("#77") && result.text.contains("get_screen"), result.text)
    }

    func test_an_app_that_never_answers_times_out_with_a_likely_reason() async throws {
        inspector.answer = { _, _ in
            try await Task.sleep(for: .seconds(30))
            return .ack
        }
        let started = Date()
        let result = try await call("get_screen", timeout: .milliseconds(200))
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("paused in the debugger"), result.text)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func test_find_views_by_text_class_identifier_and_point() async throws {
        inspector.answer = { _, _ in .screenDescription(Self.cartScreen()) }
        let byText = try await call("find_views", ["text": "CART"]).text
        XCTAssertTrue(byText.contains("1 match:\nUILabel #3"), byText)
        XCTAssertTrue(byText.contains("— in CartViewController"), byText)

        let swiftUI = try await call("find_views", ["text": "espresso"]).text
        XCTAssertTrue(swiftUI.contains("~ \"Espresso beans\""), swiftUI)
        XCTAssertTrue(swiftUI.contains("inside _UIHostingView<CartRow> #5"), swiftUI)

        let byClass = try await call("find_views", ["class_name": "button"]).text
        XCTAssertTrue(byClass.contains("UIButton #4") && !byClass.contains("UILabel #3"), byClass)

        let byIdentifier = try await call("find_views", ["accessibility_id": "row."]).text
        XCTAssertTrue(byIdentifier.contains("id=row.beans"), byIdentifier)

        let atPoint = try await call("find_views", ["x": 30, "y": 710]).text
        let lines = atPoint.split(separator: "\n")
        XCTAssertTrue(lines[0].contains("innermost first"), atPoint)
        XCTAssertTrue(lines[1].hasPrefix("UIButton #4"), atPoint)
        XCTAssertTrue(lines.last?.hasPrefix("UIWindow #1") ?? false, atPoint)

        let problems = try await call("find_views", ["problems_only": true]).text
        XCTAssertTrue(problems.contains("1 match") && problems.contains("UIButton #4"), problems)

        let none = try await call("find_views", ["text": "wishlist"]).text
        XCTAssertEqual(none, "No matching views on the current screen.")
        let empty = try await call("find_views")
        XCTAssertTrue(empty.isError)
    }

    func test_selection_is_read_from_voly_and_set_in_voly() async throws {
        let nothing = try await call("get_selection").text
        XCTAssertTrue(nothing.contains("Nothing is selected"), nothing)

        inspector.selected = ("peer-shop", 3)
        inspector.answer = { command, _ in
            if case .describeScreen = command { return .screenDescription(Self.cartScreen()) }
            throw InspectorError.unavailable("not in this test")
        }
        let selected = try await call("get_selection", ["source": false]).text
        XCTAssertTrue(selected.hasPrefix("Selected in Voly (Shop):"), selected)
        XCTAssertEqual(describeRequests().last?.rootID, 3)

        let chosen = try await call("select_view", ["view": 4])
        XCTAssertFalse(chosen.isError, chosen.text)
        XCTAssertEqual(inspector.selections.map(\.0), [4])
        XCTAssertEqual(inspector.selections.map(\.1), ["peer-shop"])
    }

    // MARK: Screenshots

    func test_screenshots_are_scaled_down_and_say_how_points_map_to_pixels() async throws {
        let capture = Self.png(width: 1179, height: 2556)
        inspector.answer = { command, _ in
            switch command {
            case .captureScreenshot:
                return .screenshot(ScreenshotImage(png: capture, pixelWidth: 1179, pixelHeight: 2556, scale: 3, orientation: .portrait))
            case .screenInfo:
                return .screenInfo(ScreenInfo(orientation: .portrait, scale: 3))
            default: return .ack
            }
        }
        let app = try await call("screenshot", ["max_dimension": 852])
        XCTAssertTrue(app.text.contains("393×852 px (scaled down from 1179×2556). 1 pt = 1.00 px"), app.text)
        guard case .image(let base64, let mime)? = app.content.last else { return XCTFail("no image") }
        XCTAssertEqual(mime, "image/png")
        let fitted = try XCTUnwrap(MCPImage.fit(png: try XCTUnwrap(Data(base64Encoded: base64)), maxDimension: 10_000))
        XCTAssertEqual([fitted.width, fitted.height], [393, 852])

        _ = try await call("screenshot", ["view": 4])
        guard case .captureScreenshot(.view(4))? = inspector.sent.last?.command else {
            return XCTFail("a view id alone means target=view")
        }

        let simulator = try await call("screenshot", ["target": "simulator"])
        XCTAssertTrue(simulator.text.contains("the whole display of iPhone 16"), simulator.text)
        XCTAssertTrue(simulator.text.contains("120×260 px"), simulator.text)

        let bad = try await call("screenshot", ["target": "moon"])
        XCTAssertTrue(bad.isError)
    }

    func test_images_within_the_limit_are_left_alone() throws {
        let small = Self.png(width: 100, height: 50)
        let fitted = try XCTUnwrap(MCPImage.fit(png: small, maxDimension: 200))
        XCTAssertEqual(fitted.png, small)
        XCTAssertNil(MCPImage.fit(png: Data("not a png".utf8), maxDimension: 200))
    }

    // MARK: Changing

    private func answerWithProperties() {
        inspector.answer = { command, _ in
            switch command {
            case .getProperties:
                return .properties(PropertyBag(
                    objectID: 3,
                    view: ["alpha": .double(1), "isHidden": .bool(false), "backgroundColor": .null,
                           "tintColor": .color(CGColorCodable(red: 0, green: 0, blue: 1, alpha: 1))],
                    layer: ["cornerRadius": .double(0),
                            "shadowOffset": .size(CGSizeCodable(width: 0, height: -3))],
                    custom: [
                        CustomPropDescriptor(name: "text", declaredType: .string, isReadOnly: false,
                                             source: .runtimeObjC, currentValue: .string("Your cart")),
                        CustomPropDescriptor(name: "highlightedTextColor", declaredType: .color, isReadOnly: false,
                                             source: .runtimeObjC, currentValue: .null),
                        CustomPropDescriptor(name: "hasContent", declaredType: .bool, isReadOnly: true,
                                             source: .runtimeObjC, currentValue: .bool(true)),
                    ]
                ))
            default: return .ack
            }
        }
    }

    private func lastPropertyRequest() -> SetPropertyRequest? {
        for entry in inspector.sent.reversed() {
            if case .setProperty(let request) = entry.command { return request }
        }
        return nil
    }

    func test_set_property_shapes_the_value_like_the_property() async throws {
        answerWithProperties()
        var result = try await call("set_property", ["view": 3, "property": "tintColor", "value": "#FF3B30"])
        XCTAssertFalse(result.isError, result.text)
        var request = try XCTUnwrap(lastPropertyRequest())
        XCTAssertEqual(request.scope, .view)
        XCTAssertEqual(request.change.value, .color(CGColorCodable(red: 1, green: 59.0 / 255, blue: 48.0 / 255, alpha: 1)))
        XCTAssertEqual(inspector.changedApps, ["peer-shop"])

        result = try await call("set_property", ["view": 3, "property": "cornerRadius", "value": 12])
        request = try XCTUnwrap(lastPropertyRequest())
        XCTAssertEqual(request.scope, .layer)
        XCTAssertEqual(request.change.value, .double(12))

        result = try await call("set_property", ["view": 3, "property": "text", "value": "#FFF is a color"])
        request = try XCTUnwrap(lastPropertyRequest())
        XCTAssertEqual(request.scope, .custom)
        XCTAssertEqual(request.change.value, .string("#FFF is a color"), "a string property keeps strings as they are")

        result = try await call("set_property", ["view": 3, "property": "highlightedTextColor", "value": "#0F08"])
        XCTAssertFalse(result.isError, result.text)
        result = try await call("set_property", ["view": 3, "property": "shadowOffset", "value": ["width": 2, "height": 4]])
        XCTAssertEqual(lastPropertyRequest()?.change.value, .size(CGSizeCodable(width: 2, height: 4)))
        result = try await call("set_property", ["view": 3, "property": "backgroundColor", "value": "#00FF0080"])
        XCTAssertEqual(lastPropertyRequest()?.change.value, .color(CGColorCodable(red: 0, green: 1, blue: 0, alpha: 128.0 / 255)))
    }

    func test_set_property_refuses_what_cannot_work_and_says_why() async throws {
        answerWithProperties()
        let wrongType = try await call("set_property", ["view": 3, "property": "alpha", "value": "half"])
        XCTAssertTrue(wrongType.isError)
        XCTAssertEqual(wrongType.text, "alpha takes a number.")
        let readOnly = try await call("set_property", ["view": 3, "property": "hasContent", "value": false])
        XCTAssertEqual(readOnly.text, "hasContent is read-only.")
        let unknown = try await call("set_property", ["view": 3, "property": "sparkle", "value": 1])
        XCTAssertTrue(unknown.text.contains("no settable property \"sparkle\"") && unknown.text.contains("cornerRadius"), unknown.text)
        XCTAssertNil(lastPropertyRequest())
        XCTAssertTrue(inspector.changedApps.isEmpty)
    }

    func test_set_constraint_needs_something_to_change() async throws {
        let nothing = try await call("set_constraint", ["view": 3, "constraint": 60])
        XCTAssertTrue(nothing.isError)
        let changed = try await call("set_constraint", ["view": 3, "constraint": 60, "constant": 24, "active": false])
        XCTAssertFalse(changed.isError, changed.text)
        guard case .setConstraint(let request)? = inspector.sent.first(where: {
            if case .setConstraint = $0.command { return true } else { return false }
        })?.command else { return XCTFail("no constraint request") }
        XCTAssertEqual(request.constraintID, 60)
        XCTAssertEqual(request.anchorObjectID, 3)
        XCTAssertEqual(request.change.constant, 24)
        XCTAssertEqual(request.change.isActive, false)
        XCTAssertNil(request.change.priority)
    }

    func test_navigation_that_cannot_happen_is_an_error_with_the_reason() async throws {
        inspector.answer = { _, _ in
            .navigationResult(NavigationResult(action: .pop, performed: false, message: "Already at the root screen.",
                                               state: .unavailable))
        }
        let result = try await call("navigate", ["action": "pop"])
        XCTAssertTrue(result.isError)
        XCTAssertEqual(result.text, "Not done: Already at the root screen.")
        let bad = try await call("navigate", ["action": "sideways"])
        XCTAssertTrue(bad.isError)
    }

    func test_set_language_follows_the_language_unless_told_otherwise() async throws {
        inspector.answer = { _, _ in
            .localization(LocalizationState(
                available: [LocalizationLanguage(code: "ar", displayName: "Arabic", isRightToLeft: true)],
                developmentLanguage: "en", systemLanguage: "en", activeOverride: "ar", layoutDirectionMode: .followLanguage,
                isLayoutRightToLeft: true, interceptedLookups: [], lastRefresh: nil
            ))
        }
        let result = try await call("set_language", ["language": "ar"])
        XCTAssertTrue(result.text.contains("ar (set through Voly); layout is right-to-left"), result.text)
        _ = try await call("set_language", ["language": "system"])
        _ = try await call("set_language", ["language": "ar", "layout_direction": "left_to_right"])
        let requests = inspector.sent.compactMap { entry -> LocalizationOverrideRequest? in
            if case .setLocalizationOverride(let request) = entry.command { return request }
            return nil
        }
        XCTAssertEqual(requests, [
            LocalizationOverrideRequest(language: "ar", layoutDirectionMode: .followLanguage, refreshUI: true),
            LocalizationOverrideRequest(language: nil, layoutDirectionMode: .system, refreshUI: true),
            LocalizationOverrideRequest(language: "ar", layoutDirectionMode: .leftToRight, refreshUI: true),
        ])
    }

    func test_user_defaults_are_listed_filtered_set_and_removed() async throws {
        inspector.answer = { command, _ in
            if case .userDefaultsList = command {
                return .userDefaults([
                    UserDefaultsItem(suite: "standard", key: "onboarding.done", type: .bool, value: .bool(true)),
                    UserDefaultsItem(suite: "standard", key: "cart.count", type: .int, value: .int(3)),
                ])
            }
            return .ack
        }
        let listed = try await call("get_user_defaults", ["contains": "CART"]).text
        XCTAssertEqual(listed, "1 of 2 keys:\ncart.count (int) = 3")
        _ = try await call("set_user_default", ["key": "cart.count", "value": 5])
        _ = try await call("set_user_default", ["key": "cart.count", "value": nil])
        guard case .userDefaultsSet(let set) = inspector.sent[1].command,
              case .userDefaultsDelete(_, let removed) = inspector.sent[2].command
        else { return XCTFail("\(inspector.sent.map(\.command))") }
        XCTAssertEqual(set.value, .int(5))
        XCTAssertEqual(removed, "cart.count")
    }

    func test_relaunch_goes_to_the_simulator_the_app_is_in() async throws {
        let result = try await call("relaunch_app", ["bundle_id": "com.example.shop"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(inspector.relaunches.map(\.0), ["com.example.shop"])
        XCTAssertEqual(inspector.relaunches.map(\.1), ["SIM-1"])
        XCTAssertTrue(result.text.contains("pid=4242"), "reports the new process, not the one it replaced: \(result.text)")
        let unknown = try await call("relaunch_app", ["bundle_id": "com.example.shop", "simulator": "iPad"])
        XCTAssertTrue(unknown.isError)
    }

    func test_hex_colors() {
        XCTAssertEqual(MCPToolbox.color(hex: "#fff"), CGColorCodable(red: 1, green: 1, blue: 1, alpha: 1))
        XCTAssertEqual(MCPToolbox.color(hex: "#00000000"), CGColorCodable(red: 0, green: 0, blue: 0, alpha: 0))
        XCTAssertNil(MCPToolbox.color(hex: "red"))
        XCTAssertNil(MCPToolbox.color(hex: "#12345"))
    }
}

extension MCPToolboxTests {
    func test_missing_value_must_not_delete_a_default() async throws {
        let result = try await call("set_user_default", ["key": "demo.mode"])
        XCTAssertTrue(result.isError && inspector.sent.isEmpty, "Unexpected result: \(result.text) • \(inspector.sent)")
    }

    func test_duplicate_bundle_must_not_pick_first_for_write() async throws {
        let another = MCPApp(id: "peer-second", name: "Shop", bundleIdentifier: "com.example.shop",
                             pid: 101, simulatorUDID: "SIM-2", simulatorName: "iPhone 17", isShownInVoly: false)
        inspector.appList = [FakeInspector.shop, another]
        let result = try await call("set_user_default", ["app": "com.example.shop", "key": "demo.mode", "value": true])
        XCTAssertTrue(result.isError && inspector.sent.isEmpty, "Unexpected result: \(result.text) • \(inspector.sent)")
    }

    func test_explicit_null_and_specific_target_still_work() async throws {
        let another = MCPApp(id: "peer-second", name: "Shop", bundleIdentifier: "com.example.shop",
                             pid: 101, simulatorUDID: "SIM-2", simulatorName: "iPhone 17", isShownInVoly: false)
        inspector.appList = [FakeInspector.shop, another]
        let result = try await call("set_user_default", ["app": "peer-second", "key": "demo.mode", "value": nil])
        XCTAssertFalse(result.isError)
        XCTAssertEqual(inspector.sent.map(\.appID), ["peer-second"])
        guard case .userDefaultsDelete(_, "demo.mode")? = inspector.sent.first?.command else { return XCTFail(result.text) }
    }

    func test_ambiguous_names_and_pids_require_a_handle_even_when_one_app_is_shown() async throws {
        let shown = MCPApp(id: "peer-second", name: "Shop", bundleIdentifier: "com.example.shop",
                           pid: 100, simulatorUDID: "SIM-2", simulatorName: "iPhone 16", isShownInVoly: true)
        inspector.appList = [FakeInspector.shop, shown]
        for app: JSONValue in ["Shop", "com.example.shop", 100] {
            let result = try await call("set_user_default", ["app": app, "key": "demo.mode", "value": true])
            XCTAssertTrue(result.isError)
            XCTAssertTrue(result.text.contains("handle=peer-shop") && result.text.contains("handle=peer-second"), result.text)
        }
        XCTAssertTrue(inspector.sent.isEmpty)
        let listed = try await call("list_apps").text
        XCTAssertTrue(listed.contains("handle=peer-shop") && listed.contains("handle=peer-second"), listed)
    }

    func test_invalid_explicit_targets_cannot_fall_back_to_the_default() async throws {
        let write = try await call("set_user_default", ["app": false, "key": "demo.mode", "value": nil])
        XCTAssertTrue(write.isError && inspector.sent.isEmpty)
        let relaunch = try await call("relaunch_app", ["bundle_id": "com.example.shop", "simulator": false])
        XCTAssertTrue(relaunch.isError && inspector.relaunches.isEmpty)
    }

    func test_relaunch_needs_a_unique_device_including_apps_without_agents() async throws {
        let second = MCPSimulator(
            udid: "SIM-2", name: "iPhone 16", runtime: "iOS 18.3", integration: "active",
            isIntegrationActive: true, appsWithoutAgent: ["com.example.shop"]
        )
        inspector.simulators = [FakeInspector.phone, second]
        let implicit = try await call("relaunch_app", ["bundle_id": "com.example.shop"])
        XCTAssertTrue(implicit.isError && implicit.text.contains("SIM-1") && implicit.text.contains("SIM-2"), implicit.text)
        let byName = try await call("relaunch_app", ["bundle_id": "com.example.shop", "simulator": "iPhone 16"])
        XCTAssertTrue(byName.isError && inspector.relaunches.isEmpty)
        let byUDID = try await call("relaunch_app", ["bundle_id": "com.example.shop", "simulator": "SIM-1"])
        XCTAssertFalse(byUDID.isError, byUDID.text)
        XCTAssertEqual(inspector.relaunches.map(\.1), ["SIM-1"])
    }
}

extension MCPToolboxTests {
    func test_scoped_permission_does_not_leak_across_peers_or_expose_preferences() async throws {
        inspector.appList = [FakeInspector.shop, FakeInspector.notes]
        inspector.accessLevel = .readOnly
        inspector.temporaryWriteTarget = FakeInspector.shop.id
        inspector.showsPreferenceValues = false
        inspector.answer = { command, _ in
            if case .userDefaultsList = command {
                return .userDefaults([.init(suite: "standard", key: "profile", type: .string, value: .string("private-value"))])
            }
            return .ack
        }
        let denied = try await call("set_user_default", ["app": "peer-notes", "key": "cart", "value": "001"])
        let allowed = try await call("set_user_default", ["app": "peer-shop", "key": "cart", "value": "001"])
        let list = try await call("get_user_defaults", ["app": "peer-shop"])
        XCTAssertTrue(denied.isError)
        XCTAssertFalse(allowed.isError, allowed.text)
        XCTAssertEqual(inspector.sent.map(\.appID), ["peer-shop", "peer-shop"])
        XCTAssertTrue(list.text.contains("profile"))
        XCTAssertFalse(list.text.contains("private-value"))
        inspector.temporaryWriteTarget = nil
        let revoked = try await call("set_user_default", ["app": "peer-shop", "key": "cart", "value": nil])
        XCTAssertTrue(revoked.isError)
        XCTAssertEqual(inspector.sent.count, 2)
    }

    func test_snapshots_pair_unique_identifiers_across_processes_and_expire() async throws {
        let tools = toolbox()
        inspector.appList = [FakeInspector.shop, FakeInspector.notes]
        inspector.answer = { _, app in
            if app == "peer-shop" { return .screenDescription(Self.cartScreen()) }
            let title = Self.node(903, "UILabel", (4, 100, 160, 40)) {
                $0.accessibilityIdentifier = "cart.title"
                $0.text = "Do not retain this"
                $0.font = "System Bold 18"
            }
            return .screenDescription(Self.cartScreen(roots: [title]))
        }
        let result = await tools.call("snapshot_screen", arguments: ["app": "peer-shop"])
        let id = try XCTUnwrap(result?.structuredContent?["snapshot"])
        let diff = await tools.call("diff_screen", arguments: ["app": "peer-notes", "snapshot": id])
        XCTAssertEqual(diff?.json["structuredContent"]?["matched"], 1)
        XCTAssertEqual(diff?.structuredContent?["partial"], true)
        let text = try XCTUnwrap(diff?.text)
        XCTAssertTrue(text.contains("cart.title") && text.contains("font") && text.contains("text changed"), text)
        XCTAssertFalse(text.contains("Do not retain"))
        for _ in 0..<16 { _ = await tools.call("snapshot_screen", arguments: ["app": "peer-notes"]) }
        let expired = await tools.call("diff_screen", arguments: ["app": "peer-notes", "snapshot": id])
        XCTAssertEqual(expired?.isError, true)
    }

    func test_wait_requires_a_single_stable_match_and_record_collects_frames() async throws {
        inspector.answer = { _, _ in .screenDescription(Self.cartScreen()) }
        let stable = try await call("wait_for_view", ["accessibility_id": "cart.title"])
        XCTAssertEqual(stable.structuredContent?["view"], 3)
        XCTAssertGreaterThanOrEqual(describeRequests().count, 2)
        let bad = try await call("wait_for_view", ["text": "not on screen", "timeout_ms": 250])
        XCTAssertTrue(bad.isError && bad.text.contains("Last count: 0"), bad.text)
        let record = try await call("record_layout", ["view": 1, "duration_ms": 250])
        let frames = try XCTUnwrap(record.structuredContent?["samples"]?.arrayValue)
        XCTAssertGreaterThanOrEqual(frames.count, 2)
        XCTAssertEqual(frames.first?["visible"]?["height"]?.intValue, 852)
        XCTAssertGreaterThanOrEqual(frames.last?["ms"]?.intValue ?? 0, 240)
    }

    func test_language_test_restores_on_failure_and_releases_the_app() async throws {
        actor ScreenReads {
            var count = 0
            func next() -> Int { count += 1; return count }
        }
        let screens = ScreenReads()
        inspector.answer = { command, _ in
            if case .describeScreen = command {
                guard await screens.next() == 1 else { throw InspectorError.unavailable("Screen lost") }
                return .screenDescription(Self.cartScreen())
            }
            var language: String? = nil
            var mode: LayoutDirectionMode = .system
            if case .setLocalizationOverride(let request) = command {
                language = request.language
                mode = request.layoutDirectionMode
            }
            return .localization(LocalizationState(
                available: [LocalizationLanguage(code: "ar", displayName: "Arabic", isRightToLeft: true)],
                developmentLanguage: "en", systemLanguage: "en", activeOverride: language, layoutDirectionMode: mode,
                isLayoutRightToLeft: language == "ar", interceptedLookups: [], lastRefresh: nil))
        }
        let tools = toolbox()
        let result = await tools.call("test_localizations", arguments: ["languages": ["ar"]])
        XCTAssertEqual(result?.isError, true)
        let requests = inspector.sent.compactMap { entry -> LocalizationOverrideRequest? in
            guard case .setLocalizationOverride(let request) = entry.command else { return nil }
            return request
        }
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.first?.language, "ar")
        XCTAssertNil(requests.last?.language)
        XCTAssertEqual(requests.last?.layoutDirectionMode, .system)
        let normal = await tools.call("set_language", arguments: ["language": "system"])
        XCTAssertEqual(normal?.isError, false)
    }

    func test_smart_screenshot_replaces_pixels_and_rejects_unknown_masks() async throws {
        let png = Self.png(width: 393, height: 852)
        inspector.answer = { command, _ in
            if case .captureScreenshot = command {
                return .screenshot(ScreenshotImage(png: png, pixelWidth: 393, pixelHeight: 852, scale: 1, orientation: .portrait))
            }
            return .screenDescription(Self.cartScreen())
        }
        let result = try await call("smart_screenshot")
        let html = try XCTUnwrap(result.structuredContent?["html"]?.stringValue, result.text)
        XCTAssertFalse(html.contains(png.base64EncodedString()))
        XCTAssertFalse(html.contains("Your cart"))
        let encoded = try XCTUnwrap(html.components(separatedBy: "data:image/png;base64,").last?.split(separator: "\"").first)
        let bytes = try XCTUnwrap(Data(base64Encoded: String(encoded)))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 393, height: 852, bitsPerComponent: 8, bytesPerRow: 393*4,
                                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 393, height: 852))
        let pixel = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
        XCTAssertLessThan(pixel[(110 * 393 + 50) * 4 + 2], 128)
        XCTAssertGreaterThan(pixel[(210 * 393 + 50) * 4 + 2], 180)
        let invalid = try await call("smart_screenshot", ["mask_ids": [98765]])
        XCTAssertTrue(invalid.isError)
    }
}

extension MCPToolboxTests {
    func test_matrix_continues_after_motion_rechecks_direction_and_restores_settings() async throws {
        actor Screen {
            var language: String? = "en"
            var direction = LayoutDirectionMode.leftToRight
            var contrast = "disabled"
            var offset = 0.0

            func display(_ args: [String]) -> String {
                if args.count == 5 { contrast = args[4] }
                return contrast
            }

            func answer(_ command: Command) throws -> Response {
                var refresh: LocalizationRefreshResult?
                switch command {
                case .setLocalizationOverride(let request):
                    language = request.language
                    direction = request.layoutDirectionMode
                    offset = 0
                    refresh = .init(updated: 2, unresolved: 0, ambiguous: 0,
                                    notes: language == "fr" ? ["Fixture refresh note."] : [])
                case .localizationState: break
                case .describeScreen:
                    offset += 1
                    let x = language == "fr" ? offset : 0
                    let root = MCPToolboxTests.node(1, "UIWindow", (0, 0, 393, 852), children: [
                        MCPToolboxTests.node(2, "UILabel", (x, 40, 80, 30)) { $0.accessibilityIdentifier = "banner" }
                    ])
                    return .screenDescription(MCPToolboxTests.cartScreen(roots: [root]))
                default: throw ToolError("Unexpected command")
                }
                // Direction reaches the visible view only after layout. Only
                // the initial acknowledgement carries the refresh statistics.
                return .localization(.init(
                    available: ["en", "fr", "ar"].map { .init(code: $0, displayName: $0, isRightToLeft: $0 == "ar") },
                    developmentLanguage: "en", systemLanguage: "en", activeOverride: language,
                    layoutDirectionMode: direction, isLayoutRightToLeft: language == "ar" && offset >= 2,
                    interceptedLookups: [], lastRefresh: refresh))
            }
        }
        let screen = Screen()
        inspector.appList = [.init(id: "peer", name: "Shop", bundleIdentifier: "com.example.shop", pid: 1,
                                   simulatorUDID: UUID().uuidString, simulatorName: "Phone", isShownInVoly: true)]
        inspector.allowsDeviceControls = true
        inspector.answer = { command, _ in try await screen.answer(command) }
        let toolbox = MCPToolbox(inspector: inspector, lab: InspectionLab { _, args, _ in await screen.display(args) })
        let result = await toolbox.call("run_ui_matrix", arguments: [
            "languages": ["fr", "ar"], "contrast": ["high"], "config": ["checks": [["id": "banner", "rule": "exists"]]]
        ])
        let rows = try XCTUnwrap(result?.structuredContent?["results"]?.arrayValue, result?.text ?? "")
        XCTAssertEqual(rows.count, 2)
        let moving = try XCTUnwrap(rows.first)
        XCTAssertEqual(moving["layoutSettled"], false)
        XCTAssertEqual(moving["partial"], true)
        XCTAssertEqual(moving["audit"]?["skipped"], 1)
        XCTAssertEqual(moving["audit"]?["passed"], 0)
        XCTAssertEqual(moving["audit"]?["violations"], 0)
        XCTAssertNil(moving["observedAudit"])
        XCTAssertTrue(result?.text.contains("Layout did not settle") == true)
        XCTAssertTrue(result?.text.contains("Fixture refresh note.") == true)
        let settled = try XCTUnwrap(rows.last)
        XCTAssertEqual(settled["layoutSettled"], true)
        XCTAssertEqual(settled["direction"], "RTL")
        XCTAssertEqual(settled["localization"]?["updated"], 2)
        XCTAssertEqual(settled["partial"], false)
        XCTAssertEqual(settled["audit"]?["passed"], 1)
        XCTAssertEqual(result?.structuredContent?["partial"], true)
        XCTAssertEqual(result?.structuredContent?["restored"], true)
        let language = await screen.language, direction = await screen.direction, contrast = await screen.contrast
        XCTAssertEqual(language, "en")
        XCTAssertEqual(direction, .leftToRight)
        XCTAssertEqual(contrast, "disabled")
    }

    func test_unstable_matrix_omits_issue_report_and_empty_screen_remains_an_error() async throws {
        actor Motion {
            var x = 0.0
            func next() -> Double { x += 1; return x }
        }
        let motion = Motion()
        inspector.allowsReports = true
        inspector.answer = { command, _ in
            guard case .describeScreen = command else { throw ToolError("Unexpected command") }
            let root = Self.node(1, "UIWindow", (await motion.next(), 0, 393, 852))
            return .screenDescription(Self.cartScreen(roots: [root]))
        }
        let result = try await call("run_ui_matrix", ["issue_report": true])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(result.structuredContent?["partial"], true)
        XCTAssertNil(result.structuredContent?["html"])
        XCTAssertTrue(result.text.contains("No issue report was captured"))
        inspector.answer = { _, _ in .screenDescription(Self.cartScreen(roots: [])) }
        let missing = try await call("run_ui_matrix")
        XCTAssertTrue(missing.isError)
        XCTAssertTrue(missing.text.contains("No visible screen"), missing.text)
    }

    func test_matrix_stops_sampling_if_access_is_revoked() async throws {
        inspector.answer = { [weak inspector] command, _ in
            guard let inspector, case .describeScreen = command else { throw ToolError("Unexpected command") }
            // The first read is the baseline, the second is the first layout sample.
            let count = inspector.sent.count
            if count == 2 { inspector.accessLevel = .off }
            let root = Self.node(1, "UIWindow", (Double(count), 0, 393, 852))
            return .screenDescription(Self.cartScreen(roots: [root]))
        }
        let result = try await call("run_ui_matrix")
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("permission was revoked"), result.text)
        XCTAssertEqual(describeRequests().count, 2)
    }

    func test_language_matrix_restores_each_process_and_requires_explicit_handles() async throws {
        inspector.appList = [FakeInspector.shop, FakeInspector.notes]
        inspector.answer = { command, _ in
            if case .describeScreen = command { return .screenDescription(Self.cartScreen()) }
            var language: String?
            var direction: LayoutDirectionMode = .system
            if case .setLocalizationOverride(let request) = command {
                language = request.language
                direction = request.layoutDirectionMode
            }
            return .localization(LocalizationState(
                available: [.init(code: "fr", displayName: "French", isRightToLeft: false)],
                developmentLanguage: "en", systemLanguage: "en", activeOverride: language, layoutDirectionMode: direction,
                isLayoutRightToLeft: false, interceptedLookups: [], lastRefresh: nil))
        }
        let request: JSONValue = ["app": "peer-shop", "languages": ["fr"], "additional_apps": ["peer-notes"]]
        inspector.accessLevel = .readOnly
        inspector.temporaryWriteTarget = "peer-shop"
        let denied = try await call("test_localizations", request)
        XCTAssertTrue(denied.isError)
        inspector.accessLevel = .full
        let invalid = try await call("test_localizations", ["app": "peer-shop", "additional_apps": ["Notes"]])
        XCTAssertTrue(invalid.isError)
        XCTAssertTrue(inspector.sent.isEmpty)
        let matrix = try await call("test_localizations", request)
        XCTAssertFalse(matrix.isError, matrix.text)
        XCTAssertEqual(matrix.structuredContent?["results"]?.arrayValue?.compactMap { $0["app"]?.stringValue },
                       ["peer-shop", "peer-notes"])
        XCTAssertEqual(inspector.sent.compactMap { entry -> String? in
            guard case .setLocalizationOverride(let change) = entry.command else { return nil }
            return entry.appID + "/" + (change.language ?? "system")
        }, ["peer-shop/fr", "peer-shop/system", "peer-notes/fr", "peer-notes/system"])
    }
}

private actor TestNetworkAgent {
    var rule: String?
    var commands: [String] = []
    var requests: [JSONValue] = []
    let produceHit: Bool

    init(produceHit: Bool) { self.produceHit = produceHit }
    func answer(_ command: DebugAction) throws -> Response {
        let input = try JSONValue.parse(Data(command.payload.utf8))
        commands.append(command.name)
        requests.append(input)
        var result: JSONValue = [:]
        switch command.name {
        case "export_curl":
            result = ["method":"POST", "url":"https://local.test/orders?item=a&item=b",
                      "headers":["X-Demo":"O'Brien"], "body":"@literal", "redacted":true]
        case "mock_set": rule = input["rule_id"]?.stringValue
        case "mock_clear":
            if input["rule_id"]?.stringValue == rule { rule = nil }
        case "trace_read":
            let event: JSONValue = [
                "method":"GET", "host":"local.test", "path":"/orders", "id":11, "status":500,
                "duration_ms":301, "mocked":true, "rule_id":.string(produceHit ? rule ?? "old" : "old"),
                "shape":"{\"result\":\"string\"}"
            ]
            result = ["events":[event], "dropped":0, "paused":false, "coverage":"test"]
        default: break
        }
        return .debugResult(.init(name:command.name, payload:String(decoding:result.encoded(),as:UTF8.self)))
    }
}

extension MCPToolboxTests {
    private func useDiagnostics(produceHit: Bool = true) -> TestNetworkAgent {
        let agent = TestNetworkAgent(produceHit: produceHit)
        inspector.appList = [MCPApp(id:"one", name:"Shop", bundleIdentifier:"dev.shop", pid:31,
                                    simulatorUDID:UUID().uuidString, simulatorName:"iPhone", isShownInVoly:true)]
        inspector.allowsDeviceControls = true
        inspector.allowsNetworkRead = true
        inspector.allowsNetworkChanges = true
        inspector.allowsReports = true
        inspector.answer = { command, _ in
            switch command {
            case .debugAction(let action): return try await agent.answer(action)
            case .describeScreen: return .screenDescription(Self.cartScreen())
            case .captureScreenshot:
                return .screenshot(ScreenshotImage(png: Self.png(width: 393, height: 852),
                                                   pixelWidth: 393, pixelHeight: 852, scale: 1, orientation: .portrait))
            case .openURL: return .urlResult(success: true, error: nil)
            default: return .ack
            }
        }
        return agent
    }

    func test_capture_launch_can_recover_a_running_app_without_an_agent_only_on_the_specified_simulator() async throws {
        let udid = UUID().uuidString
        inspector.appList = []
        inspector.simulators = [MCPSimulator(udid: udid, name: "Duo", runtime: "iOS", integration: "on",
                                              isIntegrationActive: true, appsWithoutAgent: ["com.example.shop"])]
        let args: JSONValue = ["bundle_id":"com.example.shop", "simulator":.string(udid)]
        let denied = try await call("capture_launch", args)
        XCTAssertTrue(denied.isError)
        inspector.allowsNetworkRead = true
        inspector.allowsDeviceControls = true
        for invalid: JSONValue in [
            ["bundle_id":"com.example.shop"],
            ["bundle_id":"com.example.shop","simulator":.string(UUID().uuidString)],
            ["bundle_id":"com.example.shop","simulator":.string(udid),"app":"other"],
            ["bundle_id":"com.example.other","simulator":.string(udid)]
        ] {
            let result = try await call("capture_launch", invalid)
            XCTAssertTrue(result.isError)
        }
        XCTAssertTrue(inspector.relaunches.isEmpty)
        let recovered = try await call("capture_launch", args)
        XCTAssertFalse(recovered.isError, recovered.text)
        XCTAssertEqual(inspector.relaunches.map(\.1), [udid])
    }

    func test_curl_has_separate_permission_and_export_does_not_replay_requests() async throws {
        let agent = useDiagnostics()
        let capture: JSONValue = ["enabled":true, "host":"local.test"]
        for name in ["curl_capture", "export_curl"] {
            let result = try await call(name, name == "curl_capture" ? capture : ["id":1])
            XCTAssertTrue(result.isError)
        }
        inspector.allowsRequestExport = true
        inspector.accessLevel = .readOnly
        inspector.temporaryWriteTarget = "one"
        let denied = try await call("curl_capture", capture)
        XCTAssertTrue(denied.isError)
        inspector.accessLevel = .full
        let wildcard = try await call("curl_capture", ["enabled":true, "host":"*.test"])
        XCTAssertTrue(wildcard.isError)
        let ok = try await call("curl_capture", capture)
        XCTAssertFalse(ok.isError, ok.text)
        let export = try await call("export_curl", ["id":11])
        XCTAssertFalse(export.isError, export.text)
        XCTAssertEqual(export.structuredContent?["redacted"], true)
        XCTAssertTrue(export.text.contains("--data-raw '@literal'"))
        XCTAssertTrue(export.text.contains(#"--header 'X-Demo: O'\''Brien'"#))
        XCTAssertTrue(export.text.contains("'https://local.test/orders?item=a&item=b'"))
        let commands = await agent.commands
        XCTAssertEqual(commands, ["curl_capture", "export_curl"])
    }

    func test_curl_escapes_apostrophes_before_combining_marks() throws {
        let text = "O'\u{301}Brien"
        let command = try CurlCommand.render([
            "method": "POST", "url": "https://local.test",
            "headers": ["X-Demo": .string(text)], "body": .string(text)
        ])
        let escaped = "O'\\''\u{301}Brien"
        XCTAssertTrue(command.contains("--header 'X-Demo: \(escaped)'"))
        XCTAssertTrue(command.hasSuffix("--data-raw '\(escaped)'"))
    }

    func test_curl_refuses_header_file_syntax_newlines_and_non_http_urls() throws {
        for invalid: JSONValue in [
            ["method":"GET","url":"file:///tmp/data","headers":[:]],
            ["method":"GET","url":"https://local.test","headers":["@file":"x"]],
            ["method":"GET","url":"https://local.test","headers":["X-Test":"foo\nbar"]],
            ["method":"GET","url":"https://name:secret@local.test","headers":[:]],
            ["method":"GET","url":"https://local.test","headers":[:],"body":"x\u{0}y"]
        ] { XCTAssertThrowsError(try CurlCommand.render(invalid)) }
    }

    func test_permission_modes_are_reported_without_granting_access() async throws {
        _ = useDiagnostics()
        inspector.accessLevel = .readOnly
        inspector.allowsRequestExport = true
        inspector.allowsNetworkChanges = false
        inspector.allowsReports = false
        inspector.allowsDeviceControls = false
        inspector.showsPreferenceValues = false
        inspector.permissionModes = Dictionary(uniqueKeysWithValues: MCPPermission.allCases.map { ($0, .never) })
        inspector.permissionModes[.inspect] = .always
        inspector.permissionModes[.network] = .always
        inspector.permissionModes[.curl] = .untilQuit
        for name in ["diagnostics_status", "get_app_state"] {
            let result = try await call(name)
            XCTAssertFalse(result.isError, result.text)
            let data = try XCTUnwrap(result.structuredContent)
            for (permission, mode) in inspector.permissionModes {
                XCTAssertEqual(data["permission_modes"]?[permission.rawValue], .string(mode.rawValue), name)
            }
            XCTAssertEqual(data["permissions"]?["network"], true)
            XCTAssertEqual(data["permissions"]?["curl"], true)
            XCTAssertEqual(data["permissions"]?["simulation"], false)
            XCTAssertTrue(result.text.contains("until_quit"))
        }
        _ = try await call("diagnostics_status", ["permission_modes": ["edit": "always", "simulation": "always"]])
        let denied = try await call("throttle", ["offline": true])
        XCTAssertTrue(denied.isError)
        XCTAssertEqual(inspector.permissionModes[.edit], .never)
        XCTAssertEqual(inspector.permissionModes[.simulation], .never)
        inspector.accessLevel = .off
        let blocked = try await call("diagnostics_status")
        XCTAssertTrue(blocked.isError)
    }

    func test_diagnostic_capabilities_are_separate_and_off_by_default() async throws {
        _ = useDiagnostics()
        inspector.allowsDeviceControls = false
        inspector.allowsNetworkRead = false
        inspector.allowsReports = false
        for action in ["trace_read","trace_clear","mock_set","create_issue_report","design_diff","app_console","performance_sample","saved_links","capture_launch"] {
            let result = try await call(action)
            XCTAssertTrue(result.isError, action)
        }
        XCTAssertTrue(inspector.sent.isEmpty)
        inspector.allowsNetworkRead = true
        inspector.allowsNetworkChanges = false
        let trace = try await call("trace_read")
        XCTAssertFalse(trace.isError, trace.text)
        let denied = try await call("throttle", ["offline":true])
        XCTAssertTrue(denied.isError)
        inspector.allowsNetworkChanges = true
        inspector.accessLevel = .readOnly
        inspector.temporaryWriteTarget = "one"
        let change = try await call("mock_set", ["host":"local.test","path":"/orders","method":"GET","status":500])
        XCTAssertTrue(change.isError)
    }

    func test_trace_window_preserves_startup_across_pages_and_reports_any_gap() {
        var window = NetworkTraceWindow(capacity: 512)
        func page(_ ids: ClosedRange<Int>, schemas: Bool = true) -> JSONValue {
            let rows: [JSONValue] = ids.map { ["id": .int(Int64($0)), "shape": "string"] }
            return ["events": .array(rows), "inspect_json": .bool(schemas)]
        }
        window.consume(page(1...200))
        window.consume(page(200...399))
        window.consume(page(400...512))
        XCTAssertEqual(window.events.count, 512)
        XCTAssertEqual(window.events.first?["id"], 1)
        XCTAssertEqual(window.missed, 0)
        window.consume(page(515...515, schemas: false))
        XCTAssertEqual(window.missed, 2)
        XCTAssertEqual(window.evicted, 1)
        XCTAssertTrue(window.events.allSatisfy { $0["shape"] == nil })
        window.consume(["cleared_through": 515, "events":[]])
        XCTAssertTrue(window.events.isEmpty)
        window.consume(page(516...516))
        XCTAssertEqual(window.missed, 0)
        XCTAssertEqual(window.cursor, 516)
    }

    func test_analytics_preserves_counts_filters_and_percentile_boundaries() {
        let rows: [JSONValue] = [0,99,100,299,300,999,1000,2999,3000,5000].enumerated().map { i, value in
            ["method":"GET","host":"example.org","path":"/ping","duration_ms":.int(Int64(value)),
             "status":i == 8 ? 502 : 200,"mocked":.bool(i == 8)]
        }
        let summary = NetworkAnalysis.summarize(rows)
        XCTAssertEqual(summary["histogram"], [2,2,2,2,2])
        XCTAssertEqual(summary["p50_ms"]?.doubleValue, 300)
        XCTAssertEqual(summary["p95_ms"]?.doubleValue, 5000)
        XCTAssertEqual(summary["failed"], 1)
        XCTAssertEqual(summary["repeated"]?.arrayValue?.first?["count"],10)
        XCTAssertEqual(rows.filter { NetworkAnalysis.matches($0,query:"method:get host:example status:>=500 slow:>300ms mocked:true /ping") }.count,1)
        XCTAssertEqual(NetworkAnalysis.summarize([])["p50_ms"], .null)
    }

    func test_trace_latest_and_cursor_and_contract_lifecycle() async throws {
        let agent = useDiagnostics()
        let tools = toolbox()
        let trace = await tools.call("trace_read", arguments:["query":"status:>=500"])
        XCTAssertEqual(trace?.structuredContent?["cursor"],11)
        let next = await tools.call("wait_for_request", arguments:["after":10,"query":"method:get"])
        XCTAssertEqual(next?.structuredContent?["events"]?.arrayValue?.count,1)
        let requests = await agent.requests
        XCTAssertNil(requests.first?["after"])
        XCTAssertEqual(requests.last?["after"],10)
        for action in ["save","compare","remove","compare"] {
            let result = await tools.call("response_contract",arguments:["action":.string(action),"id":11])
            if action == "compare", result?.isError == false { XCTAssertEqual(result?.structuredContent?["matches"],true) }
        }
        let missing = await tools.call("response_contract",arguments:["action":"compare","id":11])
        XCTAssertTrue(missing?.isError == true)
    }

    func test_rules_reject_patterns_unsafe_inputs_and_unbounded_settings() throws {
        let rule: [String:JSONValue] = ["method":"GET","host":"local.test","path":"/orders","status":503,"body":"[]"]
        let clean = try MCPToolbox.validatedRule(Arguments(.object(rule)))
        XCTAssertEqual(clean["once"], true)
        XCTAssertEqual(clean["ttl_seconds"],60)
        let invalid: [String:JSONValue] = ["method":"*","path":"/orders?secret=1","host":"*.test","status":999,"body":"<html>","ttl_seconds":301,"delay_ms":-1]
        for (key,value) in invalid {
            var copy = rule; copy[key] = value
            XCTAssertThrowsError(try MCPToolbox.validatedRule(Arguments(.object(copy))), key)
        }
    }

    func testScenarioLeavesDisabledRulesAlone() async throws {
        _ = useDiagnostics()
        inspector.answer = { command,_ in
            guard case .debugAction(let action) = command else { return .ack }
            let reply: JSONValue = ["mocks":[["rule_id":"keep","active":false,"enabled":false]]]
            return .debugResult(.init(name:action.name,payload:String(decoding:reply.encoded(),as:UTF8.self)))
        }
        let result = try await call("run_scenario",["method":"GET","host":"local.test","path":"/orders",
                                                   "status":500,"accessibility_id":"cart.title","timeout_ms":250])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("disabled"))
        for entry in inspector.sent {
            if case .debugAction(let action) = entry.command { XCTAssertEqual(action.name,"trace_read") }
        }
    }

    func test_scenario_requires_its_own_event_and_cleans_up_on_timeout() async throws {
        let agent = useDiagnostics(produceHit: false)
        let result = try await call("run_scenario",["method":"GET","host":"local.test","path":"/orders",
                                                   "status":500,"accessibility_id":"cart.title","timeout_ms":250])
        XCTAssertTrue(result.isError, result.text)
        XCTAssertTrue(describeRequests().isEmpty)
        let rule = await agent.rule
        let commands = await agent.commands
        XCTAssertNil(rule)
        XCTAssertEqual(commands.last,"mock_clear")
    }

    func test_scenario_waits_for_visible_ui_and_restores() async throws {
        let agent = useDiagnostics()
        let result = try await call("run_scenario",["method":"GET","host":"local.test","path":"/orders",
                                                  "url":"shop://cart","status":500,"accessibility_id":"cart.title"])
        XCTAssertFalse(result.isError,result.text)
        XCTAssertEqual(result.structuredContent?["restored"],true)
        XCTAssertEqual(result.structuredContent?["view"]?["view"],3)
        XCTAssertGreaterThanOrEqual(describeRequests().count,3)
        let rule = await agent.rule
        XCTAssertNil(rule)
    }

    func test_open_url_preserves_empty_path_and_explicit_slash() async throws {
        _ = useDiagnostics()
        let links = ["ty://?Page=Search&Query=kalem", "ty:///?Page=Search&Query=kalem"]
        for link in links {
            let result = try await call("open_url", ["url": .string(link)])
            XCTAssertFalse(result.isError, result.text)
        }
        let received = inspector.sent.compactMap { entry -> String? in
            guard case .openURL(let url) = entry.command else { return nil }
            return url.absoluteString
        }
        XCTAssertEqual(received, links)
    }

    func test_pinned_links_do_not_keep_secrets_and_can_verify_destination() async throws {
        _ = useDiagnostics()
        let tools = toolbox()
        let blocked = await tools.call("save_link", arguments:["url":"shop://cart?token=1"])
        XCTAssertTrue(blocked?.isError == true)
        _ = await tools.call("save_link",arguments:["url":"shop://cart"])
        let saved = await tools.call("saved_links",arguments:[:])
        XCTAssertEqual(saved?.structuredContent?["urls"], ["shop://cart"])
        let result = try await call("open_url", ["url":"shop://cart","accessibility_id":"cart.title"])
        XCTAssertEqual(result.structuredContent?["view"],3)
    }

    func test_comparison_and_report_escape_and_mask_untrusted_text() async throws {
        _ = useDiagnostics()
        let report = try await call("create_issue_report", ["steps":"Hello <script>x</script> & bye"])
        let html = try XCTUnwrap(report.structuredContent?["html"]?.stringValue,report.text)
        XCTAssertTrue(html.contains("Hello &lt;script&gt;x&lt;/script&gt; &amp; bye"))
        XCTAssertFalse(html.contains("Your cart"))
        let png = Self.png(width:393,height:852)
        let diff = try await call("design_diff",["png":.string(png.base64EncodedString()),"include_capture":true])
        XCTAssertEqual(diff.structuredContent?["changed"],0,diff.text)
        XCTAssertEqual(diff.content.count,3)
        XCTAssertThrowsError(try PixelDifference.compare(Data(),png,tolerance:0,top:0,bottom:0))
        XCTAssertThrowsError(try PixelDifference.compare(Self.png(width:20,height:20),png,tolerance:0,top:0,bottom:0))
        XCTAssertThrowsError(try PixelDifference.compare(png,png,tolerance:0,top:60,bottom:60))
    }

    func test_console_excludes_sensitive_lines_before_filtering() {
        let raw = "Started UI\nAuthorization: Bearer 123\ntoken=42\ncontact hello@example.org\nhttps://example.org/path?t=42\nUI present"
        XCTAssertEqual(MCPToolbox.consoleLines(raw, filter:"ui"), ["Started UI","UI present"])
        XCTAssertEqual(MCPToolbox.consoleLines(raw, filter:""), ["Started UI","UI present"])
    }
}


extension MCPToolboxTests {
    private func capturedAgent(_ origin: String = "https://fixture.test", revokeOn: Int = -1) {
        _ = useDiagnostics()
        inspector.allowsNetworkDetails = true
        inspector.answer = { [weak inspector] command, _ in
            guard case .debugAction(let action) = command else { return .ack }
            let value: JSONValue
            if inspector?.sent.count == revokeOn { inspector?.accessLevel = .readOnly }
            let args = try JSONValue.parse(Data(action.payload.utf8))
            switch action.name {
            case "trace_read":
                value = ["details_enabled": true, "details_ids": [9,10], "mocks": [],
                         "events":[["id":9,"method":"POST","host":"fixture.test","path":"/test","status":201,"bytes":4096],
                                   ["id":10,"method":"POST","host":"fixture.test","path":"/test","status":500,"bytes":5]]]
            case "network_details":
                value = ["id": args["id"] ?? 0,
                         "request":["url":.string(origin + "/test?a=one+two&a=%2B"),"method":"POST",
                                    "headers":["Content-Type":"application/json"],"body":"{\"operationName\":\"Items\"}"],
                         "response":["status": args["id"] == 9 ? 201 : 500,
                                     "headers":["X-Example":"yes"], "body":"{\"items\":[{\"count\":12}]}"]]
            case "curl_capture": value = ["details_enabled":args["include_response"] ?? false]
            default: value = args
            }
            return .debugResult(.init(name:action.name,payload:String(decoding:value.encoded(),as:UTF8.self)))
        }
    }

    func testExchangeAccessIsSeparateAndOlderAgentsCannotSilentlyBroadenMockRules() async throws {
        let agent = useDiagnostics()
        inspector.allowsRequestExport = true
        for name in ["network_capture", "network_details", "network_repeat", "network_search", "compose_curl", "trace_export", "network_compare"] {
            let denied = try await call(name, ["enabled":true,"id":9,"include_details":true])
            XCTAssertTrue(denied.isError, name)
        }
        XCTAssertTrue(inspector.sent.isEmpty)
        inspector.allowsNetworkDetails = true
        let old = try await call("network_capture", ["enabled":true,"host":"example.org"])
        XCTAssertTrue(old.isError)
        let set = try await call("mock_set", ["method":"GET","host":"example.org","path":"/test","status":503,"query_params":["page":"2"]])
        XCTAssertTrue(set.isError)
        let clear = try await call("mock_clear", ["rule_id":"abc"])
        XCTAssertTrue(clear.isError)
        let commands = await agent.commands
        XCTAssertEqual(commands, ["trace_read","trace_read","trace_read"])
        inspector.accessLevel = .readOnly
        inspector.temporaryWriteTarget = "one"
        let temporary = try await call("network_capture", ["enabled":true, "host":"example.org"])
        XCTAssertTrue(temporary.isError)
    }

    func testExchangeQuerySearchProjectionAndDetailsDoNotLeakIntoPlainHAR() async throws {
        capturedAgent()
        let capture = try await call("network_capture", ["enabled":true,"host":"fixture.test"])
        XCTAssertEqual(capture.structuredContent?["details_enabled"],true)
        let details = try await call("network_details", ["id":9])
        XCTAssertEqual(details.structuredContent?["request"]?["operation_name"],"Items")
        XCTAssertEqual(details.structuredContent?["request"]?["query"],[["name":"a","value":"one two"],["name":"a","value":"+"]])
        let search = try await call("network_search", ["text":"x-EXAMPLE"])
        XCTAssertEqual(search.structuredContent?["matches"]?.arrayValue?.count,2)
        let path = try await call("network_details", ["id":9,"json_path":"$.items[0].count"])
        XCTAssertEqual(path.structuredContent,["value":12,"id":9])
        let invalid = try await call("network_details", ["id":9,"json_path":"$.items[-1].count"])
        XCTAssertTrue(invalid.isError)
        let diff = try await call("network_compare", ["id":9,"other_id":10,"include_details":true])
        XCTAssertTrue(diff.structuredContent?["differences"]?.arrayValue?.contains { $0["path"] == "$.response.status" } == true)
        let plain = try await call("trace_export", ["query":"bytes:>=4kb -status:5xx"])
        let row = plain.structuredContent?["log"]?["entries"]?.arrayValue
        XCTAssertEqual(row?.count,1)
        XCTAssertNil(row?.first?["response"]?["content"]?["text"])
        XCTAssertNil(row?.first?["request"]?["postData"])
        let rich = try await call("trace_export", ["include_details":true])
        XCTAssertEqual(rich.structuredContent?["log"]?["entries"]?.arrayValue?.first?["response"]?["content"]?["text"],
                       details.structuredContent?["response"]?["body"])
    }

    func testMarkUpdatesCachedRowsAndRemainsProcessScoped() async throws {
        capturedAgent()
        let tools = toolbox()
        var window = NetworkTraceWindow()
        let old = await tools.call("trace_read", arguments:[:])
        window.consume(try XCTUnwrap(old?.structuredContent))
        _ = await tools.call("trace_mark", arguments:["id":9,"marked":true,"note":"yellow","color":"blue"])
        let marked = await tools.call("trace_read", arguments:["query":"marked:true note:YELLOW","filter":["rules":[["field":"color","value":"blue"]]]])
        XCTAssertEqual(marked?.structuredContent?["events"]?.arrayValue?.count,1)
        window.consume(try XCTUnwrap(marked?.structuredContent))
        XCTAssertEqual(window.events.first?["note"],"yellow")
        XCTAssertEqual(window.events.first?["color"],"blue")
        let other = await tools.diagnosticsState.annotations(peer:"other",floor:0)
        XCTAssertTrue(other.isEmpty)
        _ = await tools.call("trace_mark", arguments:["id":9,"marked":false])
        let fresh = await tools.call("trace_read", arguments:[:])
        window.consume(try XCTUnwrap(fresh?.structuredContent))
        XCTAssertNil(window.events.first?["note"])
    }

    func testUnsafeDraftAndMockInputsCannotChangeScopeOrSend() async throws {
        capturedAgent()
        let denied = try await call("compose_curl", ["id":9])
        XCTAssertTrue(denied.isError)
        inspector.allowsRequestExport = true
        let command = try await call("compose_curl", ["id":9,"body":"@file","headers":["X-Demo":"O'Brien"]])
        XCTAssertTrue(command.text.contains("--data-raw '@file'"))
        let inputs: [JSONValue] = [
            ["id":9,"url":"http://fixture.test/test"], ["id":9,"url":"https://fixture.test:8443/test"],
            ["id":9,"url":"https://fixture.test@other.test"], ["id":9,"url":"https://fixture.test/#extra"],
            ["id":9,"headers":["Host":"elsewhere"]], ["id":9,"headers":["AUTHORIZATION":"Basic x"]],
            ["id":9,"headers":["X-A":"a","x-a":"b"]], ["id":9,"method":"GET"],
            ["id":9,"method":"TRACE"], ["id":9,"headers":["X-A":"a\r\nHost: other"]]
        ]
        for input in inputs {
            let invalid = try await call("compose_curl", input)
            XCTAssertTrue(invalid.isError, String(describing:input))
        }
        for name in ["connection","SET-cookie","content-Length","TE","Location","Invalid:Key","X-Token"] {
            XCTAssertThrowsError(try NetworkFields.map(.object([name:"test"]),headers:true))
        }
        XCTAssertThrowsError(try NetworkFields.map(["page":1],headers:false))
        XCTAssertThrowsError(try NetworkFields.map(["access_token":"value"],headers:false))
        let cancel = try await call("network_repeat", ["id":9])
        XCTAssertTrue(cancel.isError && cancel.text.contains("cancelled"),cancel.text)
    }

    func testRevocationDuringFinalRepeatCheckCancelsTheWrite() async throws {
        capturedAgent("http://127.0.0.1:1",revokeOn:2)
        inspector.repeatConfirmation = { _ in }
        let reply = try await call("network_repeat", ["id":9])
        XCTAssertTrue(reply.isError && reply.text.contains("Change the App"),reply.text)
    }

    func testConfirmedLocalRepeatSanitizesResponseAndDoesNotFollowRedirects() async throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host:"127.0.0.1",port:.any)
        let listener = try NWListener(using:params)
        defer { listener.cancel() }
        let ready = expectation(description:"listening")
        let received = expectation(description:"one approved request")
        received.assertForOverFulfill = true
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        let queue = DispatchQueue(label:"VolyTests.Replay")
        listener.newConnectionHandler = { connection in
            connection.start(queue:queue)
            connection.receive(minimumIncompleteLength:1,maximumLength:16384) { data,_,_,_ in
                let text = String(decoding:data ?? Data(),as:UTF8.self)
                XCTAssertTrue(text.hasPrefix("POST /test?a=one+two&a=%2B "))
                XCTAssertFalse(text.lowercased().contains("cookie:"))
                XCTAssertFalse(text.lowercased().contains("authorization:"))
                let body = #"{"token":"private","result":12}"#
                let reply = "HTTP/1.1 302 Found\r\nContent-Length: \(body.utf8.count)\r\nContent-Type: application/json\r\nLocation: /other\r\nSet-Cookie: id=private\r\nConnection: close\r\n\r\n" + body
                received.fulfill()
                connection.send(content:Data(reply.utf8),completion:.contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue:queue)
        await fulfillment(of:[ready],timeout:4)
        let port = try XCTUnwrap(listener.port)
        capturedAgent("http://127.0.0.1:\(port)")
        inspector.repeatConfirmation = { preview in
            XCTAssertTrue(preview.contains("--request 'POST'"))
            XCTAssertTrue(preview.contains("/test?a=one+two&a=%2B"))
        }
        let reply = try await call("network_repeat", ["id":9])
        await fulfillment(of:[received],timeout:4)
        XCTAssertFalse(reply.isError,reply.text)
        let response = try XCTUnwrap(reply.structuredContent?["response"])
        XCTAssertEqual(response["status"],302)
        XCTAssertEqual(response["redacted"],true)
        XCTAssertFalse(String(decoding:response.encoded(),as:UTF8.self).contains("private"))
        XCTAssertTrue(response["body"]?.stringValue?.contains("result") == true)
    }
}

extension MCPToolboxTests {
    func testExportFollowsTheWholeRingAndEmptyFilterGroupsDoNotMatch() async throws {
        _ = useDiagnostics()
        inspector.answer = { command, _ in
            guard case .debugAction(let action) = command else { return .ack }
            let args = try JSONValue.parse(Data(action.payload.utf8))
            let start = Int(args["after"]?.intValue ?? 0)
            let end = min(512,start + Int(args["limit"]?.intValue ?? 0))
            let rows: [JSONValue] = (start..<end).map { n in
                ["id":.int(Int64(n+1)), "status":200,"method":"GET","host":"127.0.0.1",
                 "path":"/orders","scheme":"http","port":55928,"time_ms":24,"duration_ms":5]
            }
            let page: JSONValue = ["events":.array(rows)]
            return .debugResult(.init(name:action.name,payload:String(decoding:page.encoded(),as:UTF8.self)))
        }
        let all = try await call("trace_export")
        let rows = try XCTUnwrap(all.structuredContent?["log"]?["entries"]?.arrayValue)
        XCTAssertEqual(rows.count,512)
        XCTAssertEqual(rows.first?["request"]?["url"],"http://127.0.0.1:55928/orders")
        let result = try await call("trace_export",["query":"id:1 | | id:512 |  "])
        XCTAssertEqual(result.structuredContent?["log"]?["entries"]?.arrayValue?.compactMap { $0["_volyId"]?.intValue },[1,512])
        let comparison = try await call("network_compare",["id":1,"other_id":512])
        XCTAssertEqual(comparison.structuredContent?["differences"],[])
    }

    func testAdvancedRulesFailClosedWhenFeatureIsMissing() async throws {
        capturedAgent()
        var fields: [String:JSONValue] = ["method":"POST","host":"fixture.test","path":"/graphql","status":418,
            "operation_name":"ListItems", "query_params":["id":"23"], "response_headers":["X-Mock":"true"],
            "request_headers":["Accept-Language":"tr"]]
        let clean = try MCPToolbox.validatedRule(Arguments(.object(fields)))
        XCTAssertEqual(clean["operation_name"],"ListItems")
        XCTAssertEqual(clean["request_headers"],fields["request_headers"])
        let old = try await call("mock_set",.object(fields))
        XCTAssertTrue(old.isError)
        XCTAssertEqual(inspector.sent.count,1)
        fields["operation_name"] = "ListItems()"
        XCTAssertThrowsError(try MCPToolbox.validatedRule(Arguments(.object(fields))))
        fields["operation_name"] = nil
        fields["request_headers"] = ["Cookie":"test"]
        XCTAssertThrowsError(try MCPToolbox.validatedRule(Arguments(.object(fields))))
    }
}


extension MCPToolboxTests {
    func testSavedNetworkFiltersRequireDedicatedGrantAndFullWriteEvenWithoutApp() async throws {
        inspector.appList = []
        inspector.allowsNetworkRead = true
        let create: JSONValue = ["action":"create", "name":"Checkout",
                                 "filter":["methods":["POST"],"rules":[["field":"status","value":"201"]]]]
        let noGrant = try await call("network_save_filter", create)
        XCTAssertTrue(noGrant.isError)
        inspector.networkFilterLibrary = await MainActor.run { NetworkFilterLibrary(defaults: nil) }
        inspector.accessLevel = .readOnly
        inspector.temporaryWriteTarget = "one"
        let temporary = try await call("network_save_filter", create)
        XCTAssertTrue(temporary.isError)
        inspector.accessLevel = .full
        let saved = try await call("network_save_filter", create)
        XCTAssertEqual(saved.structuredContent?["count"], 1)
        let duplicate = try await call("network_save_filter", create)
        XCTAssertTrue(duplicate.isError)
        let renamed = try await call("network_save_filter", ["action":"update", "name":"checkout", "new_name":"Orders", "pinned":false])
        XCTAssertFalse(renamed.isError)
        let list = try await call("network_filters")
        let preset = try XCTUnwrap(list.structuredContent?["presets"]?.arrayValue?.first)
        XCTAssertEqual(preset["name"], "Orders")
        XCTAssertEqual(preset["pinned"], false)
        XCTAssertEqual(preset["filter"]?["rules"]?.arrayValue?.first?["op"], "equals")
        let deleted = try await call("network_save_filter", ["action":"delete","name":"Orders"])
        XCTAssertEqual(deleted.structuredContent?["count"], 0)
        XCTAssertTrue(inspector.sent.isEmpty)
    }

    @MainActor
    func testSavedNetworkFiltersPersistOnlySuccessfulWrites() throws {
        let suite = "dev.voly.tests.filters." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = NetworkFilterLibrary(defaults: defaults)
        let preset = NetworkFilterPreset(name:"Checkout", filter:.init(statuses:[4,5], rules:[
            .init(field:.path,op:.startsWith,value:"/orders")]))
        try store.replace([preset])
        XCTAssertThrowsError(try store.replace([preset, .init(name:"CHECKOUT",filter:.init(query:"api"))]))
        XCTAssertThrowsError(try store.replace([.init(name:"Broken",filter:.init(rules:[
            .init(field:.path,op:.regex,value:"(")]))]))
        let reopened = NetworkFilterLibrary(defaults: defaults)
        XCTAssertEqual(reopened.presets,[preset])
        XCTAssertEqual(try reopened.named("checkout").filter,preset.filter)
        try reopened.replace([])
        XCTAssertTrue(NetworkFilterLibrary(defaults: defaults).presets.isEmpty)
    }

    func testNetworkFilterScopesExactSearchLimitAndFilteredExport() async throws {
        capturedAgent()
        let filter: JSONValue = ["types":["json"], "rules":[
            ["field":"responseSize","op":"greaterOrEqual","value":"4 KB"],
            ["field":"query","op":"equals","value":"a=+"],
            ["field":"requestHeaders","op":"equals","value":"Content-Type: application/json"],
            ["field":"responseBody","op":"contains","value":"count"]]]
        let export = try await call("trace_export", ["filter":filter])
        let entries = try XCTUnwrap(export.structuredContent?["log"]?["entries"]?.arrayValue)
        XCTAssertEqual(entries.count,1)
        XCTAssertNil(entries.first?["response"]?["content"]?["text"])
        let search = try await call("network_search", ["filter":filter,"text":"ITEMS","fields":["responseBody"],"whole_word":true])
        let group = try XCTUnwrap(search.structuredContent?["matches"]?.arrayValue?.first)
        XCTAssertEqual(group["id"],9)
        XCTAssertEqual(group["fields"],["response.body"])
        let hit = try XCTUnwrap(group["hits"]?.arrayValue?.first)
        XCTAssertEqual(hit["field"],"responseBody")
        XCTAssertEqual(hit["offset"],2)
        XCTAssertEqual(hit["length"],5)
        let snippet = try XCTUnwrap(hit["snippet"]?.stringValue) as NSString
        let start = try XCTUnwrap(hit["snippet_offset"]?.intValue)
        XCTAssertEqual(snippet.substring(with:NSRange(location:Int(start),length:5)),"items")
        let limited = try await call("network_search", ["text":"items","limit":1])
        XCTAssertEqual(limited.structuredContent?["count"],1)
        XCTAssertEqual(limited.structuredContent?["truncated"],true)
        inspector.allowsNetworkDetails = false
        let forbidden = try await call("trace_read", ["filter":filter])
        XCTAssertTrue(forbidden.isError)
    }

    func testSavedSearchKeepsFieldSelectionAndMatchModeOnNewTraffic() async throws {
        capturedAgent()
        inspector.networkFilterLibrary = await MainActor.run { NetworkFilterLibrary(defaults: nil) }
        let saved = try await call("network_save_filter", ["action":"create", "name":"Counts",
            "filter":["statuses":[2],"find":["text":"c?u*t","fields":["responseBody"],"mode":"wildcard",
                                            "caseSensitive":true,"wholeWord":true]]])
        XCTAssertEqual(saved.structuredContent?["count"],1)
        let applied = try await call("trace_read", ["preset":"Counts"])
        XCTAssertEqual(applied.structuredContent?["events"]?.arrayValue?.map { $0["id"] },[9])
        let otherSide = try await call("trace_read", ["filter":["find":["text":"count","fields":["requestBody"]]]])
        XCTAssertEqual(otherSide.structuredContent?["events"], [])
        let invalid = try await call("trace_read", ["filter":["find":["text":"test","filds":["responseBody"]]]])
        XCTAssertTrue(invalid.isError)
        inspector.allowsNetworkDetails = false
        let revoked = try await call("trace_read", ["preset":"Counts"])
        XCTAssertTrue(revoked.isError)
    }

    func testExplicitURLSearchCanUseMaskedSummariesWithDetailPermissionOff() async throws {
        capturedAgent()
        inspector.allowsNetworkDetails = false
        let summary = try await call("network_search", ["text":"fixture.test","fields":["url"]])
        XCTAssertEqual(summary.structuredContent?["count"], 2)
        let privateQuery = try await call("network_search", ["text":"one+two","fields":["url"]])
        XCTAssertEqual(privateQuery.structuredContent?["count"], 0)
        let denied = try await call("network_search", ["text":"fixture.test","fields":["url","query"]])
        XCTAssertTrue(denied.isError)
        XCTAssertEqual(inspector.sent.count,2)
    }

    func testUnknownNetworkConditionsCannotSilentlyWidenResults() async throws {
        capturedAgent()
        let invalid: [JSONValue] = [["filter":["metods":["GET"]]], ["filter":["statuses":[404]]],
            ["filter":["rules":[["field":"host","value":"example","operator":"notEquals"]]]],
            ["filter":["rules":[["field":"status","op":"regex","value":"2.*"]]]],
            ["preset":"unknown","filter":["query":"api"]]]
        for args in invalid {
            let reply = try await call("trace_read", args)
            XCTAssertTrue(reply.isError, "\(args)")
        }
        let badScope = try await call("network_search", ["text":"items","fields":["resonseBody"]])
        XCTAssertTrue(badScope.isError)
    }

    func testNetworkFilterReadsTypeProtocolAndKnownBytesWithoutDetails() throws {
        let filter = NetworkFilter(types:["json"],rules:[.init(field:.httpVersion,op:.equals,value:"h2"),
            .init(field:.requestSize,op:.greater,value:"1KB")])
        let engine = try NetworkFilterEngine(filter)
        XCTAssertFalse(filter.requiresDetails)
        XCTAssertTrue(engine.matches(["id":2,"response_kind":"json","request_bytes":1025,"http_version":"h2"]))
        XCTAssertFalse(engine.matches(["id":2,"response_kind":"json","http_version":"h2"]))
        XCTAssertFalse(engine.matches(["id":2,"request_kind":"json","request_bytes":1024,"http_version":"h2"]))
        XCTAssertFalse(engine.matches(["id":2,"response_kind":"json","request_bytes":1025]))
    }
}

extension MCPToolboxTests {
    func testNetworkMetadataCountAndHARRequestSize() async throws {
        capturedAgent()
        let reply = try await call("network_search", ["text":"500"])
        XCTAssertEqual(reply.structuredContent?["matched_exchange_count"],1)
        XCTAssertEqual(reply.structuredContent?["occurrence_count"],0)
        XCTAssertEqual(reply.structuredContent?["count"],1)
        XCTAssertEqual(reply.structuredContent?["matches"]?.arrayValue?.first?["hits"],[])
        let row: JSONValue = ["id":1,"method":"POST","request_bytes":9068]
        let archive = NetworkArchive.har([row], details:[1:["request":["body":.string(String(repeating:"a",count:8888))]]])
        XCTAssertEqual(archive["log"]?["entries"]?.arrayValue?.first?["request"]?["bodySize"],9068)
    }
}

extension MCPToolboxTests {
    func testSearchUnionsUncapturedAndRetainedStatusWithoutDuplicates() async throws {
        _ = useDiagnostics()
        inspector.allowsNetworkDetails = true
        inspector.answer = { command, _ in
            guard case .debugAction(let action) = command else { return .ack }
            let reply: JSONValue = action.name == "trace_read" ?
                ["details_enabled":true,"details_ids":[7,8],
                 "retained_events":[["id":7,"status":529],["id":8,"status":529],["id":5,"status":529]],
                 "events":[["id":8,"status":529],["id":9,"status":529]]] :
                ["id":try JSONValue.parse(Data(action.payload.utf8))["id"] ?? 0,"request":[:],"response":[:]]
            return .debugResult(.init(name:action.name,payload:String(decoding:reply.encoded(),as:UTF8.self)))
        }
        for args: JSONValue in [["text":"529"],["text":"529","fields":["status"]],["text":"529","fields":["responseBody","status"]]] {
            let reply = try await call("network_search",args)
            XCTAssertEqual(reply.structuredContent?["matched_exchange_count"],3)
            XCTAssertEqual(reply.structuredContent?["occurrence_count"],0)
            XCTAssertEqual(reply.structuredContent?["matches"]?.arrayValue?.compactMap { $0["id"]?.intValue },[7,8,9])
        }
    }

    func testExchangeSearchFieldCountAndLimits() async throws {
        capturedAgent()
        let cases: [(JSONValue,Int64,Int64,Bool)] = [
            (["text":"POST","fields":["method"]],2,0,false),
            (["text":"500","fields":["status"]],1,0,false),
            (["text":"fixture.test","fields":["url"]],2,2,false),
            (["text":"one two","fields":["query"]],2,2,false),
            (["text":"X-Example","fields":["responseHeaders"]],2,2,false),
            (["text":"json","fields":["requestHeaders"]],2,2,false),
            (["text":"count","fields":["responseBody"]],2,2,false),
            (["text":"items","fields":["requestBody","responseBody"]],2,4,false),
            (["text":"Items","fields":["responseBody"],"case_sensitive":true],0,0,false),
            (["text":"doesnotexist"],0,0,false),
            (["text":"^5[0-9]{2}$|items","mode":"regex","fields":["status","responseBody"]],2,2,false),
            (["text":"*ite?s*","mode":"wildcard","fields":["requestBody"]],2,2,false),
            (["text":"items","fields":["requestBody","responseBody"],"limit":3],2,3,true),
            (["text":"POST","fields":["method"],"limit":1],1,0,true),
            (["text":"POST","fields":["method"],"limit":2],2,0,false)
        ]
        for (input,rows,hits,truncated) in cases {
            let result = try await call("network_search",input)
            let data = try XCTUnwrap(result.structuredContent)
            XCTAssertEqual(data["matched_exchange_count"],.int(rows),"\(input)")
            XCTAssertEqual(data["occurrence_count"],.int(hits),"\(input)")
            XCTAssertEqual(data["truncated"],.bool(truncated),"\(input)")
            let results = data["matches"]?.arrayValue ?? []
            XCTAssertEqual(results.count,Int(rows))
            XCTAssertEqual(results.reduce(0) { $0 + ($1["hits"]?.arrayValue?.count ?? 0) },Int(hits))
            if input["mode"] == "regex" {
                XCTAssertEqual(results.last?["fields"],["response.body","response.status"])
            }
        }
    }

    func testPartialTransfersAndRevocationNeverDeliverBody() async throws {
        _ = useDiagnostics()
        for failure in ["corrupt","revoked","mismatch"] {
            inspector.allowsNetworkDetails = true
            inspector.answer = { [weak inspector] command, _ in
                guard case .debugAction(let action) = command else { return .ack }
                let reply: JSONValue
                if action.name == "network_details" {
                    reply = ["id":4,"request":["method":"GET"],"response":["paged":true,"body_bytes":5]]
                } else {
                    if failure == "revoked" { inspector?.allowsNetworkDetails = false }
                    reply = ["total":5,"offset":failure == "mismatch" ? 3 : 0,
                             "chunk":failure == "corrupt" ? "abc!" : "dm9seSE="]
                }
                return .debugResult(.init(name:action.name,payload:String(decoding:reply.encoded(),as:UTF8.self)))
            }
            let result = try await call("network_details",["id":4])
            XCTAssertTrue(result.isError,failure)
            XCTAssertNil(result.structuredContent?["response"])
        }
    }

    func testRevokedCaptureStartIsRolledBack() async throws {
        _ = useDiagnostics()
        inspector.allowsNetworkDetails = true
        inspector.answer = { [weak inspector] command,_ in
            guard case .debugAction(let a) = command else { return .ack }
            if a.name == "curl_capture" { inspector?.allowsNetworkDetails = false }
            return .debugResult(.init(name:a.name,payload:#"{"details_enabled":true,"large_bodies":true}"#))
        }
        let result = try await call("network_capture",["enabled":true,"host":"fixture.test"])
        XCTAssertTrue(result.isError)
        let enabled = try inspector.sent.compactMap { entry -> Bool? in
            guard case .debugAction(let action) = entry.0, action.name == "curl_capture" else { return nil }
            return try JSONValue.parse(Data(action.payload.utf8))["enabled"]?.boolValue
        }
        XCTAssertEqual(enabled,[true,false])
    }
}

extension MCPToolboxTests {
    func testExplicitBodyIsRequiredToReplaceOmittedCapture() async throws {
        _ = useDiagnostics()
        inspector.allowsNetworkDetails = true
        inspector.answer = { command,_ in
            guard case .debugAction(let action) = command else { return .ack }
            let result: JSONValue = action.name == "network_details"
                ? ["id":1,"request":["method":"POST","url":"https://fixture.test/orders"],
                   "response":["status":200,"omitted":"Body is 5242881 bytes, exceeding the 5242880-byte limit."]]
                : try JSONValue.parse(Data(action.payload.utf8))
            return .debugResult(.init(name:action.name,payload:String(decoding:result.encoded(),as:UTF8.self)))
        }
        for args: JSONValue in [["from_id":1],["from_id":1,"json_path":"$.name","value":"x"],
                                ["from_id":1,"body":"{}","path":"/other"],["from_id":1,"body":"{}","host":"other.test"],
                                ["from_id":1,"body":"{}","json_path":"$.x","value":0]] {
            let invalid = try await call("mock_set",args)
            XCTAssertTrue(invalid.isError)
        }
        for body in ["",#"{"last":"değiş"}"#] {
            let result = try await call("mock_set",["from_id":1,"body":.string(body)])
            XCTAssertFalse(result.isError)
            XCTAssertEqual(result.structuredContent?["from_id"],1)
            XCTAssertEqual(result.structuredContent?["body"],.string(body))
            XCTAssertEqual(result.structuredContent?["path"],"/orders")
        }
    }

    func testMetadataAndHeaderSearchSkipBodyTransport() async throws {
        capturedAgent()
        for fields: JSONValue in [["method"],["status"],["query"],["requestHeaders"],["responseHeaders"]] {
            let begin = inspector.sent.count
            let result = try await call("network_search",["text":"test","fields":fields])
            XCTAssertFalse(result.isError)
            for entry in inspector.sent.dropFirst(begin) {
                guard case .debugAction(let action) = entry.command else { continue }
                XCTAssertNotEqual(action.name,"network_chunk")
                if action.name == "network_details" {
                    XCTAssertEqual(try JSONValue.parse(Data(action.payload.utf8))["metadata_only"],true)
                }
            }
        }
    }

    func testCurlRevocationAndCancelledMockTransferAreRolledBack() async throws {
        _ = useDiagnostics()
        inspector.allowsRequestExport = true
        inspector.answer = { [weak inspector] command,_ in
            guard case .debugAction(let action) = command else { return .ack }
            let args = try JSONValue.parse(Data(action.payload.utf8))
            let reply: JSONValue
            switch action.name {
            case "curl_capture":
                inspector?.allowsRequestExport = false
                reply = args
            case "trace_read": reply = ["large_bodies":true]
            case "mock_upload":
                inspector?.allowsNetworkChanges = false
                reply = ["offset":.int(Int64(HTTPRedaction.pageSize))]
            default: reply = args
            }
            return .debugResult(.init(name:action.name,payload:String(decoding:reply.encoded(),as:UTF8.self)))
        }
        let capture = try await call("curl_capture",["enabled":true,"host":"fixture.test"])
        XCTAssertTrue(capture.isError)
        let body = "\"" + String(repeating:"x",count:HTTPRedaction.pageSize) + "\""
        let rule = try await call("mock_set",["host":"fixture.test","path":"/orders","method":"POST","status":200,"body":.string(body)])
        XCTAssertTrue(rule.isError)
        var stopped = [String]()
        for entry in inspector.sent {
            guard case .debugAction(let action) = entry.command else { continue }
            XCTAssertNotEqual(action.name,"mock_set")
            if try JSONValue.parse(Data(action.payload.utf8))["enabled"] == false { stopped.append(action.name) }
        }
        XCTAssertEqual(stopped,["curl_capture","mock_upload"])
    }
}
