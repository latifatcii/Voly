import Foundation

/// A release's notes as shown to someone about to update from inside the
/// app. Releases carry a section on installing by hand (download the disk
/// image, drag it to Applications, get past Gatekeeper), which is exactly
/// what updating in place spares them.
public enum ReleaseNotes {
    public static func forUpdatingInPlace(_ markdown: String) -> String {
        var kept: [Substring] = []
        /// The heading level of the section being left out, while in one.
        var skipping: Int?
        for line in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
            if let (level, title) = heading(line) {
                if let skipped = skipping, level <= skipped { skipping = nil }
                if skipping == nil, title.lowercased().hasPrefix("install") { skipping = level }
            }
            if skipping == nil { kept.append(line) }
        }
        return kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `## Title` → (2, "Title").
    static func heading(_ line: Substring) -> (level: Int, title: String)? {
        let level = line.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(level), line.dropFirst(level).first == " " else { return nil }
        return (level, line.dropFirst(level).trimmingCharacters(in: .whitespaces))
    }
}
