#if canImport(UIKit)
import UIKit
#if !VOLY_UNIFIED_BUILD
import VolyCodables
#endif
#if !VOLY_UNIFIED_BUILD
import VolyModels
#endif

/// Bidirectional registry that maps opaque `ObjectID`s to weakly-retained UIKit objects.
///
/// - Keys are handed out monotonically, local to the current session.
/// - Backing store is an `NSMapTable` with weak values so deallocated objects are
///   silently dropped without crashing the agent.
/// - Thread-affinity: `@MainActor` — all UIKit access happens on main, so we inherit that.
@MainActor
public final class ObjectRegistry {
    private let forward = NSMapTable<NSNumber, AnyObject>(keyOptions: .strongMemory, valueOptions: .weakMemory)
    private let reverse = NSMapTable<AnyObject, NSNumber>(keyOptions: .weakMemory, valueOptions: .strongMemory)
    private var nextID: UInt64 = 1

    // Accessibility objects may be recreated on every read. Keep our own
    // handles alive only while the host and the element still exist.
    var includesSwiftUI = false
    private let hosts = NSMapTable<UIView, AccessibilityNodes>.weakToStrongObjects()

    public init() {}

    func bind(_ elements: [AccessibilityElementDescription], to host: UIView) -> [AccessibilityElementDescription] {
        let table = hosts.object(forKey: host) ?? AccessibilityNodes()
        hosts.setObject(table, forKey: host)
        var occurrences: [AccessibilityNodes.Key: Int] = [:]
        var current: [AccessibilityNodes.Key: [AccessibilityNode]] = [:]
        let bound = elements.map { element in
            let key = AccessibilityNodes.Key(identifier: element.identifier,
                label: element.identifier == nil ? element.label : nil,
                role: element.traits.first)
            let index = occurrences[key, default: 0]
            occurrences[key] = index + 1
            let node: AccessibilityNode
            if let previous = table.nodes[key], previous.indices.contains(index) {
                node = previous[index]
            } else {
                node = AccessibilityNode(host: host)
            }
            current[key, default: []].append(node)
            return AccessibilityElementDescription(id: id(for: node), label: element.label, value: element.value,
                identifier: element.identifier, traits: element.traits, frame: element.frame)
        }
        table.nodes = current
        return bound
    }

    /// Re-read the host whenever a saved id is used. A disappeared element
    /// must never silently turn a crop or a selection into the entire host.
    func accessibilityNode(for id: ObjectID) throws -> (UIView, AccessibilityElementDescription)? {
        guard let handle = object(for: id) as? AccessibilityNode else { return nil }
        guard let host = handle.host,
              let element = ScreenDescriber(registry: self).accessibilityElements(of: host)?.first(where: { $0.id == id })
        else { throw InspectorError.objectGone(id) }
        return (host, element)
    }

    @MainActor
    struct Target {
        let view: UIView
        let element: AccessibilityElementDescription?
        var frame: CGRect { element?.frame.cg ?? view.convert(view.bounds, to: nil) }
        var localBounds: CGRect {
            element.map { view.convert($0.frame.cg, from: nil) } ?? view.bounds
        }
    }

    func target(for id: ObjectID) throws -> Target {
        if let view = object(for: id) as? UIView { return Target(view: view, element: nil) }
        guard let (host, element) = try accessibilityNode(for: id) else { throw InspectorError.objectGone(id) }
        return Target(view: host, element: element)
    }

    @discardableResult
    public func id(for object: AnyObject) -> ObjectID {
        if let existing = reverse.object(forKey: object) {
            return existing.uint64Value
        }
        let id = nextID
        nextID &+= 1
        let key = NSNumber(value: id)
        forward.setObject(object, forKey: key)
        reverse.setObject(key, forKey: object)
        return id
    }

    public func object(for id: ObjectID) -> AnyObject? {
        forward.object(forKey: NSNumber(value: id))
    }

    public func drop(id: ObjectID) {
        forward.removeObject(forKey: NSNumber(value: id))
    }

    public func reset() {
        hosts.removeAllObjects()
        includesSwiftUI = false
        forward.removeAllObjects()
        reverse.removeAllObjects()
        nextID = 1
    }
}

@MainActor
private final class AccessibilityNode: NSObject {
    weak var host: UIView?
    init(host: UIView) { self.host = host }
}

@MainActor
private final class AccessibilityNodes: NSObject {
    struct Key: Hashable {
        let identifier: String?
        let label: String?
        let role: String?
    }
    var nodes: [Key: [AccessibilityNode]] = [:]
}
#endif
