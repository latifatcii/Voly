import Foundation
import VolyModels
import VolyProtocol

extension MCPToolbox {
    static let interactionTools: [MCPTool] = [
        MCPTool(
            name: "diagnose_tap",
            title: "Check what could block a tap",
            description: """
                Inspect the center and four inset corners of a view without sending a tap. UIKit reports \
                hit-test candidates and disabled ancestors. SwiftUI checks its UIKit host. Android estimates \
                overlap from geometry and checks the selected node's enabled and clickable properties. \
                A hit cannot prove that a gesture or action will complete.
                """,
            inputSchema: schema([("view", integer("The target's #id from get_screen or find_views.")), app],
                                required: ["view"])
        )
    ]

    func runInteractionTool(_ name: String, _ arguments: Arguments) async throws -> MCPToolResult {
        guard name == "diagnose_tap" else { throw ToolError("Unknown tool: \(name)") }
        guard let id = try arguments.viewID("view"), id > 0 else {
            throw ToolError("view is required. Use the view's #id from get_screen.")
        }
        let app = try await targetApp(arguments)
        let result: TapDiagnosis
        switch app.platform {
        case .iOS:
            guard case .tapDiagnosis(let report) = try await send(.diagnoseTap(objectID: id), to: app),
                  report.viewID == id else {
                throw ToolError("The app could not diagnose this tap. Relaunch it with the current Voly agent.")
            }
            result = report
        case .android:
            guard case .hierarchy(let tree) = try await send(.getHierarchy, to: app),
                  case .properties(let bag) = try await send(.getProperties(objectID: id), to: app),
                  bag.objectID == id else {
                throw ToolError("The app could not read the target. Refresh its view tree and try again.")
            }
            result = try TapDiagnosis.android(tree, properties: bag)
        }
        return .report(result.descriptionText, data: try JSONValue.parse(JSONEncoder().encode(result)))
    }
}

extension TapDiagnosis {
    /// Android's inspector pick deliberately ignores clickability and skips
    /// unpainted containers. Use the entire snapshot as overlap evidence.
    static func android(_ tree: HierarchySnapshot, properties: PropertyBag) throws -> TapDiagnosis {
        let id = properties.objectID
        func path(_ node: ViewNode) -> [ViewNode]? {
            if node.id == id { return [node] }
            for child in node.childrenInline ?? [] {
                if let descendants = path(child) { return [node] + descendants }
            }
            return nil
        }
        for scene in tree.scenes {
            for root in scene.windowsInline {
                guard let chain = path(root), let target = chain.last else { continue }
                guard let frame = target.windowFrame?.cg else {
                    throw InspectorError.unavailable("The agent did not report the target's screen coordinates.")
                }
                var findings: [String] = []
                for node in chain {
                    if node.isHidden { findings.append("\(node.className) #\(node.id) is hidden.") }
                    if node.alpha <= 0.01 { findings.append("\(node.className) #\(node.id) has near-zero alpha.") }
                }
                func flag(_ key: String) -> Bool? {
                    let value = properties.view[key] ?? properties.custom.first { $0.name == key }?.currentValue
                    return try? value?.asBool()
                }
                if flag("isEnabled") == false { findings.append("The selected control is disabled.") }
                if flag("isClickable") == false {
                    findings.append("The view is not marked clickable. Its parent or a touch listener may handle taps.")
                }
                let points = probes(in: frame)
                if points.isEmpty { findings.append("The selected area has no measurable size.") }
                let samples: [Sample] = points.map { position, point in
                    let hit = tree.hitTestPath(at: point, sceneID: scene.id)
                    return Sample(position: position, point: point, candidateID: hit.last?.id,
                                  candidateClass: hit.last?.className, insideTarget: hit.contains { $0.id == id })
                }
                return TapDiagnosis(viewID: id, method: .androidGeometry, findings: findings, samples: samples)
            }
        }
        throw InspectorError.objectGone(id)
    }

    public var summary: String {
        guard !samples.isEmpty else { return "No points to check" }
        let count = samples.filter(\.insideTarget).count
        let subject: String
        switch method {
        case .uiKit: subject = "UIKit hit the target"
        case .accessibilityHost: subject = "UIKit hit the SwiftUI host"
        case .androidGeometry: subject = "Target appears on top"
        }
        return "\(subject) at \(count) of \(samples.count) points"
    }

    public var limitation: String {
        switch method {
        case .uiKit:
            return "UIKit hit tests only. Gestures and actions were not run."
        case .accessibilityHost:
            return "Only the hosting view was tested. SwiftUI handles its own gestures."
        case .androidGeometry:
            return "Estimated from visible bounds and tree order. Overlap alone does not prove interception."
        }
    }

    public var descriptionText: String {
        var lines = ["#\(viewID) · \(summary)"]
        lines += findings
        for sample in samples {
            let candidate = sample.candidateID.map { "\(sample.candidateClass ?? "View") #\($0)" } ?? "no candidate"
            lines.append("\(sample.position): \(candidate)" + (sample.insideTarget ? " (in target)" : ""))
        }
        lines.append(limitation)
        return lines.joined(separator: "\n")
    }
}
