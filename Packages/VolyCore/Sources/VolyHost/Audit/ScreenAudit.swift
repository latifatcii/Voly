import Foundation
import VolyCodables
import VolyModels

public enum ScreenAudit {
    /// A semantically identified element can participate in geometry checks
    /// without pretending it is a UIView or that layout flags are available.
    struct Item {
        let node: ViewDescription
        let window: ObjectID
        let semantic: Bool
        let tappable: Bool
        let background: String?
        let scrolling: Bool

        var id: ObjectID? { node.id == 0 ? nil : node.id }
        var key: String? { node.accessibilityIdentifier }
        var rect: CGRect { node.frame.cg }
        var labeled: Bool {
            [node.accessibilityLabel, node.text, node.placeholder].contains {
                guard let label = $0 else { return false }
                return !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }
        var content: Bool { tappable || node.text != nil || node.image != nil }

        func result(_ rule: String, _ message: String, status: String = "warning") -> AuditFinding {
            AuditFinding(rule: rule, viewID: id, identifier: key, message: message, status: status)
        }
    }

    struct Index {
        var items: [Item] = []
        var named: [String: [Item]] = [:]
        var siblings: [[Item]] = []
        var safeAreas: [ObjectID: CGRect] = [:]

        init(_ screen: ScreenDescription) {
            for root in screen.roots {
                if let insets = root.layout?.safeAreaInsets, insets != .zero {
                    let frame = root.frame
                    safeAreas[root.id] = CGRect(x: frame.x + insets.left, y: frame.y + insets.top,
                                                width: frame.width - insets.left - insets.right,
                                                height: frame.height - insets.top - insets.bottom)
                }
                _ = visit(root, window: root.id, background: nil, scrolling: false)
            }
        }

        mutating func add(_ item: Item) {
            items.append(item)
            if let id = item.key, !id.isEmpty { named[id, default: []].append(item) }
        }

        mutating func visit(_ node: ViewDescription, window: ObjectID, background: String?, scrolling: Bool) -> Item? {
            guard !node.isHidden, node.alpha > 0.01 else { return nil }
            let type = node.className
            let isControl = type.hasSuffix("Button") || type.hasSuffix("Switch")
                || type.hasSuffix("CheckBox") || node.state.contains("clickable")
            let fill = node.alpha >= 0.999 ? node.backgroundColor ?? background : nil
            let item = Item(node: node, window: window, semantic: false, tappable: isControl,
                            background: fill, scrolling: scrolling)
            add(item)
            var peers: [Item] = []
            let scrolls = scrolling || node.scroll != nil
            for child in node.children {
                if let childItem = visit(child, window: window, background: fill, scrolling: scrolls),
                   childItem.content, !childItem.rect.isEmpty {
                    peers.append(childItem)
                }
            }
            if peers.count > 1 { siblings.append(peers) }
            for element in node.accessibilityElements ?? [] {
                var child = ViewDescription(id: element.id ?? 0, className: "AccessibilityElement",
                                            frame: element.frame, isHidden: false, alpha: 1, clipsToBounds: false)
                child.accessibilityIdentifier = element.identifier
                child.accessibilityLabel = element.label
                child.state = element.traits
                add(Item(node: child, window: window, semantic: true, tappable: element.traits.contains("button"),
                         background: nil, scrolling: scrolls))
            }
            return item
        }
    }

    public static func run(
        _ screen: ScreenDescription, platform: MCPPlatform, config: AuditConfig = .init(), checksOnly: Bool = false
    ) -> AuditReport {
        let index = Index(screen)
        let unit = platform == .android ? "dp" : "pt"
        var notes: [String] = []
        var findings: [AuditFinding] = []
        var wrongTarget = false
        if screen.isTruncated { notes.append("Tree limited by the agent. Identifiers may be incomplete.") }
        if index.items.isEmpty { notes.append("No visible windows were reported.") }
        if let bundle = config.bundle, screen.bundleIdentifier != bundle {
            wrongTarget = true
            notes.append("Expected app \(bundle).")
        }
        if let name = config.screen, screen.topViewController != name {
            wrongTarget = true
            notes.append("Expected screen \(name).")
        }
        if screen.ancestors != nil { notes.append("A subtree cannot establish screen-wide uniqueness.") }
        var incomplete = !notes.isEmpty
        for check in config.checks ?? [] {
            if incomplete {
                findings.append(unverified(check, notes.joined(separator: " ")))
            } else {
                findings.append(evaluate(check, index: index, screen: screen, platform: platform, unit: unit,
                                         scoped: config.screen != nil))
            }
        }
        if !checksOnly {
            if index.items.contains(where: \.semantic) {
                notes.append("Semantic elements expose geometry and labels. Text fit and layout flags are unavailable.")
            }
            if platform == .iOS, index.safeAreas.isEmpty {
                notes.append("No nonzero window safe-area insets were supplied.")
            }
            let suggestions = warnings(index, platform: platform, config: wrongTarget ? .init() : config)
            findings += suggestions.items
            if suggestions.limited {
                notes.append("Suggestion limit reached. Narrow the scope with explicit checks.")
                incomplete = true
            }
        }
        return AuditReport(screen, platform: platform, findings: findings, notes: notes, incomplete: incomplete)
    }

    public static func makeCheck(
        _ screen: ScreenDescription, viewID: ObjectID, rule: AuditCheck.Rule,
        expected: JSONValue? = nil, other: String? = nil, tolerance: Double? = nil
    ) throws -> AuditConfig {
        let index = Index(screen)
        guard !screen.isTruncated, screen.ancestors == nil, let item = index.items.first(where: { $0.id == viewID }),
              let id = item.key, index.named[id]?.count == 1 else {
            throw AuditError("Select a visible view with a unique accessibility identifier, Android id or test tag on a complete screen.")
        }
        var value = expected
        if value == nil {
            switch rule {
            case .width: value = .double(item.rect.width)
            case .height: value = .double(item.rect.height)
            case .radius: value = item.node.cornerRadius.map(JSONValue.double)
            case .font: value = item.node.font.map(JSONValue.string)
            case .textColor: value = item.node.textColor.map(JSONValue.string)
            case .backgroundColor: value = item.node.backgroundColor.map(JSONValue.string)
            case .minHorizontalInset: value = .double(min(item.rect.minX, screen.screenSize.width - item.rect.maxX))
            case .horizontalGap, .verticalGap:
                if let other, let second = index.named[other]?.first {
                    value = .double(gap(item.rect, second.rect, horizontal: rule == .horizontalGap))
                }
            default: break
            }
        }
        if let other, index.named[other]?.count != 1 || index.named[other]?.first?.window != item.window {
            throw AuditError("The other identifier must match exactly one element in the same window.")
        }
        let check = AuditCheck(id: id, rule: rule, expected: value, other: other, tolerance: tolerance)
        try check.validate()
        return AuditConfig(bundle: screen.bundleIdentifier, screen: screen.topViewController, checks: [check])
    }

    private static func unverified(_ check: AuditCheck, _ message: String) -> AuditFinding {
        AuditFinding(rule: check.rule.rawValue, viewID: nil, identifier: check.id, message: message, status: "unverified",
                     expected: check.expected ?? true, tolerance: check.tolerance, other: check.other)
    }

    private static func gap(_ a: CGRect, _ b: CGRect, horizontal: Bool) -> Double {
        horizontal ? max(a.minX - b.maxX, b.minX - a.maxX) : max(a.minY - b.maxY, b.minY - a.maxY)
    }

    private static func evaluate(
        _ check: AuditCheck, index: Index, screen: ScreenDescription, platform: MCPPlatform, unit: String, scoped: Bool
    ) -> AuditFinding {
        do { try check.validate() } catch { return unverified(check, error.localizedDescription) }
        let rule = check.rule.rawValue
        guard let matches = index.named[check.id], let item = matches.first else {
            if check.rule == .exists, scoped {
                return AuditFinding(rule: rule, viewID: nil, identifier: check.id,
                                    message: "No visible match on the current screen.", status: "violation",
                                    expected: true, observed: false)
            }
            return unverified(check, "No visible match. Check the screen and identifier.")
        }
        guard matches.count == 1 else { return unverified(check, "\(matches.count) matches. Use a unique identifier.") }

        func verdict(_ ok: Bool, _ message: String, observed: JSONValue? = nil, numeric: Bool = false) -> AuditFinding {
            AuditFinding(rule: rule, viewID: item.id, identifier: check.id, message: message,
                         status: ok ? "passed" : "violation", expected: check.expected ?? true,
                         observed: observed ?? .bool(ok), unit: numeric ? unit : nil,
                         tolerance: numeric ? (check.tolerance ?? 0.5) : nil, other: check.other)
        }
        func unsupported(_ reason: String) -> AuditFinding { item.result(rule, reason, status: "unsupported") }
        func compare(_ value: Double, minimum: Bool = false) -> AuditFinding {
            guard let expected = check.expected?.doubleValue, value.isFinite else { return unsupported("No measurement.") }
            let tolerance = check.tolerance ?? 0.5
            let ok = minimum ? value + tolerance >= expected : abs(value - expected) <= tolerance
            let n = ScreenDescriptionFormatter.number
            let comparison = minimum ? "≥ \(n(expected))" : "\(n(expected))"
            return verdict(ok, "Expected \(comparison) ±\(n(tolerance)) \(unit), measured \(n(value)) \(unit).",
                           observed: .double(value), numeric: true)
        }
        let node = item.node
        switch check.rule {
        case .exists: return verdict(true, "One visible match.")
        case .noTruncation:
            guard !item.semantic, node.text != nil, !node.state.contains("secure"),
                  !item.rect.isEmpty, node.font != nil,
                  platform == .android || node.className.hasSuffix("Label") || node.className.hasSuffix("Button") else {
                return unsupported("Text fit is unavailable for this element.")
            }
            let clipped = node.flags.contains(.truncated)
            return verdict(!clipped, clipped ? "Text still truncates." : "No truncation reported.")
        case .unambiguous:
            guard platform == .iOS, !item.semantic else { return unsupported("Auto Layout is unavailable.") }
            let ambiguous = node.flags.contains(.ambiguousLayout)
            return verdict(!ambiguous, ambiguous ? "Layout remains ambiguous." : "No layout ambiguity reported.")
        case .nonZero: return verdict(!item.rect.isEmpty, "Size \(size(item.rect)) \(unit).")
        case .onScreen:
            let bounds = CGRect(origin: .zero, size: screen.screenSize.cg)
            let visible = !bounds.intersection(item.rect).isEmpty && !node.flags.contains(.offscreen)
            return verdict(visible, visible ? "Frame intersects the screen." : "No visible area on screen.")
        case .labeled:
            guard !node.state.contains("secure") else { return unsupported("Secure field content is redacted.") }
            return verdict(item.labeled, item.labeled ? "Label or visible text found." : "No label or visible text.")
        case .width: return compare(item.rect.width)
        case .height: return compare(item.rect.height)
        case .minHorizontalInset:
            return compare(min(item.rect.minX, screen.screenSize.width - item.rect.maxX), minimum: true)
        case .verticalGap, .horizontalGap:
            guard let other = check.other, let peers = index.named[other], peers.count == 1,
                  let peer = peers.first, peer.window == item.window else {
                return unverified(check, "The other identifier must match once in the same window.")
            }
            return compare(gap(item.rect, peer.rect, horizontal: check.rule == .horizontalGap))
        case .radius:
            guard let radius = node.cornerRadius else { return unsupported("No radius reported.") }
            return compare(radius)
        case .font:
            guard let font = node.font, let expected = check.expected?.stringValue else { return unsupported("No font reported.") }
            return verdict(font == expected, "Expected \(expected), observed \(font).", observed: .string(font))
        case .textColor, .backgroundColor:
            guard let raw = check.rule == .textColor ? node.textColor : node.backgroundColor,
                  let observed = MCPToolbox.color(hex: raw), let expected = check.expected?.stringValue else {
                return unsupported("No solid color reported.")
            }
            return verdict(observed == MCPToolbox.color(hex: expected), "Expected \(expected), observed \(raw).",
                           observed: .string(raw))
        }
    }

    static func size(_ frame: CGRect) -> String {
        "\(ScreenDescriptionFormatter.number(frame.width))×\(ScreenDescriptionFormatter.number(frame.height))"
    }
}
