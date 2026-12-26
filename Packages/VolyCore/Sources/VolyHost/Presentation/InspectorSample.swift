import Foundation
import VolyCodables
import VolyModels

/// An isolated Storefront fixture for the first run. Use the real audit,
/// selector builder and verifier, with no discovery, agent or file access.
public struct InspectorSample: Sendable {
    public enum Item: ObjectID, CaseIterable, Sendable {
        case title = 12
        case button = 14

        public var identifier: String {
            switch self {
            case .title: return "product_title"
            case .button: return "add_to_cart"
            }
        }

        public var checkName: String {
            switch self {
            case .title: return "Text fits"
            case .button: return "Height is 44 pt"
            }
        }
    }

    public static let title = "Trail Runner 2 · Forest Edition"
    public private(set) var fixes: Set<Item> = []
    public private(set) var checks: [AuditCheck] = []

    public init() {}

    public mutating func toggleFix(_ item: Item) {
        if !fixes.insert(item).inserted { fixes.remove(item) }
    }

    public mutating func toggleCheck(_ item: Item) throws {
        if let index = checks.firstIndex(where: { $0.id == item.identifier }) {
            checks.remove(at: index)
            return
        }
        let config = try ScreenAudit.makeCheck(
            screen, viewID: item.rawValue,
            rule: item == .title ? .noTruncation : .height,
            expected: item == .button ? .int(44) : nil
        )
        if let latest = config.checks?.first { checks.append(latest) }
    }

    public func scan() -> AuditReport {
        ScreenAudit.run(screen, platform: .iOS)
    }

    public func verify() -> AuditReport {
        let sample = screen
        let config = AuditConfig(bundle: sample.bundleIdentifier, screen: sample.topViewController, checks: checks)
        return ScreenAudit.run(sample, platform: .iOS, config: config, checksOnly: true)
    }

    public var screen: ScreenDescription {
        let wrapped = fixes.contains(.title)
        let buttonHeight: Double = fixes.contains(.button) ? 44 : 36
        func node(_ id: ObjectID, _ name: String, _ rect: CGRect) -> ViewDescription {
            ViewDescription(id: id, className: name, frame: CGRectCodable(rect), isHidden: false,
                            alpha: 1, clipsToBounds: false)
        }
        var title = node(Item.title.rawValue, "UILabel", CGRect(x: 104, y: 138, width: 173, height: wrapped ? 42 : 21))
        title.accessibilityIdentifier = Item.title.identifier
        title.text = Self.title
        title.font = "System Semibold 17"
        title.numberOfLines = wrapped ? 2 : 1
        if !wrapped { title.flags = [.truncated] }

        var price = node(13, "UILabel", CGRect(x: 104, y: 186, width: 120, height: 16))
        price.text = "$129"
        price.font = "System Regular 14"
        var button = node(Item.button.rawValue, "UIButton",
                          CGRect(x: 305, y: 168 - buttonHeight / 2, width: 60, height: buttonHeight))
        button.accessibilityIdentifier = Item.button.identifier
        button.text = "Add"
        button.font = "System Semibold 14"
        var card = node(10, "ProductCardView", CGRect(x: 16, y: 120, width: 361, height: 96))
        card.accessibilityIdentifier = "product_card"
        card.children = [title, price, button]
        var window = node(1, "UIWindow", CGRect(x: 0, y: 0, width: 393, height: 852))
        window.children = [card]
        return ScreenDescription(appName: "Storefront", bundleIdentifier: "com.example.Storefront",
            screenSize: CGSizeCodable(width: 393, height: 852), scale: 3, orientation: .portrait,
            appearance: "light", contentSizeCategory: "L", topViewController: "ProductViewController",
            roots: [window], viewCount: 5, isTruncated: false)
    }
}
