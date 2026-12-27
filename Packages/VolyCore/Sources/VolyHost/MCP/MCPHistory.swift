import Foundation
import VolyModels
import VolyProtocol

extension MCPToolbox {
    static let historyTools: [MCPTool] = {
        let editID = ("edit_id", string("UUID from get_edit_history. For undo or redo, reject a different latest edit."))
        return [
            MCPTool(name: "get_edit_history", title: "Inspect live edits",
                    description: "The running process's reversible Inspector and agent edits, oldest first, with observed values and frames. Only recent changes in memory. Input fields and arbitrary strings are excluded.",
                    inputSchema: schema([app])),
            MCPTool(name: "undo_changes", title: "Undo a live edit",
                    description: "Undo the latest reversible edit if the current value still matches. Source files stay unchanged.",
                    inputSchema: schema([app, editID]), changesApp: true),
            MCPTool(name: "redo_changes", title: "Redo a live edit",
                    description: "Reapply the last undone edit after checking the live value.",
                    inputSchema: schema([app, editID]), changesApp: true),
            MCPTool(name: "prepare_source_change", title: "Prepare a fix for the IDE",
                    description: "Explain a confirmed live change with source candidates, before and after values and a reviewable literal replacement where unambiguous. Defaults to latest applied edit. Never writes a file.",
                    inputSchema: schema([app, editID])),
            MCPTool(name: "apply_source_change", title: "Request approval for a source edit",
                    description: "Ask the user in Voly.app to choose a file if needed and review the exact literal change from prepare_source_change. Only a local approval writes the file. Rebuild and verify separately.",
                    inputSchema: schema([app, editID], required: ["edit_id"]), changesApp: true)
        ]
    }()

    func runHistoryTool(_ name: String, _ arguments: Arguments) async throws -> MCPToolResult {
        let app = try await targetApp(arguments)
        let state = await editHistory.snapshot(peer: app.id)
        let expected = arguments.string("edit_id").flatMap(UUID.init(uuidString:))
        if arguments.raw["edit_id"] != nil && expected == nil { throw ToolError("edit_id must be an edit UUID.") }
        switch name {
        case "get_edit_history":
            let lines = state.applied.map { "\($0.id.uuidString) · \($0.origin) · \($0.summary)" }
            let redo = state.undone.last.map { "\nRedo: \($0.id.uuidString) · \($0.summary)" } ?? ""
            return .report((lines.isEmpty ? "No reversible changes in this process." : lines.joined(separator: "\n")) + redo, data: [
                "applied": .array(state.applied.map(\.json)),
                "undone": .array(state.undone.map(\.json)),
                "nextUndo": state.applied.last.map { .string($0.id.uuidString) } ?? .null,
                "nextRedo": state.undone.last.map { .string($0.id.uuidString) } ?? .null
            ])
        case "undo_changes", "redo_changes":
            let redo = name == "redo_changes"
            let edit = try await editHistory.replay(peer: app.id, redo: redo, expectedID: expected, android: app.platform == .android) {
                try await send($0, to: app)
            }
            await inspector.appDidChange(app.id)
            return .report("\(redo ? "Redid" : "Undid") \(edit.name) on #\(edit.view). Verified value: \(redo ? edit.after : edit.before).",
                           data: ["edit": edit.json, "action": .string(name)])
        case "prepare_source_change", "apply_source_change":
            guard arguments.raw.keys.allSatisfy({ $0 == "app" || $0 == "edit_id" }) else {
                throw ToolError("Pass only app and edit_id. The user chooses and approves the file in Voly.")
            }
            if name == "apply_source_change", expected == nil { throw ToolError("Supply edit_id from prepare_source_change.") }
            guard let edit = state.applied.last(where: { expected == nil || $0.id == expected }) else {
                throw ToolError("No matching applied edit in this process. Use get_edit_history.")
            }
            guard try await edit.target.read(edit.view, send: { try await send($0, to: app) }) == edit.newValue else {
                throw ToolError("The app no longer has this value. Review get_edit_history and the live view.")
            }
            var lookup = SourceLookup(locations: [], note: nil)
            if case .sourceInfo(let source)? = try? await send(.resolveSource(objectID: edit.view), to: app) {
                lookup = await resolveSource(source)
            }
            let review = LiveSourcePatch.review(edit, in: lookup)
            let guidance = [review.lookup.note, review.guidance].compactMap { $0 }.joined(separator: " ")
            if name == "apply_source_change" {
                guard !review.choices.isEmpty else { throw ToolError(guidance) }
                try Task.checkCancellation()
                guard await inspector.access == .full else {
                    throw ToolError("Source change permission expired. No file was written.")
                }
                let index = review.choices.count == 1 ? 0 : try await inspector.chooseSourcePatch(review.choices)
                guard review.choices.indices.contains(index), await inspector.access == .full else {
                    throw ToolError("The source selection expired. No file was written.")
                }
                let patch = review.choices[index]
                try Task.checkCancellation()
                try await inspector.confirmSourcePatch(patch)
                guard await inspector.access == .full,
                      try await edit.target.read(edit.view, send: { try await send($0, to: app) }) == edit.newValue,
                      await editHistory.snapshot(peer: app.id).applied.contains(where: { $0.id == edit.id }) else {
                    throw ToolError("The live change expired while reviewing it. No file was written.")
                }
                try Task.checkCancellation()
                try patch.apply()
                return .report("Updated \(patch.url.path):\(patch.line). Rebuild and use verify_fix to check the result.",
                               data: ["path": .string(patch.url.path), "line": .int(Int64(patch.line)), "edit": edit.json])
            }
            let candidates = review.choices.isEmpty
                ? review.lookup.locations.prefix(8).map { $0.path + ($0.line.map { ":\($0)" } ?? "") }
                : review.choices.map { "\($0.url.path):\($0.line)" }
            var lines = ["\(app.name) · \(edit.summary)", "Edit \(edit.id.uuidString)"]
            if let first = edit.beforeFrame, let last = edit.afterFrame {
                lines.append("Frame (\(app.platform == .android ? "dp" : "pt")): \(first) → \(last)")
            }
            if let patch = review.unique {
                lines.append("Review this change:\n" + patch.preview)
            } else {
                lines.append(guidance)
                lines.append(contentsOf: candidates)
            }
            lines.append("After editing, rebuild and check the same element using its stable identifier.")
            return .report(lines.joined(separator: "\n"), data: [
                "edit": edit.json, "candidates": .array(candidates.map(JSONValue.string)),
                "canRequestApproval": .bool(!review.choices.isEmpty),
                "requiresFileSelection": .bool(review.choices.count > 1),
                "guidance": guidance.isEmpty ? .null : .string(guidance),
                "preview": review.unique.map { .string($0.preview) } ?? .null
            ])
        default: throw ToolError("Unknown history tool.")
        }
    }
}

extension LiveEditHistory.Outcome {
    var json: JSONValue {
        [
            "reversible": .bool(recorded != nil),
            "edit": recorded?.json ?? .null,
            "note": note.map(JSONValue.string) ?? .null
        ]
    }
}

private extension LiveEdit {
    var json: JSONValue {
        [
            "edit_id": .string(id.uuidString), "origin": .string(origin), "view": .string(String(view)),
            "identifier": identifier.map(JSONValue.string) ?? .null, "property": .string(name),
            "before": .string(before), "after": .string(after),
            "beforeFrame": beforeFrame.map(JSONValue.string) ?? .null,
            "afterFrame": afterFrame.map(JSONValue.string) ?? .null
        ]
    }
}
