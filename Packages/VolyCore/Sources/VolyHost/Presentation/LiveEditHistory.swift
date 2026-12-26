import Foundation
import VolyModels
import VolyProtocol

/// A confirmed, reversible change. Never persisted or reused after a relaunch.
public struct LiveEdit: Sendable, Identifiable {
    public let id: UUID
    public let view: ObjectID
    public let identifier: String?
    public let name: String
    public let origin: String
    public let beforeFrame: String?
    public let afterFrame: String?
    public var before: String { MCPToolbox.describe(oldValue) }
    public var after: String { MCPToolbox.describe(newValue) }
    public var summary: String {
        let target = identifier.map { " (\($0))" } ?? ""
        return "#\(view)\(target) · \(name)  \(before) → \(after)"
    }

    let oldValue: PropValue
    let newValue: PropValue
    let target: LiveTarget
    let timestamp: ContinuousClock.Instant
}

enum LiveTarget: Sendable, Equatable {
    case property(SetPropertyRequest.Scope, String)
    case constant(ObjectID, identifier: String?)
    case priority(ObjectID, identifier: String?)

    var name: String {
        switch self {
        case let .property(scope, name): return "\(scope.rawValue).\(name)"
        case let .constant(id, identifier): return "\(identifier ?? "#\(id)").constant"
        case let .priority(id, identifier): return "\(identifier ?? "#\(id)").priority"
        }
    }

    func write(_ value: PropValue, view: ObjectID) throws -> Command {
        switch self {
        case let .property(scope, key):
            return .setProperty(.init(objectID: view, scope: scope, change: .init(property: key, value: value)))
        case let .constant(id, _):
            return .setConstraint(.init(constraintID: id, anchorObjectID: view, change: .init(constant: try value.asDouble())))
        case let .priority(id, _):
            return .setConstraint(.init(constraintID: id, anchorObjectID: view, change: .init(priority: Float(try value.asDouble()))))
        }
    }

    func read(_ view: ObjectID, send: LiveEditHistory.Sender) async throws -> PropValue? {
        switch self {
        case let .property(scope, name):
            guard case .properties(let bag) = try await send(.getProperties(objectID: view)), bag.objectID == view else { return nil }
            switch scope {
            case .view: return bag.view[name]
            case .layer: return bag.layer[name]
            case .custom: return bag.custom.first { $0.name == name && !$0.isReadOnly }?.currentValue
            }
        case let .constant(id, _), let .priority(id, _):
            guard case .constraints(let constraints) = try await send(.getConstraints(objectID: view)),
                  let item = constraints.first(where: { $0.id == id }) else { return nil }
            if case .priority = self { return .double(Double(item.priority)) }
            return .double(item.constant)
        }
    }
}

public actor LiveEditHistory {
    public typealias Sender = @Sendable (Command) async throws -> Response

    public struct Snapshot: Sendable {
        public fileprivate(set) var applied: [LiveEdit] = []
        public fileprivate(set) var undone: [LiveEdit] = []
        public init() {}
    }

    public struct Outcome: Sendable {
        public let recorded: LiveEdit?
        public let note: String?
    }

    private var sessions: [String: Snapshot] = [:]
    private var subscriptions: [String: [UUID: AsyncStream<Snapshot>.Continuation]] = [:]
    private var queues: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var removed: Set<String> = []

    public init() {}

    public func snapshot(peer: String) -> Snapshot { sessions[peer] ?? Snapshot() }

    public func updates(peer: String) -> AsyncStream<Snapshot> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Snapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        subscriptions[peer, default: [:]][id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.unsubscribe(peer, id) } }
        continuation.yield(snapshot(peer: peer))
        return stream
    }

    private func unsubscribe(_ peer: String, _ id: UUID) {
        subscriptions[peer]?[id] = nil
        if subscriptions[peer]?.isEmpty == true { subscriptions[peer] = nil }
    }

    private func publish(_ peer: String, _ snapshot: Snapshot) {
        sessions[peer] = snapshot
        for subscription in subscriptions[peer, default: [:]].values { subscription.yield(snapshot) }
    }

    public func remove(peer: String) {
        if queues[peer] != nil { removed.insert(peer) }
        sessions[peer] = nil
        for subscription in subscriptions.removeValue(forKey: peer)?.values ?? [:].values {
            subscription.yield(Snapshot())
            subscription.finish()
        }
    }

    // An actor alone does not serialize read/write/read across suspension points.
    private func acquire(_ peer: String) async {
        if queues[peer] == nil { queues[peer] = []; return }
        await withCheckedContinuation { queues[peer, default: []].append($0) }
    }

    private func release(_ peer: String) {
        if queues[peer]?.isEmpty == false { queues[peer]?.removeFirst().resume() }
        else { queues[peer] = nil; removed.remove(peer) }
    }

    private func validate(_ peer: String) throws {
        try Task.checkCancellation()
        guard !removed.contains(peer) else { throw InspectorError.unavailable("The app disconnected.") }
    }

    private static func node(_ id: ObjectID, _ send: Sender) async -> ViewNode? {
        guard case .subtree(let view)? = try? await send(.getSubtree(objectID: id, maxDepth: 0)), view.id == id else { return nil }
        return view
    }

    private static func frame(_ node: ViewNode?) -> String? {
        node.map { ScreenDescriptionFormatter.frame($0.windowFrame ?? $0.frame) }
    }

    /// Never retain editable field content, arbitrary strings, collections, or URLs.
    private static func canKeep(_ value: PropValue, on node: ViewNode?, target: LiveTarget, android: Bool) -> Bool {
        switch value {
        case .url, .arrayOf, .dictOf: return false
        case .string(let s):
            guard case let .property(_, property) = target, s.utf8.count <= 1024 else { return false }
            if android {
                switch property {
                case "layout_width", "layout_height":
                    return ["match_parent", "wrap_content"].contains(s) || Self.dimension(s) != nil
                case "visibility": return ["visible", "invisible", "gone"].contains(s)
                case "orientation": return ["horizontal", "vertical"].contains(s)
                default: break
                }
            }
            guard property == "text", let node else { return false }
            return android ? ["TextView", "Button"].contains(node.className)
                : node.label != nil && ["UILabel", "UIButton"].contains(node.className)
        case .null:
            guard !android, case let .property(_, name) = target else { return false }
            return ["backgroundColor", "tintColor", "shadowColor", "borderColor"].contains(name)
        default: return true
        }
    }

    static func dimension(_ value: String) -> String? {
        guard value.range(of: #"\A[0-9]{1,8}(?:\.[0-9]{1,4})?dp\z"#, options: .regularExpression) != nil else { return nil }
        return String(value.dropLast(2))
    }

    /// Reversible property and single-field constraint edits. Active changes
    /// can release a constraint, making later undo unsafe.
    public func apply(_ command: Command, peer: String, android: Bool, origin: String, send: Sender) async throws -> Outcome {
        await acquire(peer)
        defer { release(peer) }
        try validate(peer)

        let view: ObjectID
        let target: LiveTarget?
        let old: PropValue?
        switch command {
        case .setProperty(let request):
            view = request.objectID
            target = .property(request.scope, request.change.property)
            old = try await target?.read(view, send: send)
        case .setConstraint(let request):
            view = request.anchorObjectID
            let change = request.change
            guard !android || (change.isActive == nil && change.priority == nil) else {
                throw InspectorError.invalidCommand("Android layout parameters only support constant changes.")
            }
            if let priority = change.priority, !(1...1000).contains(priority) { throw InspectorError.unsupportedValue }
            if let constant = change.constant, !constant.isFinite { throw InspectorError.unsupportedValue }
            if case .constraints(let constraints) = try await send(.getConstraints(objectID: view)) {
                guard let item = constraints.first(where: { $0.id == request.constraintID }) else {
                    throw InspectorError.unavailable("This constraint no longer belongs to the chosen view.")
                }
                if let priority = change.priority, (priority == 1000) != (item.priority == 1000), item.isActive {
                    throw InspectorError.unavailable("An installed constraint cannot cross required priority.")
                }
                if change.constant != nil && change.priority == nil && change.isActive == nil {
                    target = .constant(item.id, identifier: item.identifier)
                    old = .double(item.constant)
                } else if change.priority != nil && change.constant == nil && change.isActive == nil {
                    target = .priority(item.id, identifier: item.identifier)
                    old = .double(Double(item.priority))
                } else {
                    target = nil
                    old = nil
                }
            } else {
                target = nil
                old = nil
            }
        default: throw InspectorError.invalidCommand("Expected a live property or constraint change.")
        }

        let before = await Self.node(view, send)
        try validate(peer)
        let reply = try await send(command)
        switch reply {
        case .error(let error): throw error
        case .ack, .subtree: break
        default: throw InspectorError.unavailable("Unexpected response to edit.")
        }
        if android { try? await Task.sleep(for: .milliseconds(40)) }
        let now = try? await target?.read(view, send: send)
        let after = await Self.node(view, send)
        try validate(peer)
        var state = snapshot(peer: peer)
        state.undone.removeAll()
        defer { publish(peer, state) }

        guard let target, let old, let now else {
            return Outcome(recorded: nil, note: "The edit could not be read back for undo.")
        }
        guard Self.canKeep(old, on: before, target: target, android: android),
              Self.canKeep(now, on: after, target: target, android: android) else {
            return Outcome(recorded: nil, note: "This value is excluded from history.")
        }
        guard old != now else { return Outcome(recorded: nil, note: "Readback shows no change.") }

        let instant = ContinuousClock.now
        var original = old
        var frame = Self.frame(before)
        // Coalesce rapid typing / colour drags, never distinct agent tool calls.
        if origin == "Inspector", let last = state.applied.last,
           last.view == view, last.origin == origin, last.target == target,
           last.newValue == old, last.timestamp.duration(to: instant) < .milliseconds(650) {
            original = last.oldValue
            frame = last.beforeFrame
            state.applied.removeLast()
        }
        guard original != now else { return Outcome(recorded: nil, note: nil) }
        let edit = LiveEdit(
            id: UUID(), view: view, identifier: after?.accessibilityIdentifier ?? before?.accessibilityIdentifier,
            name: target.name, origin: origin, beforeFrame: frame, afterFrame: Self.frame(after),
            oldValue: original, newValue: now, target: target, timestamp: instant
        )
        state.applied.append(edit)
        if state.applied.count > 50 { state.applied.removeFirst() }
        return Outcome(recorded: edit, note: nil)
    }

    public func replay(peer: String, redo: Bool, expectedID: UUID? = nil, android: Bool, send: Sender) async throws -> LiveEdit {
        await acquire(peer)
        defer { release(peer) }
        try validate(peer)
        var state = snapshot(peer: peer)
        guard let edit = redo ? state.undone.last : state.applied.last else {
            throw InspectorError.unavailable(redo ? "Nothing to redo." : "Nothing to undo.")
        }
        guard expectedID == nil || expectedID == edit.id else {
            throw InspectorError.unavailable("History changed. Review the latest edit first.")
        }
        let expected = redo ? edit.oldValue : edit.newValue
        let desired = redo ? edit.newValue : edit.oldValue
        guard try await edit.target.read(edit.view, send: send) == expected else {
            throw InspectorError.unavailable("The value changed outside Voly. Refusing to overwrite it.")
        }
        try validate(peer)
        let response = try await send(edit.target.write(desired, view: edit.view))
        if case .error(let error) = response { throw error }
        if android { try? await Task.sleep(for: .milliseconds(40)) }
        guard try await edit.target.read(edit.view, send: send) == desired else {
            throw InspectorError.unavailable("Could not confirm the restored value. Inspect the view again.")
        }
        try validate(peer)
        if redo { state.undone.removeLast(); state.applied.append(edit) }
        else { state.applied.removeLast(); state.undone.append(edit) }
        publish(peer, state)
        return edit
    }
}
