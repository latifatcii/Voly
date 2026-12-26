import Foundation
import XCTest
import VolyModels
import VolyProtocol
@testable import VolyHost

private actor EditingInspector: MCPInspecting {
    var access = MCPAccess.full
    var alpha: PropValue = .double(1)
    var text: PropValue = .string("unrecorded input")
    var width = 320.0
    var priority: Float = 750
    var approvals = 0
    var writes = 0
    var approved = false
    let app = MCPApp(id: "shop", name: "Shop", bundleIdentifier: nil, pid: 1, simulatorUDID: nil,
                     simulatorName: nil, isShownInVoly: true)

    func apps() -> [MCPApp] { [app] }
    func overview() -> MCPOverview { .init(simulators: [], apps: apps()) }
    func select(view: ObjectID, in appID: String) {}
    func selection() -> (appID: String, viewID: ObjectID)? { nil }
    func appDidChange(_ appID: String) {}
    func noteToolCall(_ name: String) {}
    func relaunch(bundleIdentifier: String, simulatorUDID: String) {}
    func allow(_ access: MCPAccess, approve: Bool = false) { self.access = access; approved = approve }
    func appChangedAlpha() { alpha = .double(0.001) }
    func confirmSourcePatch(_ patch: LiveSourcePatch) throws {
        approvals += 1
        guard approved else { throw InspectorError.unavailable("Declined") }
    }
    func send(_ command: Command, to appID: String = "shop") -> Response {
        switch command {
        case .getProperties(let id):
            return .properties(PropertyBag(objectID: id, view: ["alpha": alpha, "text": text], layer: [:], custom: []))
        case .setProperty(let req):
            writes += 1
            if req.change.property == "text" { text = req.change.value } else { alpha = req.change.value }
            return .ack
        case .getConstraints:
            return .constraints([ConstraintNode(
                id: 9, firstItemID: 1, firstAttribute: .width, relation: .equal,
                secondItemID: nil, secondAttribute: .notAnAttribute, constant: width, multiplier: 1,
                priority: priority, identifier: "card_width", isActive: true, ownerID: 1,
                isSystemGenerated: false, summary: ""
            )])
        case .setConstraint(let req):
            writes += 1
            width = req.change.constant ?? width
            priority = req.change.priority ?? priority
            return .ack
        case .resolveSource:
            return .sourceInfo(SourceInfo(className: "Cart", moduleName: nil, dsymUUID: nil, guessedRelativePath: nil))
        default: return .ack
        }
    }
}

final class LiveEditHistoryTests: XCTestCase, @unchecked Sendable {
    private let inspector = EditingInspector()
    private let history = LiveEditHistory()

    private func call(_ name: String, _ arguments: JSONValue = [:], lookup: SourceLookup? = nil) async throws -> MCPToolResult {
        let toolbox = MCPToolbox(inspector: inspector, resolveSource: { _ in lookup ?? .init(locations: [], note: nil) },
                                 editHistory: history)
        let result = await toolbox.call(name, arguments: arguments)
        return try XCTUnwrap(result)
    }

    private func setAlpha(_ value: Double, origin: String = "Inspector") async throws {
        let command = try LiveTarget.property(.view, "alpha").write(.double(value), view: 1)
        _ = try await history.apply(command, peer: "shop", android: false, origin: origin) { [inspector] in
            await inspector.send($0)
        }
    }

    func testSharedInspectorAndToolUndoRedo() async throws {
        try await setAlpha(0.3)
        try await setAlpha(0.4)
        let initial = try await call("get_edit_history")
        let id = try XCTUnwrap(initial.structuredContent?["nextUndo"])
        let edits = await history.snapshot(peer: "shop").applied
        XCTAssertEqual(edits.count, 1)
        XCTAssertEqual(edits.last?.oldValue, .double(1))
        let undo = try await call("undo_changes", ["edit_id": id])
        XCTAssertFalse(undo.isError, undo.text)
        let restored = await inspector.alpha
        XCTAssertEqual(restored, .double(1))
        let redo = try await call("redo_changes", ["edit_id": id])
        XCTAssertFalse(redo.isError, redo.text)
        let redone = await inspector.alpha
        XCTAssertEqual(redone, .double(0.4))
        _ = try await call("undo_changes")
        let mutation = try await call("set_property", ["view": 1, "property": "alpha", "value": .double(0.25)])
        XCTAssertFalse(mutation.isError, mutation.text)
        let next = await history.snapshot(peer: "shop")
        XCTAssertEqual(next.applied.last?.origin, "Agent")
        XCTAssertEqual(mutation.structuredContent?["edit"]?["edit_id"]?.stringValue, next.applied.last?.id.uuidString)
        XCTAssertTrue(next.undone.isEmpty)
        let differentPeer = await history.snapshot(peer: "another")
        XCTAssertTrue(differentPeer.applied.isEmpty)
        await history.remove(peer: "shop")
        let expired = await history.snapshot(peer: "shop")
        XCTAssertTrue(expired.applied.isEmpty)
    }

    func testReadOnlyStaleIDExternalChangeAndSensitiveInput() async throws {
        let change = try await call("set_property", ["view": 1, "property": "text", "value": "private input"])
        XCTAssertFalse(change.isError)
        XCTAssertEqual(change.structuredContent?["reversible"], .bool(false))
        let empty = try await call("get_edit_history")
        XCTAssertFalse(empty.text.contains("input"))
        let hidden = await history.snapshot(peer: "shop")
        XCTAssertTrue(hidden.applied.isEmpty)
        try await setAlpha(0.5)
        await inspector.allow(.readOnly)
        let denied = try await call("undo_changes")
        XCTAssertTrue(denied.isError)
        await inspector.allow(.full)
        let stale = try await call("undo_changes", ["edit_id": .string(UUID().uuidString)])
        XCTAssertTrue(stale.isError)
        await inspector.appChangedAlpha()
        let conflict = try await call("undo_changes")
        XCTAssertTrue(conflict.isError)
        let actual = await inspector.alpha
        XCTAssertEqual(actual, .double(0.001))
        let count = await history.snapshot(peer: "shop").applied.count
        XCTAssertEqual(count, 1)
    }

    func testConcurrentAgentChangesAreSerializedAndBounded() async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for n in 1...55 {
                group.addTask { try await self.setAlpha(Double(n) / 100, origin: "Agent") }
            }
            try await group.waitForAll()
        }
        let edits = await history.snapshot(peer: "shop").applied
        XCTAssertEqual(edits.count, 50)
        for (first, second) in zip(edits, edits.dropFirst()) {
            XCTAssertEqual(first.newValue, second.oldValue)
        }
        let final = await inspector.alpha
        XCTAssertEqual(edits.last?.newValue, final)
    }

    func testConstraintBoundariesAndUndo() async throws {
        let malformed = try await call("set_constraint", ["view": 1, "constraint": 9, "priority": "bad", "constant": 12])
        XCTAssertTrue(malformed.isError)
        let required = try await call("set_constraint", ["view": 1, "constraint": 9, "priority": 1000])
        XCTAssertTrue(required.isError)
        let priority = try LiveTarget.priority(9, identifier: nil).write(.double(600), view: 1)
        do {
            _ = try await history.apply(priority, peer: "shop", android: true, origin: "Agent") { [inspector] in
                await inspector.send($0)
            }
            XCTFail("Android priority must be rejected")
        } catch {}
        let count = await inspector.writes
        XCTAssertEqual(count, 0)
        let valid = try await call("set_constraint", ["view": 1, "constraint": 9, "priority": 500])
        XCTAssertFalse(valid.isError, valid.text)
        let undo = try await call("undo_changes")
        XCTAssertFalse(undo.isError, undo.text)
        let restored = await inspector.priority
        XCTAssertEqual(restored, 750)
    }

    private func fixture(_ source: String, extension ext: String = "swift") throws -> (URL, SourceLookup) {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        try source.write(to: url, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let file = SourceLocation(className: "Cart", moduleName: nil, role: .viewController,
                                  path: url.path, line: 1, lineOrigin: .declaration, method: .debugInfo)
        return (url, SourceLookup(locations: [file], note: nil))
    }

    func testConfirmedSourceHandoffOnlyForMatchingLiterals() async throws {
        let source = "card.widthAnchor.constraint(equalToConstant: 320).with(identifier: \"card_width\"),\n"
        let (url, lookup) = try fixture(source)
        let set = try await call("set_constraint", ["view": 1, "constraint": 9, "constant": 300])
        XCTAssertFalse(set.isError, set.text)
        let review = try await call("prepare_source_change", lookup: lookup)
        XCTAssertEqual(review.structuredContent?["canRequestApproval"], .bool(true), review.text)
        let id = try XCTUnwrap(review.structuredContent?["edit"]?["edit_id"])
        await inspector.allow(.readOnly)
        let readOnly = try await call("apply_source_change", ["edit_id": id], lookup: lookup)
        XCTAssertTrue(readOnly.isError)
        let noPrompts = await inspector.approvals
        XCTAssertEqual(noPrompts, 0)
        await inspector.allow(.full)
        let denied = try await call("apply_source_change", ["edit_id": id], lookup: lookup)
        XCTAssertTrue(denied.isError)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), source)
        await inspector.allow(.full, approve: true)
        let applied = try await call("apply_source_change", ["edit_id": id], lookup: lookup)
        XCTAssertFalse(applied.isError, applied.text)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), source.replacingOccurrences(of: "320", with: "300"))
        let changed = try await call("prepare_source_change", lookup: lookup)
        XCTAssertEqual(changed.structuredContent?["canRequestApproval"], .bool(false))
    }

    func testIdentifierAndStaleFileProtection() throws {
        let source = "class Cart {\n    card.accessibilityIdentifier = \"cart.card\"\n    card.alpha = 1\n}\n"
        let (url, lookup) = try fixture(source)
        let edit = LiveEdit(id: UUID(), view: 1, identifier: "cart.card", name: "alpha", origin: "Inspector",
                            beforeFrame: nil, afterFrame: nil, oldValue: .double(1), newValue: .double(0.5),
                            target: .property(.view, "alpha"), timestamp: .now)
        XCTAssertEqual(LiveSourcePatch.refine(lookup, identifier: edit.identifier).locations.first?.line, 2)
        let patch = try XCTUnwrap(LiveSourcePatch.prepare(edit, in: lookup))
        XCTAssertEqual(patch.line, 3)
        XCTAssertTrue(patch.newLine.contains("card.alpha = 0.5"))
        try (source + source).write(to: url, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try patch.apply())
        XCTAssertNil(LiveSourcePatch.prepare(edit, in: lookup))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), source + source)
    }

    func testAndroidXMLAndComposeIdentifiers() throws {
        let (_, compose) = try fixture("Modifier\n    .testTag(\"cart.card\")", extension: "kt")
        XCTAssertEqual(LiveSourcePatch.refine(compose, identifier: "cart.card").locations.first?.line, 2)
        let (url, lookup) = try fixture("<View\n android:id=\"@+id/card\"\n android:layout_width=\"320dp\" android:text=\"private\" />", extension: "xml")
        let edit = LiveEdit(id: UUID(), view: 1, identifier: "card", name: "layout_width", origin: "Inspector",
                            beforeFrame: nil, afterFrame: nil, oldValue: .double(320), newValue: .double(340),
                            target: .constant(9, identifier: "layout_width"), timestamp: .now)
        XCTAssertEqual(LiveSourcePatch.refine(lookup, identifier: "card").locations.first?.line, 2)
        let patch = try XCTUnwrap(LiveSourcePatch.prepare(edit, in: lookup))
        XCTAssertFalse(patch.preview.contains("private"))
        let viaProperty = LiveEdit(id: UUID(), view: 1, identifier: "card", name: "layout_width", origin: "Inspector",
                                   beforeFrame: nil, afterFrame: nil, oldValue: .string("320dp"), newValue: .string("340dp"),
                                   target: .property(.custom, "layout_width"), timestamp: .now)
        XCTAssertEqual(LiveSourcePatch.prepare(viaProperty, in: lookup)?.preview, patch.preview)
        try patch.apply()
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("340dp"))
    }
}
