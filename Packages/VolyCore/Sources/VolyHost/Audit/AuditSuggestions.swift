import Foundation
import VolyCodables
import VolyModels

extension ScreenAudit {
    /// Review hints are deliberately separate from the user's assertions.
    /// Geometry alone cannot establish z order, custom hit regions or intent.
    static func warnings(
        _ index: Index, platform: MCPPlatform, config: AuditConfig
    ) -> (items: [AuditFinding], limited: Bool) {
        let unit = platform == .android ? "dp" : "pt"
        let n = ScreenDescriptionFormatter.number
        let minimum = platform == .android ? 48.0 : 44.0
        let colors = Set((config.tokens?.colors ?? []).compactMap { MCPToolbox.color(hex: $0) })
        let fonts = Set(config.tokens?.fonts ?? [])
        let radii = config.tokens?.radii ?? []
        let spacings = config.tokens?.spacing ?? []
        var results: [AuditFinding] = []
        let limit = 500

        func warn(_ item: Item, _ rule: String, _ message: String) {
            guard results.count < limit else { return }
            if let id = item.key, config.ignore?[id]?.contains(rule) == true { return }
            results.append(item.result(rule, message))
        }

        for item in index.items {
            if results.count >= limit { return (results, true) }
            let view = item.node
            let rect = item.rect
            for flag in view.flags {
                switch flag {
                case .truncated:
                    var hint = "Text truncated in \(size(rect)) \(unit)."
                    if let lines = view.numberOfLines, lines > 0 { hint += " Line limit \(lines)." }
                    if view.numberOfLines == 1, let width = view.layout?.intrinsicWidth, width > rect.width {
                        hint += " Intrinsic width \(n(width)) \(unit)."
                    }
                    warn(item, flag.rawValue, hint + " Check width and line limit.")
                case .ambiguousLayout:
                    warn(item, flag.rawValue, "Auto Layout cannot determine a unique frame. Inspect the constraints on both axes.")
                case .zeroSize:
                    warn(item, flag.rawValue, "Visible view measures \(size(rect)) \(unit). Check its size constraints.")
                case .offscreen:
                    warn(item, flag.rawValue, "Outside the window at (\(n(rect.minX)), \(n(rect.minY))) \(unit). Check offsets.")
                }
            }
            guard !rect.isEmpty, !view.flags.contains(.offscreen) else { continue }
            if item.tappable {
                if !item.labeled {
                    warn(item, "missingLabel", "No accessibility label or visible text. Check what the screen reader announces.")
                }
                if !view.state.contains("disabled"), rect.width < minimum || rect.height < minimum {
                    warn(item, "smallTarget", "Control measures \(size(rect)) \(unit). Check for a \(n(minimum))×\(n(minimum)) \(unit) hit region.")
                }
            }
            if item.content, !item.scrolling, let safe = index.safeAreas[item.window],
               !safe.insetBy(dx: -0.5, dy: -0.5).contains(rect), !view.className.hasPrefix("_") {
                warn(item, "safeArea", "Content extends outside the window’s safe area. Check for occlusion.")
            }
            if view.text != nil, let text = view.textColor, let fill = item.background,
               let ratio = contrast(text, fill), ratio < 4.5 {
                warn(item, "contrast", "Estimated solid-color contrast \(n(ratio)):1. Review text size and actual background.")
            }

            // Avoid flagging styling on unnamed system wrappers.
            guard item.key != nil, !item.semantic else { continue }
            if !colors.isEmpty {
                for (role, raw) in [("Text", view.textColor), ("Background", view.backgroundColor)] {
                    if let raw, let color = MCPToolbox.color(hex: raw), color.alpha > 0, !colors.contains(color) {
                        warn(item, "palette", "\(role) color \(raw) is outside the configured palette.")
                    }
                }
            }
            if !fonts.isEmpty, let font = view.font, !fonts.contains(font) {
                warn(item, "font", "Font \(font) is outside the configured type scale.")
            }
            if !radii.isEmpty, let radius = view.cornerRadius, !radii.contains(where: { abs(radius - $0) <= 0.5 }) {
                warn(item, "radius", "Radius \(n(radius)) \(unit) is outside the configured radii.")
            }
        }

        // Only compare direct siblings with visible content. Limit pair work
        // even for a pathological flat list of thousands of views.
        var remaining = 20_000
        for siblings in index.siblings {
            for a in siblings {
                var nextX: Double?
                var nextY: Double?
                for b in siblings where a.id != b.id {
                    remaining -= 1
                    if remaining < 0 || results.count >= limit { return (results, true) }
                    let x = min(a.rect.maxX, b.rect.maxX) - max(a.rect.minX, b.rect.minX)
                    let y = min(a.rect.maxY, b.rect.maxY) - max(a.rect.minY, b.rect.minY)
                    if x > 1, y > 1, let first = a.id, let second = b.id, first < second {
                        let target = b.key ?? "#\(second)"
                        warn(a, "overlap", "Overlaps sibling \(target) by \(n(x))×\(n(y)) \(unit). Confirm whether this is intentional.")
                    }
                    if !spacings.isEmpty, a.key != nil, b.key != nil {
                        if y > 1, b.rect.minX >= a.rect.maxX { nextX = min(nextX ?? .infinity, -x) }
                        if x > 1, b.rect.minY >= a.rect.maxY { nextY = min(nextY ?? .infinity, -y) }
                    }
                }
                for (axis, gap) in [("Horizontal", nextX), ("Vertical", nextY)] {
                    if let gap, !spacings.contains(where: { abs(gap - $0) <= 0.5 }) {
                        warn(a, "spacing", "\(axis) gap \(n(gap)) \(unit) is outside the configured spacing scale.")
                    }
                }
            }
        }
        return (results, false)
    }

    private static func contrast(_ text: String, _ background: String) -> Double? {
        guard let fg = MCPToolbox.color(hex: text), let bg = MCPToolbox.color(hex: background), bg.alpha == 1 else {
            return nil
        }
        func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        func luminance(_ r: Double, _ g: Double, _ b: Double) -> Double {
            0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
        }
        func composite(_ f: Double, _ b: Double) -> Double { f * fg.alpha + b * (1 - fg.alpha) }
        let a = luminance(composite(fg.red, bg.red), composite(fg.green, bg.green), composite(fg.blue, bg.blue))
        let b = luminance(bg.red, bg.green, bg.blue)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }
}
