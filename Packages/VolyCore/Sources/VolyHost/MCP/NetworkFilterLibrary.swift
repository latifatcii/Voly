import Foundation
import Observation

/// Shared by every panel and the local MCP server. Filter persistence is an
/// explicit user action, independent of capture retention and app selection.
@MainActor @Observable
public final class NetworkFilterLibrary {
    public static let shared = NetworkFilterLibrary(defaults: .standard)
    private static let key = "voly.network.filters.v1"
    private let defaults: UserDefaults?
    public private(set) var presets: [NetworkFilterPreset] = []

    public init(defaults: UserDefaults?) {
        self.defaults = defaults
        guard let data = defaults?.data(forKey: Self.key), data.count <= 1_048_576,
              let stored = try? JSONDecoder().decode([NetworkFilterPreset].self, from: data),
              (try? Self.verify(stored)) != nil else { return }
        presets = stored
    }

    public func replace(_ values: [NetworkFilterPreset]) throws {
        try Self.verify(values)
        let data = try JSONEncoder().encode(values)
        guard data.count <= 1_048_576 else { throw NetworkFilterError("Filter collection is too large.") }
        defaults?.set(data, forKey: Self.key)
        presets = values
    }

    public func named(_ name: String) throws -> NetworkFilterPreset {
        guard let preset = presets.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw NetworkFilterError("Saved filter not found.")
        }
        return preset
    }

    private static func verify(_ values: [NetworkFilterPreset]) throws {
        guard values.count <= 40, Set(values.map(\.id)).count == values.count else {
            throw NetworkFilterError("Save up to 40 distinct filters.")
        }
        var names = Set<String>()
        for preset in values {
            let name = preset.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name.count <= 64, name == preset.name,
                  name.rangeOfCharacter(from: .controlCharacters) == nil, names.insert(name.lowercased()).inserted else {
                throw NetworkFilterError("Use a unique single-line filter name of 1–64 characters.")
            }
            guard !preset.filter.isEmpty else { throw NetworkFilterError("Add a filter condition before saving.") }
            try preset.filter.validate()
        }
    }
}
