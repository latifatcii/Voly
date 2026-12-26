import Foundation
import VolyModels
import VolyProtocol

extension MCPToolbox {
    static let auditTools: [MCPTool] = {
        let options = AuditCheck.Rule.allCases.map(\.rawValue)
        let rule = string("Rule to check. Defaults to exists when generating a check.", options: options)
        let expected: JSONValue = [
            "description": "Expected size, radius, inset or gap in pt/dp, exact font description or hex color.",
            "type": ["number", "string"]
        ]
        let other = string("Second identifier for horizontalGap or verticalGap.")
        let tolerance = number("Allowed numeric difference. Default 0.5 pt/dp.")
        let check = schema([
            ("id", string("Exact accessibility identifier, Android id or test tag.")), ("rule", rule),
            ("expected", expected), ("other", other), ("tolerance", tolerance)
        ], required: ["id", "rule"])
        let colors: JSONValue = ["type": "array", "items": string("Hex color.")]
        let fonts: JSONValue = ["type": "array", "items": string("Exact font description as shown by get_screen.")]
        let sizes: JSONValue = ["type": "array", "items": number("Size in pt/dp.")]
        let tokens = schema([("colors", colors), ("fonts", fonts), ("radii", sizes), ("spacing", sizes)])
        let config = schema([
            ("bundle", string("Expected bundle or package.")), ("screen", string("Expected top controller or activity.")),
            ("checks", ["type": "array", "minItems": 1, "maxItems": 500, "items": check]),
            ("tokens", tokens),
            ("ignore", ["type": "object", "description": "Automatic warnings to hide, keyed by identifier.",
                        "additionalProperties": ["type": "array", "items": string("Warning rule name.")]])
        ])
        let target: [(String, JSONValue)] = [
            app, ("demo", boolean("Use the isolated Storefront sample without reaching a device. Omit app.")),
            ("demo_fixes", ["type": "array", "items": string("Simulated fix for this sample view.",
                                                            options: InspectorSample.Item.allCases.map(\.identifier))])
        ]
        return [
            MCPTool(
                name: "audit_screen", title: "Audit layout and design tokens",
                description: """
                    Scan the visible screen for truncation, ambiguity, zero size, offscreen views, overlaps, \
                    small targets, missing labels, contrast and safe area hints. Optional config checks stable \
                    identifiers and compares a design token palette. Warnings need human review. Only explicit \
                    rule violations fail checks. Use get_view for details and make_check to save a rule.
                    """,
                inputSchema: schema(target + [("config", config)])
            ),
            MCPTool(
                name: "make_check", title: "Create a reusable UI check",
                description: """
                    Return an audit config for the selected view id without writing any file. Requires a unique \
                    accessibility identifier, Android id or test tag. With no expected value, capture the current \
                    measurement. Pass structuredContent directly to verify_fix as config after rebuilding.
                    """,
                inputSchema: schema(target + [("view", integer("Current view #id.")), ("rule", rule),
                                     ("expected", expected), ("other", other), ("tolerance", tolerance)], required: ["view"])
            ),
            MCPTool(
                name: "verify_fix", title: "Verify saved UI checks on the current screen",
                description: """
                    Re-find targets by identifier after edits or relaunch. Pass config from make_check or write \
                    checks such as {"checks":[{"id":"title","rule":"noTruncation"}]}. Wait for matching results \
                    from two reads. Inspect passed, violations and skipped. Partial results are inconclusive.
                    """,
                inputSchema: schema(target + [("config", config)], required: ["config"])
            )
        ]
    }()

    func runAuditTool(_ name: String, _ arguments: Arguments) async throws -> MCPToolResult {
        let config = try arguments.raw["config"].map { try AuditConfig.read($0.encoded()) } ?? AuditConfig()
        if name == "verify_fix", config.checks?.isEmpty != false {
            throw ToolError("verify_fix requires config.checks. Use make_check to generate a saved rule.")
        }
        let app: MCPApp?
        var screen: ScreenDescription
        if arguments.raw["demo"] != nil, arguments.bool("demo") == nil { throw ToolError("demo must be a boolean.") }
        if arguments.bool("demo") == true {
            guard arguments.raw["app"] == nil else { throw ToolError("Omit app when inspecting the demo.") }
            var sample = InspectorSample()
            if let fixes = arguments.raw["demo_fixes"] {
                guard let list = fixes.arrayValue else { throw ToolError("demo_fixes must be an array.") }
                for key in Set(list) {
                    guard let item = InspectorSample.Item.allCases.first(where: { $0.identifier == key.stringValue }) else {
                        throw ToolError("Choose product_title or add_to_cart as demo fixes.")
                    }
                    sample.toggleFix(item)
                }
            }
            app = nil
            screen = sample.screen
        } else {
            guard arguments.raw["demo_fixes"] == nil else { throw ToolError("demo_fixes requires demo=true.") }
            let live = try await targetApp(arguments)
            app = live
            screen = try await describeScreen(.init(), in: live)
        }
        if name == "make_check" {
            guard let id = try arguments.viewID("view") else { throw ToolError("view is required.") }
            let rule = arguments.raw["rule"] ?? "exists"
            guard let rule = rule.stringValue.flatMap(AuditCheck.Rule.init(rawValue:)) else {
                throw ToolError("Choose a rule from the make_check schema.")
            }
            if arguments.raw["tolerance"] != nil, arguments.raw["tolerance"]?.doubleValue == nil {
                throw ToolError("tolerance must be a non-negative number.")
            }
            let check = try ScreenAudit.makeCheck(screen, viewID: id, rule: rule, expected: arguments.raw["expected"],
                                                  other: arguments.raw["other"]?.stringValue,
                                                  tolerance: arguments.raw["tolerance"]?.doubleValue)
            let data = try check.jsonData()
            return .report(String(decoding: data, as: UTF8.self), data: try JSONValue.parse(data))
        }
        if let app, config.checks != nil {
            let (stable, report) = try await verify(checks: config, screen: screen, app: app)
            guard name != "verify_fix", let stable else {
                return .report(report.text, data: try JSONValue.parse(JSONEncoder().encode(report)))
            }
            screen = stable
        }
        if let app { screen = try await enrichAuditScreen(screen, app: app) }
        let report = ScreenAudit.run(screen, platform: app?.platform ?? .iOS, config: config, checksOnly: name == "verify_fix")
        return .report(report.text, data: try JSONValue.parse(JSONEncoder().encode(report)))
    }

    /// Ignore unrelated animated text or timers. A moving assertion must
    /// settle, otherwise it cannot pass just by crossing the expected value.
    private func verify(
        checks: AuditConfig, screen: ScreenDescription, app: MCPApp
    ) async throws -> (ScreenDescription?, AuditReport) {
        var previous = ScreenAudit.run(screen, platform: app.platform, config: checks, checksOnly: true)
        for _ in 0..<4 {
            try await Task.sleep(for: .milliseconds(150))
            let next = try await describeScreen(.init(), in: app)
            let current = ScreenAudit.run(next, platform: app.platform, config: checks, checksOnly: true)
            if current.findings == previous.findings, current.screen == previous.screen, current.bundle == previous.bundle {
                return (next, current)
            }
            previous = current
        }
        let message = "Checks did not settle across consecutive reads. Wait for the screen to finish laying out and try again."
        let unknown = previous.findings.map {
            AuditFinding(rule: $0.rule, viewID: $0.viewID, identifier: $0.identifier, message: message, status: "unverified")
        }
        return (nil, AuditReport(screen, platform: app.platform, findings: unknown, notes: [message], incomplete: true))
    }

    /// Supplemental details can disappear during a transition. Keep the
    /// original snapshot if an optional lookup fails.
    private func enrichAuditScreen(_ screen: ScreenDescription, app: MCPApp) async throws -> ScreenDescription {
        let index = ScreenAudit.Index(screen)
        var layouts: [ObjectID: LayoutDetails] = [:]
        var controls: Set<ObjectID> = []
        if app.platform == .iOS {
            let windows = screen.roots.filter { $0.layout == nil }.prefix(3).map(\.id)
            let truncated = index.items.lazy.filter {
                $0.node.flags.contains(.truncated) && $0.node.layout == nil
            }.prefix(4).map(\.node.id)
            for id in windows + truncated {
                try Task.checkCancellation()
                let request = ScreenDescriptionRequest(rootID: id, maxDepth: 0, includeAccessibility: false)
                guard let detail = try? await describeScreen(request, in: app) else { break }
                if let view = detail.roots.first, view.id == id { layouts[id] = view.layout }
            }
        } else {
            // Probe the smallest controls first. A list of ordinary single-line
            // labels should not use up the budget before a tiny icon button.
            let candidates = index.items.filter {
                !$0.semantic && !$0.tappable && $0.node.className.hasSuffix("TextView")
                    && ($0.rect.width < 48 || $0.rect.height < 48) && !$0.rect.isEmpty
            }.sorted {
                max($0.rect.width, $0.rect.height) < max($1.rect.width, $1.rect.height)
            }
            for item in candidates.prefix(6) {
                try Task.checkCancellation()
                guard case .properties(let bag) = try? await send(.getProperties(objectID: item.node.id), to: app) else { break }
                if bag.objectID == item.node.id, bag.custom.contains(where: { $0.name == "isClickable" && $0.currentValue == .bool(true) }) {
                    controls.insert(item.node.id)
                }
            }
        }
        try Task.checkCancellation()
        guard !layouts.isEmpty || !controls.isEmpty else { return screen }
        func enrich(_ view: ViewDescription) -> ViewDescription {
            var node = view
            if let layout = layouts[view.id] { node.layout = layout }
            if controls.contains(view.id) { node.state.append("clickable") }
            node.children = view.children.map(enrich)
            return node
        }
        return ScreenDescription(appName: screen.appName, bundleIdentifier: screen.bundleIdentifier, screenSize: screen.screenSize,
                                 scale: screen.scale, orientation: screen.orientation, appearance: screen.appearance,
                                 contentSizeCategory: screen.contentSizeCategory, topViewController: screen.topViewController,
                                 roots: screen.roots.map(enrich), ancestors: screen.ancestors, viewCount: screen.viewCount,
                                 isTruncated: screen.isTruncated)
    }
}
