#if canImport(UIKit) || os(macOS)
import Foundation
import os

/// Thread-safe state behind the localization hook: the active override
/// language and a cache of which `.lproj` to consult per bundle.
///
/// Localized-string lookups happen on arbitrary threads and can be hot, so
/// the no-override path is a single lock + nil check and nothing is cached or
/// scanned until an override is actually set.
final class LocalizationOverrideStore: Sendable {
    private struct State {
        var language: String?
        var appRoot: String
        /// Most specific first. An empty list is a cached miss.
        var lprojByBundlePath: [String: [Bundle]] = [:]
    }

    private let state: OSAllocatedUnfairLock<State>

    /// - Parameter appRoot: only bundles inside this directory are
    ///   overridden, so system frameworks keep the device language.
    init(appRoot: String) {
        state = OSAllocatedUnfairLock(uncheckedState: State(language: nil, appRoot: appRoot))
    }

    var language: String? {
        state.withLockUnchecked { $0.language }
    }

    func setLanguage(_ language: String?) {
        state.withLockUnchecked {
            $0.language = language
            $0.lprojByBundlePath.removeAll(keepingCapacity: true)
        }
    }

    /// The `.lproj` sub-bundle to read from for `bundle` under the current
    /// override, or nil when there is no override, the bundle isn't part of
    /// the app, or it ships no matching localization.
    func overrideBundle(for bundle: Bundle) -> Bundle? {
        overrideBundles(for: bundle).first
    }

    /// A regional table may override only a few keys. Look up missing ones
    /// in the parent language before falling back to the app's own lookup.
    func overrideBundles(for bundle: Bundle) -> [Bundle] {
        let path = bundle.bundlePath
        return state.withLockUnchecked { state -> [Bundle] in
            guard let language = state.language else { return [] }
            if let cached = state.lprojByBundlePath[path] { return cached }
            let resolved = Self.resolve(bundle: bundle, path: path, language: language, appRoot: state.appRoot)
            state.lprojByBundlePath[path] = resolved
            return resolved
        }
    }

    private static func resolve(bundle: Bundle, path: String, language: String, appRoot: String) -> [Bundle] {
        guard isInside(path, root: appRoot) else { return [] }
        // An `.lproj` directory is itself a valid bundle; asking it for
        // `<lang>.lproj` again would recurse.
        guard !path.hasSuffix(".lproj") else { return [] }
        return candidates(in: bundle.localizations, for: language).compactMap { name in
            bundle.path(forResource: name, ofType: "lproj").flatMap(Bundle.init(path:))
        }
    }

    static func isInside(_ path: String, root: String) -> Bool {
        path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    /// Pick the localization a bundle should use for `language`, without
    /// falling back to an unrelated language: exact match, then the bare
    /// language code (`pt-BR` → `pt`), then a regional variant of it
    /// (`pt` → `pt-BR`). Returns nil when the bundle has none of those, which
    /// leaves that bundle on the app's normal behaviour.
    static func bestLocalization(in available: [String], for language: String) -> String? {
        candidates(in: available, for: language).first
    }

    static func candidates(in available: [String], for language: String) -> [String] {
        let candidates = available.filter { $0 != "Base" }
        func normalized(_ s: String) -> String { s.replacingOccurrences(of: "_", with: "-").lowercased() }
        let wanted = normalized(language)
        var components = wanted.split(separator: "-")
        var matches: [String] = []
        while !components.isEmpty {
            let code = components.joined(separator: "-")
            if let match = candidates.first(where: { normalized($0) == code }) { matches.append(match) }
            components.removeLast()
        }
        // For a bare request with no base table, a single regional variant
        // is unambiguous. Never pick a script/region by filesystem order.
        if matches.isEmpty, !wanted.contains("-") {
            let variants = candidates.filter { normalized($0).hasPrefix(wanted + "-") }
            if variants.count == 1 { return variants }
        }
        return matches
    }
}
#endif
