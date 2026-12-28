#if canImport(AppKit)
import Foundation

/// Resolve only the chosen window's labels. Ambiguous names are common when
/// the same iPhone model is booted on different runtimes.
enum SimulatorFocus {
    static func udid(among devices: [SimDevice], labels: [String]) -> String? {
        let booted = devices.filter(\.isBooted)
        let ids = booted.filter { device in
            UUID(uuidString: device.udid) != nil && labels.contains { $0.localizedCaseInsensitiveContains(device.udid) }
        }
        if !ids.isEmpty { return ids.count == 1 ? ids[0].udid : nil }

        let labels = labels.map(normalize)
        let versions = Set(labels.compactMap { label -> String? in
            guard let range = label.range(of: #"\bios \d+(?:\.\d+)*\b"#, options: .regularExpression)
            else { return nil }
            return String(label[range])
        })
        let names = Set(labels.map { label in
            label.replacingOccurrences(of: #"^device hub\s*[–—\-:|]\s*"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"\s*[(–—\-:,|•]?\s*ios \d+(?:\.\d+)*\)?$"#,
                                      with: "", options: .regularExpression)
        })
        guard versions.count <= 1 else { return nil }
        let matches = booted.filter { device in
            guard !device.name.isEmpty, names.contains(normalize(device.name)) else { return false }
            guard let version = versions.first else { return true }
            let runtime = device.runtime.components(separatedBy: "SimRuntime.").last ?? ""
            return normalize(runtime.replacingOccurrences(of: "iOS-", with: "iOS ")
                .replacingOccurrences(of: "-", with: ".")) == version
        }
        return matches.count == 1 ? matches[0].udid : nil
    }

    private static func normalize(_ value: String) -> String {
        value.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
#endif
