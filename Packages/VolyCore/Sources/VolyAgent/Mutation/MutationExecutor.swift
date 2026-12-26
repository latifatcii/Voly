#if canImport(UIKit)
import UIKit
#if !VOLY_UNIFIED_BUILD
import VolyModels
#endif
#if !VOLY_UNIFIED_BUILD
import VolyCodables
#endif
#if !VOLY_UNIFIED_BUILD
import VolyProtocol
#endif

@MainActor
public final class MutationExecutor {
    unowned let registry: ObjectRegistry
    let texts: TextStyleKeeper

    public init(registry: ObjectRegistry) {
        self.registry = registry
        self.texts = TextStyleKeeper()
    }

    public func applyProperty(_ request: SetPropertyRequest) throws {
        guard let target = registry.object(for: request.objectID) else {
            throw InspectorError.objectGone(request.objectID)
        }
        switch request.scope {
        case .view:
            guard let view = target as? UIView else { throw InspectorError.objectGone(request.objectID) }
            try ViewOps.apply(request.change, to: view)
            view.setNeedsLayout()
        case .layer:
            guard let view = target as? UIView else { throw InspectorError.objectGone(request.objectID) }
            try LayerOps.apply(request.change, to: view.layer)
        case .custom:
            guard let view = target as? UIView else { throw InspectorError.objectGone(request.objectID) }
            if RuntimeScanner.isSecure(view) {
                // Avoid KVC, custom callbacks and text style caches on secure inputs.
                guard request.change.property == "text", case let .string(text) = request.change.value else {
                    throw InspectorError.unsupportedProperty(request.change.property)
                }
                if let field = view as? UITextField, field.isSecureTextEntry { field.text = text }
                else if let field = view as? UITextView, field.isSecureTextEntry { field.text = text }
                else { throw InspectorError.unsupportedProperty(request.change.property) }
                return
            }
            try CustomOps.apply(request.change, to: view, texts: texts)
        }
    }

    public func applyConstraint(_ request: SetConstraintRequest) throws {
        guard let constraint = registry.object(for: request.constraintID) as? NSLayoutConstraint else {
            throw InspectorError.objectGone(request.constraintID)
        }
        let anchor = registry.object(for: request.anchorObjectID) as? UIView
        if let p = request.change.priority {
            guard (1...1000).contains(p) else { throw InspectorError.unsupportedValue }
            if constraint.isActive, (constraint.priority == .required) != (p == 1000) {
                throw InspectorError.unavailable("An installed constraint cannot cross required priority.")
            }
        }
        if let c = request.change.constant {
            guard c.isFinite else { throw InspectorError.unsupportedValue }
            constraint.constant = CGFloat(c)
        }
        if let p = request.change.priority {
            constraint.priority = UILayoutPriority(p)
        }
        if let active = request.change.isActive {
            constraint.isActive = active
        }
        let container = anchor?.window ?? anchor?.superview ?? anchor
        container?.setNeedsLayout()
        container?.layoutIfNeeded()
    }
}

@MainActor
enum ViewOps {
    static func apply(_ change: PropertyChange, to view: UIView) throws {
        switch change.property {
        case "alpha":
            view.alpha = CGFloat(try change.value.asDouble())
        case "isHidden":
            view.isHidden = try change.value.asBool()
        case "clipsToBounds":
            view.clipsToBounds = try change.value.asBool()
        case "backgroundColor":
            view.backgroundColor = change.value == .null ? nil : UIColor(cgColor: try change.value.asColor().cg)
        case "tintColor":
            view.tintColor = change.value == .null ? nil : UIColor(cgColor: try change.value.asColor().cg)
        case "contentMode":
            let raw = Int(try change.value.asInt())
            if let mode = UIView.ContentMode(rawValue: raw) {
                view.contentMode = mode
            } else {
                throw InspectorError.unsupportedValue
            }
        case "isUserInteractionEnabled":
            view.isUserInteractionEnabled = try change.value.asBool()
        default:
            throw InspectorError.unsupportedProperty(change.property)
        }
    }
}

@MainActor
enum LayerOps {
    static func apply(_ change: PropertyChange, to layer: CALayer) throws {
        switch change.property {
        case "cornerRadius":
            layer.cornerRadius = CGFloat(try change.value.asDouble())
        case "borderWidth":
            layer.borderWidth = CGFloat(try change.value.asDouble())
        case "borderColor":
            layer.borderColor = change.value == .null ? nil : try change.value.asColor().cg
        case "shadowColor":
            layer.shadowColor = change.value == .null ? nil : try change.value.asColor().cg
        case "shadowOpacity":
            layer.shadowOpacity = Float(try change.value.asDouble())
        case "shadowRadius":
            layer.shadowRadius = CGFloat(try change.value.asDouble())
        case "shadowOffset":
            layer.shadowOffset = try change.value.asSize().cg
        case "masksToBounds":
            layer.masksToBounds = try change.value.asBool()
        case "shouldRasterize":
            layer.shouldRasterize = try change.value.asBool()
        case "rasterizationScale":
            layer.rasterizationScale = CGFloat(try change.value.asDouble())
        case "opacity":
            layer.opacity = Float(try change.value.asDouble())
        case "isOpaque":
            layer.isOpaque = try change.value.asBool()
        default:
            throw InspectorError.unsupportedProperty(change.property)
        }
    }
}

@MainActor
enum CustomOps {
    static func apply(_ change: PropertyChange, to view: UIView, texts: TextStyleKeeper) throws {
        if let setter = CustomInspectableRegistry.shared.setter(for: view, named: change.property) {
            setter(view, change.value)
            view.setNeedsLayout()
            return
        }
        // Fall back to KVC.
        let sel = NSSelectorFromString("set\(change.property.volyCapitalizedFirst):")
        guard view.responds(to: sel) else {
            throw InspectorError.unsupportedProperty(change.property)
        }
        // Text is the one value whose plain setter restyles what it replaces;
        // set it so that the font and the rest of the styling stay as they are.
        if case .string(let text) = change.value, texts.setText(text, property: change.property, on: view) {
            view.setNeedsLayout()
            return
        }
        switch change.value {
        case .string(let s): view.setValue(s, forKey: change.property)
        case .bool(let b):   view.setValue(b, forKey: change.property)
        case .int(let i):    view.setValue(i, forKey: change.property)
        case .double(let d): view.setValue(d, forKey: change.property)
        case .color(let c):  view.setValue(UIColor(cgColor: c.cg), forKey: change.property)
        case .url(let u):    view.setValue(u, forKey: change.property)
        case .rect(let r):   view.setValue(NSValue(cgRect: r.cg), forKey: change.property)
        case .size(let s):   view.setValue(NSValue(cgSize: s.cg), forKey: change.property)
        case .point(let p):  view.setValue(NSValue(cgPoint: p.cg), forKey: change.property)
        case .null:          view.setValue(nil, forKey: change.property)
        default: throw InspectorError.unsupportedValue
        }
        view.setNeedsLayout()
    }
}

extension String {
    var volyCapitalizedFirst: String {
        guard let first = first else { return self }
        return String(first).uppercased() + dropFirst()
    }
}
#endif
