import Foundation
import VolyModels

/// Reviewable, one-literal change. Neither a caller nor an MCP client supplies a path,
/// search pattern or replacement. The local inspector must confirm the exact diff.
public struct LiveSourcePatch: Sendable {
    public let url: URL
    public let line: Int
    public let oldLine: String
    public let newLine: String
    private let original: Data
    private let replacement: Data

    public var preview: String {
        "\(url.path):\(line)\n− \(oldLine.trimmingCharacters(in: .whitespaces))\n+ \(newLine.trimmingCharacters(in: .whitespaces))"
    }

    /// Refuse stale previews, symlink swaps and non-regular files.
    public func apply() throws {
        guard Self.readableFile(url), try Data(contentsOf: url) == original else {
            throw InspectorError.unavailable("This file changed after the preview. Prepare the change again.")
        }
        try replacement.write(to: url, options: .atomic)
    }

    private static func readableFile(_ url: URL) -> Bool {
        guard url.standardizedFileURL.path == url.resolvingSymlinksInPath().path,
              ["swift", "kt", "java", "xml", "m", "mm"].contains(url.pathExtension),
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= 2_000_000
        else { return false }
        return true
    }

    private static func load(_ path: String) -> (URL, String)? {
        guard path.hasPrefix("/"), !path.contains(where: \.isNewline) else { return nil }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        guard readableFile(url), let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else { return nil }
        return (url, text)
    }

    private static func literal(_ value: PropValue, dimension: Bool) -> String? {
        switch value {
        case .int(let n): return String(n)
        case .double(let n) where n.isFinite:
            return Int64(exactly: n).map(String.init) ?? String(n)
        case .bool(let flag): return String(flag)
        case .string(let value) where dimension: return LiveEditHistory.dimension(value)
        default: return nil
        }
    }

    private static func identifierPattern(_ identifier: String) -> String? {
        guard !identifier.isEmpty, identifier.utf8.count <= 200, !identifier.contains(where: \.isNewline) else { return nil }
        let escaped = NSRegularExpression.escapedPattern(for: identifier)
        return #"(?:\baccessibilityIdentifier\s*(?:=|\()\s*"|\btestTag\s*\(\s*"|\bandroid:id\s*=\s*"@\+?id/)"#
            + escaped + #"""#
    }

    private static func find(_ pattern: String, in source: String) -> [NSTextCheckingResult] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .anchorsMatchLines) else { return [] }
        return regex.matches(in: source, range: NSRange(source.startIndex..., in: source))
    }

    private static func lineNumber(_ offset: Int, in source: NSString) -> Int {
        source.substring(to: offset).reduce(1) { $1.isNewline ? $0 + 1 : $0 }
    }

    /// Resolve a literal identifier before deciding whether file names are
    /// ambiguous. A controller and the view it configures can live separately.
    public static func refine(_ lookup: SourceLookup, identifier: String?) -> SourceLookup {
        guard let identifier, let pattern = identifierPattern(identifier) else { return lookup }
        return refine(lookup, identifier: identifier, pattern: pattern, extensions: ["swift", "xml", "kt", "java"])
    }

    private static func refine(_ lookup: SourceLookup, identifier: String, pattern: String,
                               extensions: Set<String>) -> SourceLookup {
        var hits = [SourceLocation]()
        var seen: Set<String> = []
        func inspect(_ location: SourceLocation) {
            guard seen.insert(location.path).inserted, let (_, text) = load(location.path),
                  text.contains(identifier) else { return }
            for hit in find(pattern, in: text).prefix(10) {
                let line = lineNumber(hit.range.location, in: text as NSString)
                if hits.last?.path == location.path, hits.last?.line == line { continue }
                hits.append(SourceLocation(
                    className: location.className, moduleName: location.moduleName, role: location.role, path: location.path,
                    line: line, lineOrigin: .identifier, method: location.method
                ))
            }
        }
        lookup.locations.forEach(inspect)
        if hits.isEmpty, !lookup.locations.isEmpty {
            guard let files = VolySourceNavigator.moduleFiles(near: lookup.locations, extensions: extensions) else {
                return SourceLookup(locations: lookup.locations,
                                    note: "The project search was too broad. Check the exact identifier in the IDE.")
            }
            for path in files {
                guard !Task.isCancelled else { return lookup }
                inspect(SourceLocation(className: (path as NSString).lastPathComponent, moduleName: nil, role: nil,
                                       path: path, line: nil, lineOrigin: .fileOnly, method: .project))
            }
        }
        guard !hits.isEmpty else { return lookup }
        return SourceLookup(locations: hits, note: hits.count == 1
            ? "Matched the identifier \(identifier)." : "Several lines use the identifier \(identifier).")
    }

    struct Review {
        let lookup: SourceLookup
        let choices: [LiveSourcePatch]
        let guidance: String?
        var unique: LiveSourcePatch? { choices.count == 1 ? choices.first : nil }
    }

    static func review(_ edit: LiveEdit, in source: SourceLookup) -> Review {
        var lookup = source
        func manual(_ message: String) -> Review {
            Review(lookup: lookup, choices: [], guidance: message)
        }
        guard !source.locations.isEmpty else {
            return manual("No local source file was found. Check out the matching project on this Mac, enable Spotlight indexing for it and rebuild with debug symbols.")
        }
        if case .constant(_, let label?) = edit.target, !["layout_width", "layout_height"].contains(label) {
            guard let pattern = constraintPattern(label) else { return manual("Check the constraint identifier in the IDE.") }
            lookup = refine(source, identifier: label, pattern: pattern, extensions: ["swift"])
        } else {
            lookup = refine(source, identifier: edit.identifier)
        }
        let isDimension: Bool
        switch edit.target {
        case .priority:
            return manual("Constraint priorities require manual editing in the IDE.")
        case .constant(_, nil):
            return manual("This constraint has no identifier. Check its constant in the owning view or controller.")
        case .property(.custom, let name):
            isDimension = ["layout_width", "layout_height"].contains(name)
        default:
            isDimension = false
        }
        guard let original = literal(edit.oldValue, dimension: isDimension),
              let replacement = literal(edit.newValue, dimension: isDimension) else {
            return manual("Only numeric and boolean literals and Android dp dimensions can be proposed. Edit this value in the IDE.")
        }
        guard lookup.locations.contains(where: { $0.lineOrigin == .identifier }) else {
            if case .property = edit.target, edit.identifier?.isEmpty != false {
                return manual("This view has no stable identifier. Locate it in its owner or assign an accessibility identifier or Android resource ID.")
            }
            return manual("No matching literal identifier was found. Check the view or constraint identifier and the local checkout.")
        }
        let choices = patches(edit, in: lookup, isDimension: isDimension, original: original, replacement: replacement)
        guard !choices.isEmpty else {
            return manual("Check that the identifier occurs once per file and that the previous value is an explicit literal. Computed values and repeated assignments require manual review.")
        }
        return Review(lookup: lookup, choices: choices, guidance: choices.count > 1
            ? "Choose the matching file in Voly, then review the exact change." : nil)
    }

    private static func constraintPattern(_ label: String) -> String? {
        guard !label.isEmpty, label.utf8.count <= 200, !label.contains(where: \.isNewline) else { return nil }
        return #"\.with\(\s*identifier:\s*""# + NSRegularExpression.escapedPattern(for: label) + #""\s*\)"#
    }

    /// A programmatic caller only gets a single unambiguous literal. Multiple
    /// independently valid files require a local choice before the diff review.
    public static func prepare(_ edit: LiveEdit, in lookup: SourceLookup) -> LiveSourcePatch? {
        review(edit, in: lookup).unique
    }

    private static func patches(_ edit: LiveEdit, in lookup: SourceLookup, isDimension: Bool,
                                original: String, replacement: String) -> [LiveSourcePatch] {
        var candidates = [LiveSourcePatch]()
        var seen: Set<String> = []
        let value = NSRegularExpression.escapedPattern(for: original)
        for location in lookup.locations where seen.insert(location.path).inserted {
            guard let (url, text) = load(location.path) else { continue }
            let matches: [NSTextCheckingResult]
            // Match 1, 1.0 and 1.00 for a Swift Double, without rounding or
            // matching the prefix of a different number.
            var swiftValue = value
            if case .double = edit.oldValue, !original.contains("e") {
                swiftValue += original.contains(".") ? "0*" : #"(?:\.0+)?"#
            }
            switch edit.target {
            case .constant(_, let label?) where url.pathExtension == "swift":
                guard let suffix = constraintPattern(label) else { continue }
                let anchors = find(suffix, in: text)
                guard !anchors.isEmpty else { continue }
                guard anchors.count == 1 else { return [] }
                let pattern = #"^[ \t]*[\w.]+Anchor\.constraint\([^\n)]*?(?:Constant|constant):[ \t]*("#
                    + swiftValue + #")[ \t]*\)"# + suffix + #",?[ \t]*$"#
                matches = find(pattern, in: text)
            case let .property(scope, property) where url.pathExtension == "swift" && !isDimension:
                guard let id = edit.identifier, let identifier = identifierPattern(id),
                      property.range(of: #"^[a-zA-Z_][a-zA-Z0-9_]*$"#, options: .regularExpression) != nil else { continue }
                let anchors = find(#"^[ \t]*((?:self\.)?\w+)\."# + identifier + #"[ \t]*$"#, in: text)
                guard !anchors.isEmpty else { continue }
                guard anchors.count == 1 else { return [] }
                let variable = (text as NSString).substring(with: anchors[0].range(at: 1))
                let prefix = variable + (scope == .layer ? ".layer." : ".") + property
                let assignment = #"^[ \t]*"# + NSRegularExpression.escapedPattern(for: prefix) + #"[ \t]*=(?!=)"#
                guard find(assignment, in: text).count <= 1 else { return [] }
                let pattern = assignment + #"[ \t]*("# + swiftValue + #")[ \t]*$"#
                matches = find(pattern, in: text)
            case .constant(_, let dimension?) where url.pathExtension == "xml" && ["layout_width", "layout_height"].contains(dimension),
                 .property(.custom, let dimension) where url.pathExtension == "xml" && isDimension:
                guard let id = edit.identifier, let identifier = identifierPattern(id) else { continue }
                let tags = find(#"<[\w.]+\b[^<>]*"# + identifier + #"[^<>]*>"#, in: text)
                guard !tags.isEmpty else { continue }
                guard tags.count == 1, replacement != "0", !replacement.hasPrefix("-") else { return [] }
                let attr = #"\bandroid:"# + dimension + #"\s*=\s*"("# + value + #")dp""#
                matches = find(attr, in: text).filter { NSLocationInRange($0.range.location, tags[0].range) }
            default: continue
            }
            guard !matches.isEmpty else { continue }
            guard matches.count == 1, candidates.count < 8 else { return [] }
            let match = matches[0].range(at: 1)
            let ns = text as NSString
            let change = ns.replacingCharacters(in: match, with: replacement)
            // Inline XML sometimes includes input values. Only show the changed attribute.
            let line = url.pathExtension == "xml" ? matches[0].range : ns.lineRange(for: match)
            let old = ns.substring(with: line).trimmingCharacters(in: .newlines)
            guard old.utf8.count <= 400 else { return [] }
            let new = (change as NSString).substring(with: NSRange(
                location: line.location, length: line.length - match.length + replacement.utf16.count
            )).trimmingCharacters(in: .newlines)
            candidates.append(LiveSourcePatch(
                url: url, line: lineNumber(match.location, in: ns), oldLine: old, newLine: new,
                original: Data(text.utf8), replacement: Data(change.utf8)
            ))
        }
        return candidates
    }
}
