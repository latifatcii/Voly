import Foundation

/// A release's version: `1.4`, `1.4.0` and the tag `v1.4.0` are all the
/// same one. Only plain numeric versions are read; anything with a suffix
/// (`1.5.0-beta`) is not a version Voly offers to install.
public struct AppVersion: Hashable, Comparable, Sendable, CustomStringConvertible {
    /// Without trailing zeros, so `1.4` and `1.4.0` are equal.
    public let components: [Int]

    public init?(_ text: String) {
        var text = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        if text.first == "v" || text.first == "V" { text = text.dropFirst() }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 9, part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let number = Int(part)
            else { return nil }
            numbers.append(number)
        }
        while numbers.count > 1, numbers.last == 0 { numbers.removeLast() }
        components = numbers
    }

    public static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        for index in 0..<max(lhs.components.count, rhs.components.count) {
            let left = index < lhs.components.count ? lhs.components[index] : 0
            let right = index < rhs.components.count ? rhs.components[index] : 0
            if left != right { return left < right }
        }
        return false
    }

    /// The way releases are named: at least major.minor.patch.
    public var description: String {
        (components + Array(repeating: 0, count: max(0, 3 - components.count)))
            .map(String.init).joined(separator: ".")
    }
}
