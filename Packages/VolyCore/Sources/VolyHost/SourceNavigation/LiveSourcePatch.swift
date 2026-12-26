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

    /// Restrict matching to files Voly's usual source resolver already found.
    public static func refine(_ lookup: SourceLookup, identifier: String?) -> SourceLookup {
        guard let identifier, let pattern = identifierPattern(identifier) else { return lookup }
        var hits = [SourceLocation]()
        var seen: Set<String> = []
        for location in lookup.locations where seen.insert(location.path).inserted {
            guard let (_, text) = load(location.path) else { continue }
            for hit in find(pattern, in: text).prefix(10) {
                let line = lineNumber(hit.range.location, in: text as NSString)
                if hits.last?.path == location.path, hits.last?.line == line { continue }
                hits.append(SourceLocation(
                    className: location.className, moduleName: location.moduleName, role: location.role, path: location.path,
                    line: line, lineOrigin: .identifier, method: location.method
                ))
            }
        }
        guard !hits.isEmpty else { return lookup }
        return SourceLookup(locations: hits, note: hits.count == 1
            ? "Matched the identifier \(identifier)." : "Several lines use the identifier \(identifier).")
    }

    /// Only replace an exact, unambiguous numeric or boolean literal. Anything more
    /// complex gets a source location and instructions to review it in the IDE.
    public static func prepare(_ edit: LiveEdit, in lookup: SourceLookup) -> LiveSourcePatch? {
        let isDimension: Bool
        if case let .property(.custom, name) = edit.target {
            isDimension = ["layout_width", "layout_height"].contains(name)
        } else {
            isDimension = false
        }
        guard let original = literal(edit.oldValue, dimension: isDimension),
              let replacement = literal(edit.newValue, dimension: isDimension),
              !lookup.isAmbiguous, !lookup.locations.isEmpty else { return nil }
        var candidates = [LiveSourcePatch]()
        var seen: Set<String> = []
        var foundAnchor = false
        for location in lookup.locations where seen.insert(location.path).inserted {
            guard let (url, text) = load(location.path) else { continue }
            let value = NSRegularExpression.escapedPattern(for: original)
            let matches: [NSTextCheckingResult]
            switch edit.target {
            case .constant(_, let label?) where url.pathExtension == "swift":
                guard !label.isEmpty, label.utf8.count <= 200, !label.contains(where: \.isNewline) else { continue }
                let id = NSRegularExpression.escapedPattern(for: label)
                let suffix = #"\.with\(\s*identifier:\s*""# + id + #""\s*\)"#
                let anchors = find(suffix, in: text)
                guard !anchors.isEmpty else { continue }
                guard !foundAnchor, anchors.count == 1 else { return nil }
                foundAnchor = true
                let pattern = #"^[ \t]*[\w.]+Anchor\.constraint\([^\n)]*?(?:Constant|constant):[ \t]*("#
                    + value + #")[ \t]*\)"# + suffix + #",?[ \t]*$"#
                matches = find(pattern, in: text)
            case let .property(scope, property) where url.pathExtension == "swift" && !isDimension:
                guard let id = edit.identifier, let identifier = identifierPattern(id),
                      property.range(of: #"^[a-zA-Z_][a-zA-Z0-9_]*$"#, options: .regularExpression) != nil else { continue }
                let anchors = find(#"^[ \t]*(\w+)\."# + identifier + #"[ \t]*$"#, in: text)
                guard !anchors.isEmpty else { continue }
                guard !foundAnchor, anchors.count == 1 else { return nil }
                foundAnchor = true
                let variable = (text as NSString).substring(with: anchors[0].range(at: 1))
                let prefix = variable + (scope == .layer ? ".layer." : ".") + property
                let pattern = #"^[ \t]*"# + NSRegularExpression.escapedPattern(for: prefix)
                    + #"[ \t]*=[ \t]*("# + value + #")[ \t]*$"#
                matches = find(pattern, in: text)
            case .constant(_, let dimension?) where url.pathExtension == "xml" && ["layout_width", "layout_height"].contains(dimension),
                 .property(.custom, let dimension) where url.pathExtension == "xml" && isDimension:
                guard let id = edit.identifier, let identifier = identifierPattern(id) else { continue }
                let tags = find(#"<[\w.]+\b[^<>]*"# + identifier + #"[^<>]*>"#, in: text)
                guard !tags.isEmpty else { continue }
                guard !foundAnchor, tags.count == 1, replacement != "0", !replacement.hasPrefix("-") else { return nil }
                foundAnchor = true
                let attr = #"\bandroid:"# + dimension + #"\s*=\s*"("# + value + #")dp""#
                matches = find(attr, in: text).filter { NSLocationInRange($0.range.location, tags[0].range) }
            default: continue
            }
            guard !matches.isEmpty else { continue }
            guard matches.count == 1 else { return nil }
            let match = matches[0].range(at: 1)
            let ns = text as NSString
            let change = ns.replacingCharacters(in: match, with: replacement)
            // Inline XML sometimes includes input values. Only show the changed attribute.
            let line = url.pathExtension == "xml" ? matches[0].range : ns.lineRange(for: match)
            let old = ns.substring(with: line).trimmingCharacters(in: .newlines)
            guard old.utf8.count <= 400 else { return nil }
            let new = (change as NSString).substring(with: NSRange(
                location: line.location, length: line.length - match.length + replacement.utf16.count
            )).trimmingCharacters(in: .newlines)
            candidates.append(LiveSourcePatch(
                url: url, line: lineNumber(match.location, in: ns), oldLine: old, newLine: new,
                original: Data(text.utf8), replacement: Data(change.utf8)
            ))
        }
        return candidates.count == 1 ? candidates[0] : nil
    }
}
