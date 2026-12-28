import Foundation
import VolyModels
import VolyProtocol
import VolyCodables

/// Host-local data shared by the Inspector and every MCP connection. No pixels
/// or app strings are retained in baselines. Object IDs only match in-process.
public actor InspectionLab {
    private var snapshots: [(key: String, value: ScreenBaseline)] = []
    private var testing = Set<String>()

    nonisolated let deviceRunner: LabDevice.Run

    public init() { deviceRunner = LabDevice.execute }
    init(deviceRunner: @escaping LabDevice.Run) { self.deviceRunner = deviceRunner }

    func save(_ screen: ScreenBaseline) -> String {
        let key = UUID().uuidString
        if snapshots.count >= 16 { snapshots.removeFirst() }
        snapshots.append((key, screen))
        return key
    }

    func snapshot(_ key: String) throws -> ScreenBaseline {
        guard let entry = snapshots.first(where: { $0.key == key }) else {
            throw ToolError("Unknown or expired snapshot. Capture another with snapshot_screen.")
        }
        return entry.value
    }

    public func reserve(_ peer: String) -> Bool { testing.insert(peer).inserted }
    public func release(_ peer: String) { testing.remove(peer) }
}

extension ScreenDescription {
    /// Accessibility records may name a node already present in the ordinary tree.
    var labViews: [ViewDescription] {
        var views: [ViewDescription] = []
        var seen = Set<ObjectID>()
        func visit(_ view: ViewDescription) {
            guard seen.insert(view.id).inserted else { return }
            views.append(view)
            view.children.forEach(visit)
        }
        roots.forEach(visit)
        for view in views {
            for element in view.accessibilityElements ?? [] {
                guard let id = element.id, seen.insert(id).inserted else { continue }
                var item = ViewDescription(id: id, className: element.traits.first ?? "Accessibility",
                                           frame: element.frame, isHidden: false, alpha: 1, clipsToBounds: false)
                item.accessibilityIdentifier = element.identifier
                item.accessibilityLabel = element.label
                views.append(item)
            }
        }
        return views
    }
}

struct ScreenBaseline: Sendable {
    struct Entry: Sendable {
        let id: ObjectID
        let identifier: String?
        let name: String
        let frame: CGRectCodable
        let textHash: Int?
        let alpha: Double
        let hidden: Bool
        let style: [String?]
        let flags: [String]
    }

    let peer: String
    let unit: String
    let entries: [Entry]
    let incomplete: Bool
    let title: String

    init(_ screen: ScreenDescription, app: MCPApp) {
        peer = app.id
        unit = app.platform == .android ? "dp" : "pt"
        incomplete = screen.isTruncated
        title = screen.topViewController ?? screen.appName
        entries = screen.labViews.map {
            Entry(id: $0.id, identifier: $0.accessibilityIdentifier, name: $0.className, frame: $0.frame,
                  textHash: $0.state.contains("secure") ? nil : ($0.text ?? $0.accessibilityLabel)?.hashValue,
                  alpha: $0.alpha, hidden: $0.isHidden,
                  style: [$0.font, $0.textColor, $0.backgroundColor, $0.cornerRadius.map { String($0) }],
                  flags: $0.flags.map(\.rawValue).sorted())
        }
    }

    func diff(to other: Self) -> MCPToolResult {
        let same = peer == other.peer
        let lhs = Dictionary(grouping: entries, by: \.identifier)
        let rhs = Dictionary(grouping: other.entries, by: \.identifier)
        enum MatchKey: Hashable {
            case name(String)
            case node(ObjectID)
            var label: String {
                switch self {
                case .name(let name): return name
                case .node(let id): return "#\(id)"
                }
            }
        }
        func key(_ item: Entry) -> MatchKey? {
            if let name = item.identifier, !name.isEmpty,
               (lhs[name]?.count ?? 0) <= 1, (rhs[name]?.count ?? 0) <= 1 { return .name(name) }
            return same ? .node(item.id) : nil
        }
        func index(_ items: [Entry]) -> [MatchKey: [Entry]] {
            Dictionary(grouping: items.compactMap { item in key(item).map { ($0,item) } }, by: \.0)
                .mapValues { $0.map(\.1) }
        }
        let before = index(entries), after = index(other.entries)
        var changes: [String] = []
        var compared = 0
        var skipped = entries.count + other.entries.count - before.count - after.count
        for id in Set(before.keys).union(after.keys).sorted(by: { $0.label < $1.label }) {
            guard (before[id]?.count ?? 0) <= 1, (after[id]?.count ?? 0) <= 1 else { skipped += 1; continue }
            guard let old = before[id]?.first else { changes.append("\(id.label) added"); continue }
            guard let new = after[id]?.first else { changes.append("\(id.label) removed"); continue }
            compared += 1
            var fields: [String] = []
            if old.frame != new.frame {
                fields.append("\(ScreenDescriptionFormatter.frame(old.frame)) \(unit) → \(ScreenDescriptionFormatter.frame(new.frame)) \(other.unit)")
            }
            if old.textHash != new.textHash { fields.append("text changed") }
            if old.alpha != new.alpha { fields.append("alpha \(old.alpha) → \(new.alpha)") }
            if old.hidden != new.hidden { fields.append(new.hidden ? "hidden" : "shown") }
            if old.name != new.name { fields.append("\(old.name) → \(new.name)") }
            for (i, key) in ["font", "text color", "background", "radius"].enumerated() where old.style[i] != new.style[i] {
                fields.append("\(key) \(old.style[i] ?? "–") → \(new.style[i] ?? "–")")
            }
            if old.flags != new.flags { fields.append("flags \(old.flags) → \(new.flags)") }
            if !fields.isEmpty { changes.append("\(id.label)  " + fields.joined(separator: ", ")) }
        }
        let partial = skipped > 0 || compared == 0 || incomplete || other.incomplete
        let summary = "\(title) → \(other.title)\n\(compared) matched · \(changes.count) changes · \(skipped) unpaired or ambiguous nodes"
            + (partial ? "\nPartial comparison. Check scope, visibility and unique identifiers." : "")
        return .report(([summary] + changes.prefix(80)).joined(separator: "\n"), data: [
            "changes": .array(changes.map(JSONValue.string)), "matched": .int(Int64(compared)),
            "skipped": .int(Int64(skipped)), "partial": .bool(partial)
        ])
    }
}

extension MCPToolbox {
    static let labTools: [MCPTool] = [
        MCPTool(name: "snapshot_screen", title: "Remember this screen",
                description: "Capture a layout and style baseline. Keep its snapshot id for diff_screen. Last 16 in memory.",
                inputSchema: schema([app])),
        MCPTool(name: "diff_screen", title: "Compare screen layouts",
                description: "Compare a snapshot with the live app. Cross-device comparisons pair unique accessibility identifiers or test tags.",
                inputSchema: schema([app, ("snapshot", string("ID returned by snapshot_screen."))], required: ["snapshot"])),
        MCPTool(name: "wait_for_view", title: "Wait for stable layout",
                description: "Wait for one visible matching view with a stable frame across consecutive samples. Supply accessibility_id or text.",
                inputSchema: schema([app, ("accessibility_id", string("Exact identifier or test tag.")),
                                     ("text", string("Case-insensitive substring.")), ("timeout_ms", integer("250–30000, default 5000."))])),
        MCPTool(name: "explain_layout", title: "Explain layout",
                description: "Inspect a view's available size, intrinsic requirements, priorities, nearby constraints and likely layout issues.",
                inputSchema: schema([app, ("view", integer("View #id."))], required: ["view"])),
        MCPTool(name: "record_layout", title: "Record layout timeline",
                description: "Sample a view and its parent over time. UIKit includes presentation frames during animation. No input events are synthesized.",
                inputSchema: schema([app, ("view", integer("View #id.")), ("duration_ms", integer("250–10000, default 5000.")),
                                     ("interval_ms", integer("50–1000, default 100."))], required: ["view"])),
        MCPTool(name: "test_localizations", title: "Audit translations",
                description: "Temporarily switch languages and audit the screen, then restore language and direction. Check settingsRestored and uiRestorationVerified separately. Android recreates activities. Includes optional thumbnails.",
                inputSchema: schema([app, ("languages", ["type":"array","items":["type":"string"],"description":"Up to 24 shipped language codes. Default all (max 24)."]),
                                     ("additional_apps", ["type":"array","items":["type":"string"],"maxItems":5,"description":"Exact additional process handles from list_apps. Full write access required. At most 24 language/device pairs per run."]),
                                     ("config", matrixConfigSchema),
                                     ("rtl", boolean("Force RTL in every language. Default follows language.")),
                                     ("screenshots", boolean("Include unmasked app thumbnails. Default false."))]), changesApp: true),
        matrixTool, deviceTool,
        MCPTool(name: "smart_screenshot", title: "Export a measurable screenshot",
                description: "Return standalone HTML in structuredContent.html. Open locally to measure frames and inspect styles. Mask text by default. Review pixels before sharing.",
                inputSchema: schema([app, ("view", integer("Optional selected subtree. Default app.")),
                                     ("mask_text", boolean("Mask detected text frames. Always mask secure controls.")),
                                     ("mask_ids", ["type":"array", "items":["type":"integer"], "description":"Additional view IDs to obscure."])]))
    ]

    func runLabTool(_ name: String, _ arguments: Arguments) async throws -> MCPToolResult {
        let app = try await targetApp(arguments)
        switch name {
        case "snapshot_screen":
            let baseline = ScreenBaseline(try await describeScreen(.init(), in: app), app: app)
            let key = await lab.save(baseline)
            return .report("\(baseline.title) · \(baseline.entries.count) nodes\(baseline.incomplete ? " (partial)" : "")\nSnapshot \(key)",
                           data: ["snapshot": .string(key), "partial": .bool(baseline.incomplete)])
        case "diff_screen":
            let baseline = try await lab.snapshot(arguments.string("snapshot") ?? "")
            let current = try await describeScreen(.init(), in: app)
            return baseline.diff(to: ScreenBaseline(current, app: app))
        case "wait_for_view": return try await waitForView(arguments, app)
        case "test_localizations": return try await testLocalizations(arguments, app)
        case "run_ui_matrix": return try await testLocalizations(arguments, app, matrix: true)
        case "device_control": return try await controlDevice(arguments, app)
        case "smart_screenshot": return try await smartScreenshot(arguments, app)
        case "explain_layout", "record_layout":
            guard let id = try arguments.viewID("view") else { throw ToolError("Specify view from get_screen.") }
            if name == "record_layout" { return try await recordLayout(arguments, app, id) }
            let screen = try await describeScreen(.init(rootID: id, maxDepth: 0), in: app)
            guard let view = screen.roots.first else { throw InspectorError.objectGone(id) }
            let unit = app.platform == .android ? "dp" : "pt"
            var hints = view.flags.map(\.rawValue)
            if let width = view.layout?.intrinsicWidth, width > view.frame.width + 0.5 {
                hints.append("Intrinsic width \(ScreenDescriptionFormatter.number(width)) \(unit) exceeds allocated width \(ScreenDescriptionFormatter.number(view.frame.width)) \(unit). Check wrapping and horizontal compression resistance.")
            }
            if let height = view.layout?.intrinsicHeight, height > view.frame.height + 0.5 {
                hints.append("Intrinsic height exceeds frame height. Check height constraints and line limits.")
            }
            let report = try await viewReport(id, in: app, includeSource: false)
            return .report((hints + [report]).joined(separator: "\n"), data: [
                "observations": .array(hints.map(JSONValue.string)), "frame": try .parse(JSONEncoder().encode(view.frame)),
                "unit": .string(unit)
            ])
        default: throw ToolError("Unknown inspection tool.")
        }
    }

    private func waitForView(_ args: Arguments, _ app: MCPApp) async throws -> MCPToolResult {
        let label = args.string("text")?.lowercased(), identifier = args.string("accessibility_id")
        guard !(label ?? "").isEmpty || !(identifier ?? "").isEmpty else { throw ToolError("Specify text or accessibility_id.") }
        let end = ContinuousClock.now.advanced(by: .milliseconds(min(30_000, max(250, args.int("timeout_ms") ?? 5000))))
        var prior: ViewDescription?
        var count = 0
        while ContinuousClock.now < end {
            let request = ScreenDescriptionRequest(checkLayout: false)
            guard case .screenDescription(let screen) = try await send(.describeScreen(request), to: app, timeout: ContinuousClock.now.duration(to: end)) else {
                throw ToolError("Cannot read this screen.")
            }
            let matches = screen.labViews.filter { v in
                !v.isHidden && v.alpha > 0.01 && v.frame.cg.intersects(CGRect(origin: .zero, size: screen.screenSize.cg))
                    && (identifier == nil || v.accessibilityIdentifier == identifier)
                    && (label.map { term in [v.text, v.accessibilityLabel].contains { $0?.lowercased().contains(term) == true } } ?? true)
            }
            count = matches.count
            let item = count == 1 ? matches.first : nil
            if let item, let prior, item.id == prior.id, item.frame == prior.frame, item.presentationFrame == prior.presentationFrame {
                return .report("Stable \(item.className) #\(item.id) · \(ScreenDescriptionFormatter.frame(item.frame))",
                               data: ["view": .int(Int64(bitPattern: item.id)), "frame": try .parse(JSONEncoder().encode(item.frame))])
            }
            prior = item
            try await Task.sleep(for: .milliseconds(120))
        }
        throw ToolError("Timed out waiting for one stable visible match. Last count: \(count).")
    }

    private func recordLayout(_ args: Arguments, _ app: MCPApp, _ id: ObjectID) async throws -> MCPToolResult {
        let duration = min(10_000, max(250, args.int("duration_ms") ?? 5000))
        let interval = min(duration, min(1000, max(50, args.int("interval_ms") ?? 100)))
        let start = ContinuousClock.now
        let end = start.advanced(by: .milliseconds(duration))
        var samples: [JSONValue] = []
        var previous: CGRectCodable?
        var changes = 0
        repeat {
            try Task.checkCancellation()
            let screen = try await describeScreen(.init(rootID: id, maxDepth: 0, checkLayout: false, includeAccessibility: false), in: app)
            guard let node = screen.roots.first else { throw InspectorError.objectGone(id) }
            let elapsed = start.duration(to: .now).components
            let ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
            let actual = node.presentationFrame ?? node.frame
            if let previous, actual != previous { changes += 1 }
            previous = actual
            var row: [String: JSONValue] = ["ms": .int(ms), "frame": try .parse(JSONEncoder().encode(node.frame)),
                                               "visible": try .parse(JSONEncoder().encode(actual))]
            if let parent = screen.ancestors?.last?.id,
               let ancestor = try? await describeScreen(.init(rootID: parent, maxDepth: 0, checkLayout: false, includeAccessibility: false), in: app).roots.first {
                row["parent"] = try .parse(JSONEncoder().encode(ancestor.presentationFrame ?? ancestor.frame))
            }
            samples.append(.object(row))
            if ContinuousClock.now >= end { break }
            try await Task.sleep(until: min(end, ContinuousClock.now.advanced(by: .milliseconds(interval))), clock: .continuous)
        } while samples.count < 201
        let unit = app.platform == .android ? "dp" : "pt"
        return .report("#\(id) · \(samples.count) samples · \(changes) frame changes (\(unit))",
                       data: ["samples": .array(samples), "unit": .string(unit)])
    }
}
