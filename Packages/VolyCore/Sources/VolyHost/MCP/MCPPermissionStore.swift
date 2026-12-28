import Foundation
import Observation

/// Raw values are stable MCP identifiers, independent of the displayed labels.
public enum MCPPermission: String, CaseIterable, Sendable {
    case inspect, edit, preferences
    case network, curl, details, filters, simulation, device, console, performance, reports

    public static let diagnostics: [Self] = [.network, .curl, .details, .filters, .simulation, .device, .console, .performance, .reports]

    public var title: String {
        switch self {
        case .inspect: "Allow Agents to Inspect Apps"
        case .edit: "Allow Agents to Change the App"
        case .preferences: "Allow Preference Values"
        case .network: "Network summaries"
        case .curl: "cURL request export"
        case .filters: "Saved network filters"
        case .details: "HTTP request & response details"
        case .simulation: "Network simulation"
        case .device: "Simulator controls"
        case .console: "App console"
        case .performance: "Performance metrics"
        case .reports: "Issue reports"
        }
    }

    public var help: String {
        switch self {
        case .inspect: "Read view trees, properties, constraints and screenshots. Turning this off blocks all agent access and clears temporary grants."
        case .edit: "Change the running app and request relaunches. Writing source files still requires your approval."
        case .preferences: "Include preference values in results. These may contain private information."
        case .network: "Read HTTP summaries and response structure for the selected app."
        case .curl: "Export request details from a short-lived capture. Requires network summaries. Starting a capture also requires editing access."
        case .filters: "List and use named network filters. Saved terms may contain private data. Editing requires full access."
        case .details: "Inspect short-lived, filtered HTTP headers and bodies for explicitly chosen hosts. These can include personal data. Requires network summaries."
        case .simulation: "Control network recording, mocks and delays. Requires network summaries and editing access."
        case .device: "Control simulators and emulators. Actions like recording and changing location also require editing access."
        case .console: "Read recent logs for the selected app. Logs may contain private information."
        case .performance: "Read CPU, memory and frame metrics for the selected app."
        case .reports: "Generate issue reports and compare screenshots with reference images."
        }
    }

    /// Keep the original Boolean keys so upgrades and downgrades agree.
    fileprivate var defaultsKey: String {
        switch self {
        case .inspect: "voly.mcp.enabled"
        case .edit: "voly.mcp.allowChanges"
        case .preferences: "voly.mcp.preferenceValues"
        default: "voly.mcp.diagnostics.\(rawValue)"
        }
    }
}

public enum MCPPermissionMode: String, CaseIterable, Sendable {
    case always, untilQuit = "until_quit", never

    public var title: String {
        switch self {
        case .always: "Always Allow"
        case .untilQuit: "Allow Until Quit"
        case .never: "Never Allow"
        }
    }
}

/// Owned by the app's MCP service. Only durable grants are true on disk.
/// A temporary grant replaces any earlier permanent choice immediately, so
/// a crash, a quit and an update all have the same revocation behavior.
@Observable
public final class MCPPermissionStore {
    private let defaults: UserDefaults
    public private(set) var modes: [MCPPermission: MCPPermissionMode]
    public var temporaryWriteTarget: String?

    public init(defaults: UserDefaults, sessionGrants: Set<MCPPermission> = []) {
        self.defaults = defaults
        modes = Dictionary(uniqueKeysWithValues: MCPPermission.allCases.map { permission in
            let stored = defaults.object(forKey: permission.defaultsKey)
            let saved = stored == nil ? (permission == .inspect) : (stored as? Bool == true)
            let mode: MCPPermissionMode = sessionGrants.contains(permission) ? .untilQuit : (saved ? .always : .never)
            return (permission, mode)
        })
    }

    public func mode(for permission: MCPPermission) -> MCPPermissionMode {
        modes[permission] ?? .never
    }

    public func allows(_ permission: MCPPermission) -> Bool {
        mode(for: .inspect) != .never && mode(for: permission) != .never
    }

    public func setMode(_ mode: MCPPermissionMode, for permission: MCPPermission) {
        defaults.set(mode == .always, forKey: permission.defaultsKey)
        if permission == .inspect || permission == .edit { temporaryWriteTarget = nil }
        if permission == .inspect && mode == .never {
            modes = modes.mapValues { $0 == .untilQuit ? .never : $0 }
        }
        modes[permission] = mode
    }
}
