import Foundation
import VolyModels

/// A check never stores a process-scoped ObjectID. The id and optional other id
/// are exact accessibility identifiers, resource names or Compose test tags.
public struct AuditCheck: Codable, Sendable, Equatable {
    public enum Rule: String, Codable, CaseIterable, Sendable {
        case exists, noTruncation, unambiguous, nonZero, onScreen, labeled
        case width, height, minHorizontalInset, horizontalGap, verticalGap
        case textColor, backgroundColor, font, radius
    }

    public let id: String
    public let rule: Rule
    public let expected: JSONValue?
    public let other: String?
    public let tolerance: Double?

    public init(id: String, rule: Rule, expected: JSONValue? = nil, other: String? = nil, tolerance: Double? = nil) {
        self.id = id
        self.rule = rule
        self.expected = expected
        self.other = other
        self.tolerance = tolerance
    }

    func validate() throws {
        guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AuditError("Each check needs an id.") }
        let gap = rule == .horizontalGap || rule == .verticalGap
        if gap {
            guard let other, !other.isEmpty, other != id else { throw AuditError("Gap checks need another identifier in other.") }
        } else if other != nil {
            throw AuditError("Only gap checks take another identifier.")
        }
        switch rule {
        case .width, .height, .horizontalGap, .verticalGap, .minHorizontalInset, .radius:
            guard let n = expected?.doubleValue, n.isFinite, n >= 0,
                  (tolerance ?? 0).isFinite, (tolerance ?? 0) >= 0 else {
                throw AuditError("\(rule.rawValue) needs a non-negative number in expected and optional non-negative tolerance.")
            }
            return
        case .textColor, .backgroundColor:
            guard let color = expected?.stringValue, MCPToolbox.color(hex: color) != nil else {
                throw AuditError("\(rule.rawValue) needs a hex color in expected.")
            }
        case .font:
            guard let font = expected?.stringValue, !font.isEmpty else { throw AuditError("font needs a string in expected.") }
        default:
            if expected != nil { throw AuditError("\(rule.rawValue) takes no expected value.") }
        }
        if tolerance != nil { throw AuditError("Only numeric checks take a tolerance.") }
    }
}

public struct AuditError: Error, LocalizedError, Sendable {
    public let errorDescription: String?
    public init(_ message: String) { errorDescription = message }
}

public struct AuditConfig: Codable, Sendable {
    public struct Tokens: Codable, Sendable {
        public var colors: [String]?
        public var fonts: [String]?
        public var radii: [Double]?
        public var spacing: [Double]?

        public init(colors: [String]? = nil, fonts: [String]? = nil, radii: [Double]? = nil, spacing: [Double]? = nil) {
            self.colors = colors
            self.fonts = fonts
            self.radii = radii
            self.spacing = spacing
        }
    }

    public var bundle: String?
    public var screen: String?
    public var checks: [AuditCheck]?
    public var tokens: Tokens?
    /// Suppresses individual automatic suggestions for a named view.
    /// Explicit assertions always run, even on ignored views.
    public var ignore: [String: [String]]?

    public init(bundle: String? = nil, screen: String? = nil, checks: [AuditCheck]? = nil) {
        self.bundle = bundle
        self.screen = screen
        self.checks = checks
    }

    /// Reject misspelled rules instead of quietly turning a CI run green.
    public static func read(_ data: Data) throws -> AuditConfig {
        guard data.count <= 262144 else { throw AuditError("Checks must fit in 256 KB.") }
        func validateKeys(_ value: JSONValue, _ valid: Set<String>) throws {
            guard let object = value.objectValue else { throw AuditError("Expected a JSON object.") }
            let extras = Set(object.keys).subtracting(valid)
            if !extras.isEmpty { throw AuditError("Unknown audit fields: " + extras.sorted().joined(separator: ", ")) }
        }
        let json = try JSONValue.parse(data)
        try validateKeys(json, ["bundle", "screen", "checks", "tokens", "ignore"])
        if let checks = json["checks"], checks.arrayValue == nil { throw AuditError("checks must be an array.") }
        for check in json["checks"]?.arrayValue ?? [] {
            try validateKeys(check, ["rule", "id", "expected", "other", "tolerance"])
        }
        if let tokens = json["tokens"] { try validateKeys(tokens, ["colors", "fonts", "radii", "spacing"]) }
        let config: AuditConfig
        do {
            config = try JSONDecoder().decode(AuditConfig.self, from: data)
        } catch let error as DecodingError {
            throw AuditError("Invalid audit config. \(error)")
        }
        if let checks = config.checks {
            guard (1...500).contains(checks.count) else { throw AuditError("Supply between 1 and 500 checks or omit checks.") }
            try checks.forEach { try $0.validate() }
        }
        for value in [config.bundle, config.screen].compactMap({ $0 }) where value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw AuditError("Omit bundle and screen when the target is unspecified.")
        }
        if let tokens = config.tokens {
            guard (tokens.colors ?? []).allSatisfy({ MCPToolbox.color(hex: $0) != nil }),
                  (tokens.fonts ?? []).allSatisfy({ !$0.isEmpty }),
                  ((tokens.radii ?? []) + (tokens.spacing ?? [])).allSatisfy({ $0.isFinite && $0 >= 0 }) else {
                throw AuditError("Check token colors (hex), fonts and non-negative radii and spacing.")
            }
        }
        return config
    }

    public func jsonData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

public struct AuditFinding: Codable, Sendable, Equatable {
    public let rule: String
    public let viewID: ObjectID?
    public let identifier: String?
    public let message: String
    /// "warning" is advisory. Only a failed, explicit check is a "violation".
    public let status: String
    public let expected: JSONValue?
    public let observed: JSONValue?
    public let unit: String?
    public let tolerance: Double?
    public let other: String?
    public let confidence: String

    init(rule: String, viewID: ObjectID?, identifier: String?, message: String, status: String,
         expected: JSONValue? = nil, observed: JSONValue? = nil, unit: String? = nil,
         tolerance: Double? = nil, other: String? = nil) {
        self.rule = rule
        self.viewID = viewID
        self.identifier = identifier
        self.message = message
        self.status = status
        self.expected = expected
        self.observed = observed
        self.unit = unit
        self.tolerance = tolerance
        self.other = other
        switch status {
        case "warning": confidence = "review"
        case "passed", "violation": confidence = "verified"
        default: confidence = "unknown"
        }
    }

    public var label: String {
        let view = viewID.map { " #\($0)" } ?? ""
        return (identifier ?? rule) + view
    }

    public var text: String {
        let subject = identifier == nil ? label : label + " · " + rule
        return "[\(status)] \(subject) — \(message)"
    }
}

public struct AuditReport: Codable, Sendable, Equatable {
    public let bundle: String?
    public let screen: String?
    public let platform: String
    public let viewCount: Int
    public let findings: [AuditFinding]
    public let notes: [String]
    public let incomplete: Bool
    public let summary: String
    public let violations: Int
    public let passed: Int
    public let warnings: Int
    public let skipped: Int

    init(_ screen: ScreenDescription, platform: MCPPlatform, findings: [AuditFinding], notes: [String], incomplete: Bool) {
        self.bundle = screen.bundleIdentifier
        self.screen = screen.topViewController
        self.platform = platform.rawValue
        self.viewCount = screen.viewCount
        self.findings = findings
        self.notes = notes
        self.violations = findings.filter { $0.status == "violation" }.count
        self.warnings = findings.filter { $0.status == "warning" }.count
        self.passed = findings.filter { $0.status == "passed" }.count
        self.skipped = findings.count - violations - passed - warnings
        self.incomplete = incomplete || skipped > 0
        let counts = "\(violations) failed · \(passed) passed · \(warnings) warnings"
        self.summary = counts + (skipped > 0 ? " · \(skipped) skipped" : "") + (self.incomplete ? " · partial" : "")
    }

    public var text: String {
        let prefix = [screen ?? bundle ?? platform, summary] + notes
        var lines = prefix + findings.prefix(100).map(\.text)
        if findings.count > 100 { lines.append("\(findings.count - 100) more results in structuredContent.") }
        return lines.joined(separator: "\n")
    }

    /// Emit warnings as system-out, not failures. A skipped check never passes.
    public var junit: String {
        func xml(_ text: String) -> String {
            let scalars = text.unicodeScalars.filter { $0.value >= 32 && $0.value != 0xfffe && $0.value != 0xffff }
            return String(scalars).replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "'", with: "&apos;")
        }
        let checks = findings.filter { $0.status != "warning" }
        var lines = ["<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
                     "<testsuite name=\"Voly\" tests=\"\(checks.count)\" failures=\"\(violations)\" skipped=\"\(skipped)\">"]
        for (index, check) in checks.enumerated() {
            let name = "\(index + 1). \(check.identifier ?? "screen") \(check.rule)"
            lines.append("  <testcase classname=\"\(xml(screen ?? bundle ?? platform))\" name=\"\(xml(name))\">")
            switch check.status {
            case "passed": break
            case "violation": lines.append("    <failure message=\"\(xml(check.message))\"/>")
            default: lines.append("    <skipped message=\"\(xml(check.message))\"/>")
            }
            lines.append("  </testcase>")
        }
        let info = notes + findings.filter { $0.status == "warning" }.map(\.text)
        lines.append("  <system-out>\(info.map(xml).joined(separator: "\n"))</system-out>")
        lines.append("</testsuite>")
        return lines.joined(separator: "\n")
    }
}
