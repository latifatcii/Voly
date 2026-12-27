#if DEBUG
import Foundation

/// Scripted smoke runs of a debug build can be confined to chosen
/// simulators (`VOLY_SCRIPTED_SIMULATORS=<udid>,<udid>`): everything else
/// that is booted is neither integrated with nor connected to, and apps
/// advertising over Bonjour are ignored — so a test never touches the
/// simulators or apps someone is working in.
nonisolated enum ScriptedRun {
    /// Restrict scripted diagnostics to selected fixture packages.
    static let testApps: Set<String> = {
        guard simulators != nil, ProcessInfo.processInfo.environment["VOLY_SCRIPTED_RUN"] == "1",
              let packages = ProcessInfo.processInfo.environment["VOLY_SCRIPTED_APPS"] else { return [] }
        return Set(packages.split(separator: ",").map(String.init))
    }()

    static let simulators: Set<String>? = {
        guard let list = ProcessInfo.processInfo.environment["VOLY_SCRIPTED_SIMULATORS"], !list.isEmpty else {
            return nil
        }
        return Set(list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
    }()

    /// `VOLY_SCRIPTED_HOVER=<x>,<y>`: where the pointer is taken to be, in
    /// Cocoa screen coordinates, so hover measuring can be driven without a
    /// hand on the mouse.
    static let hoverLocation: CGPoint? = {
        let parts = (ProcessInfo.processInfo.environment["VOLY_SCRIPTED_HOVER"] ?? "")
            .split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        return parts.count == 2 ? CGPoint(x: parts[0], y: parts[1]) : nil
    }()
}
#endif
