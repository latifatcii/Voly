import AppKit
import SwiftUI
import VolyHost
import VolyModels

/// Shared by the Layout and Properties editors. History follows the process,
/// not the selection, so picking a new view doesn't lose the last edit.
struct LiveHistoryPanel: View {
    @Bindable var session: InspectorSession
    @State private var snapshot = LiveEditHistory.Snapshot()
    @State private var expanded = false
    @State private var working = false
    @State private var review: Review?

    private struct Review {
        let edit: LiveEdit
        let text: String
        let canApply: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !snapshot.applied.isEmpty || !snapshot.undone.isEmpty {
                HStack(spacing: 6) {
                    Button {
                        expanded.toggle()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            Text("Live edits")
                            VolyChip(text: "\(snapshot.applied.count)")
                        }
                    }
                    .buttonStyle(.plain)
                    Spacer(minLength: 0)
                    if working { ProgressView().controlSize(.mini) }
                    Button("Undo") { if let edit = snapshot.applied.last { run("undo_changes", edit) } }
                        .buttonStyle(VolyTextButtonStyle())
                        .disabled(snapshot.applied.isEmpty)
                    Button("Redo") { if let edit = snapshot.undone.last { run("redo_changes", edit) } }
                        .buttonStyle(VolyTextButtonStyle())
                        .disabled(snapshot.undone.isEmpty)
                }
                .font(VolyTheme.small)
                .foregroundStyle(VolyTheme.dim)
                VStack(alignment: .leading, spacing: 7) {
                    if snapshot.applied.isEmpty {
                        Text("All recorded edits undone.").foregroundStyle(VolyTheme.dim)
                    }
                    ForEach(snapshot.applied.reversed().prefix(expanded ? 50 : 1)) { edit in
                        HStack(spacing: 5) {
                            Text(edit.summary)
                                .font(VolyTheme.code(11))
                                .lineLimit(2)
                                .textSelection(.enabled)
                                .help(edit.summary)
                            Spacer(minLength: 2)
                            if edit.origin == "Agent" { VolyChip(text: edit.origin, color: VolyTheme.selection) }
                            Button("Review") { run("prepare_source_change", edit) }
                                .buttonStyle(VolyTextButtonStyle())
                                .help("See measurements and prepare a change for the IDE")
                        }
                    }
                    if let review {
                        Divider()
                        Text(review.text)
                            .font(VolyTheme.code(11))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Button("Copy for AI") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(review.text, forType: .string)
                                session.state.actionStatus = ActionStatus(message: "Copied fix summary.", isError: false)
                            }
                            if review.canApply {
                                Button("Apply to Source…") { run("apply_source_change", review.edit) }
                            }
                            Spacer(minLength: 0)
                            Button("Close") { self.review = nil }
                        }
                        .buttonStyle(VolyTextButtonStyle())
                    }
                }
                .volyCard(padding: 9)
            }
        }
        .disabled(working)
        .task(id: session.state.activePeerID) {
            snapshot = .init()
            review = nil
            guard let peer = session.state.activePeerID else { return }
            for await next in await session.editHistory.updates(peer: peer) {
                guard !Task.isCancelled, session.state.activePeerID == peer else { return }
                snapshot = next
                review = nil
            }
        }
    }

    private func run(_ name: String, _ edit: LiveEdit) {
        let peer = session.state.activePeerID
        working = true
        Task { @MainActor in
            defer { working = false }
            guard session.state.activePeerID == peer else { return }
            do {
                let result = try await session.runInspectorTool(name, ["edit_id": .string(edit.id.uuidString)])
                if name == "prepare_source_change" {
                    review = Review(edit: edit, text: result.text,
                                    canApply: result.structuredContent?["canRequestApproval"]?.boolValue == true)
                } else {
                    review = nil
                    session.state.actionStatus = ActionStatus(message: result.text, isError: false)
                }
            } catch {
                guard session.state.activePeerID == peer else { return }
                session.state.actionStatus = ActionStatus(
                    message: (error as? InspectorError)?.humanDescription ?? error.localizedDescription, isError: true
                )
            }
        }
    }
}

extension MCPSessionBridge {
    func chooseSourcePatch(_ choices: [LiveSourcePatch]) async throws -> Int {
        guard NSApp.modalWindow == nil else {
            throw InspectorError.unavailable("Finish reviewing the current dialog first.")
        }
        let alert = NSAlert()
        alert.messageText = "Which source file should Voly review?"
        alert.informativeText = "Several files contain this identifier and previous value. You’ll review the exact change next."
        let files = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 480, height: 26), pullsDown: false)
        files.addItem(withTitle: "Choose a file…")
        for choice in choices {
            files.addItem(withTitle: "\(choice.url.path):\(choice.line)")
        }
        alert.accessoryView = files
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Review Change")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn, files.indexOfSelectedItem > 0 else {
            throw InspectorError.unavailable("No file selected. No source file was changed.")
        }
        return files.indexOfSelectedItem - 1
    }

    func confirmSourcePatch(_ patch: LiveSourcePatch) async throws {
        guard NSApp.modalWindow == nil else {
            throw InspectorError.unavailable("Finish reviewing the current dialog first.")
        }
        let alert = NSAlert()
        alert.messageText = "Apply this change to your source file?"
        alert.informativeText = patch.preview + "\n\nSave pending changes in your editor first. Undo in Voly only affects live edits."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Apply to Source")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else {
            throw InspectorError.unavailable("Cancelled. No source file was changed.")
        }
    }
}
