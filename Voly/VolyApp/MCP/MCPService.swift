import Foundation
import Observation
import OSLog
import VolyHost
import VolyModels
import VolyProtocol

nonisolated(unsafe) private let log = Logger(subsystem: "com.latifatci.Voly", category: "MCP")

/// Lets AI agents see what Voly sees.
///
/// Voly listens on a socket in the user's Library; an agent starts
/// `Voly --mcp` (see `MCPRelay`), which speaks the Model Context Protocol
/// with the agent and passes its tool calls here. The tools run on top of
/// the inspector session, so an agent talks to the same apps over the same
/// connections as the window does — nothing is opened to the network.
@MainActor
@Observable
final class MCPService {
    static let enabledKey = "voly.mcp.enabled"
    static let changesKey = "voly.mcp.allowChanges"

    struct ToolCall: Equatable {
        let name: String
        let date: Date
    }

    /// Agents may read from apps at all.
    var isEnabled: Bool {
        didSet { defaults.set(isEnabled, forKey: Self.enabledKey); temporaryWriteTarget = nil; if !isEnabled { scopes.removeAll() } }
    }
    /// Agents may also change the running app (properties, constraints,
    /// navigation, language, defaults, relaunch).
    var allowsChanges: Bool {
        didSet { defaults.set(allowsChanges, forKey: Self.changesKey); temporaryWriteTarget = nil }
    }
    var temporaryWriteTarget: String?
    var activeTarget: String? { session?.state.activePeerID }
    var showsPreferenceValues: Bool {
        didSet { defaults.set(showsPreferenceValues, forKey: "voly.mcp.preferenceValues") }
    }
    /// Diagnostics scopes deliberately expire when Voly quits or access is disabled.
    enum Scope: String, CaseIterable {
        case network = "Network summaries"
        case requestExport = "cURL request export"
        case changes = "Network simulation"
        case device = "Simulator controls"
        case console = "App console"
        case performance = "Performance metrics"
        case reports = "Issue reports"
    }
    var scopes = Set<Scope>()
    private(set) var recentCalls: [ToolCall] = []
    private(set) var lastToolCall: ToolCall?
    private(set) var toolCallCount = 0
    /// Why agents can't reach this Voly, when the socket couldn't be opened.
    private(set) var listenError: String?

    private let defaults: UserDefaults
    private weak var session: InspectorSession?
    private var listener: MCPSocketListener?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        #if DEBUG
        let scripted = ScriptedRun.simulators != nil && ProcessInfo.processInfo.environment["VOLY_SCRIPTED_RUN"] == "1"
        #else
        let scripted = false
        #endif
        #if DEBUG
        if scripted, ProcessInfo.processInfo.environment["VOLY_DIAGNOSTICS_TESTS"] == "1" {
            scopes = Set(Scope.allCases)
        }
        #endif
        isEnabled = scripted || (defaults.object(forKey: Self.enabledKey) as? Bool ?? true)
        allowsChanges = scripted || defaults.bool(forKey: Self.changesKey)
        showsPreferenceValues = scripted || defaults.bool(forKey: "voly.mcp.preferenceValues")
    }

    var access: MCPAccess {
        guard isEnabled else { return .off }
        return allowsChanges ? .full : .readOnly
    }

    func start(session: InspectorSession) {
        guard listener == nil else { return }
        self.session = session
        let server = MCPServer(
            name: "voly", title: "Voly", version: MCPRelay.appVersion,
            instructions: MCPToolbox.instructions,
            provider: MCPToolbox(inspector: MCPSessionBridge(service: self, session: session),
                                 editHistory: session.editHistory, diagnosticsState: session.diagnosticsState, lab: session.lab)
        )
        let listener = MCPSocketListener { line in await server.handle(line: line) }
        do {
            try listener.start()
            self.listener = listener
            listenError = nil
            log.notice("listening for AI agents on \(listener.path, privacy: .public)")
        } catch {
            listenError = error.localizedDescription
            log.error("could not listen for AI agents: \(error.localizedDescription, privacy: .public)")
        }
    }

    func stop() {
        listener?.stop()
        listener = nil
    }

    #if DEBUG
    /// UI previews only: look as if an agent had just called a tool.
    func setPreview(lastToolCall name: String) {
        lastToolCall = ToolCall(name: name, date: Date())
        toolCallCount = 1
    }
    #endif

    fileprivate func note(_ name: String) {
        lastToolCall = ToolCall(name: name, date: Date())
        if let lastToolCall { recentCalls.insert(lastToolCall, at: 0) }
        if recentCalls.count > 50 { recentCalls.removeLast() }
        toolCallCount += 1
        log.info("tool call: \(name, privacy: .public)")
    }
}

/// `MCPInspecting` on top of the live inspector session.
@MainActor
final class MCPSessionBridge: MCPInspecting {
    private weak var service: MCPService?
    private weak var session: InspectorSession?

    private let local: Bool

    init(service: MCPService, session: InspectorSession, local: Bool = false) {
        self.local = local
        self.service = service
        self.session = session
    }

    var access: MCPAccess {
        get async { local ? .full : (service?.access ?? .off) }
    }

    var temporaryWriteTarget: String? { get async { service?.temporaryWriteTarget } }
    var showsPreferenceValues: Bool {
        get async { local || service?.showsPreferenceValues == true }
    }

    var allowsDeviceControls: Bool { get async { local || (service?.isEnabled == true && service?.scopes.contains(.device) == true) } }

    var allowsNetworkRead: Bool { get async { local || (service?.isEnabled == true && service?.scopes.contains(.network) == true) } }

    var allowsRequestExport: Bool { get async { local || (service?.isEnabled == true && service?.scopes.contains(.requestExport) == true) } }

    var allowsNetworkChanges: Bool { get async { local || (service?.isEnabled == true && service?.scopes.contains(.changes) == true) } }

    var allowsConsole: Bool { get async { local || (service?.isEnabled == true && service?.scopes.contains(.console) == true) } }

    var allowsPerformance: Bool { get async { local || (service?.isEnabled == true && service?.scopes.contains(.performance) == true) } }

    var allowsReports: Bool { get async { local || (service?.isEnabled == true && service?.scopes.contains(.reports) == true) } }

    func apps() async -> [MCPApp] {
        guard let session else { return [] }
        let simulators = session.simulators.simulators
        return session.connections.peers.map { peer in
            let isShown = session.state.activePeerID == peer.id
            if let serial = peer.androidSerial {
                return MCPApp(
                    id: peer.id,
                    name: peer.displayName,
                    bundleIdentifier: peer.bundleIdentifier,
                    pid: peer.pid,
                    simulatorUDID: serial,
                    simulatorName: session.android.device(serial: serial)?.displayName,
                    isShownInVoly: isShown,
                    platform: .android
                )
            }
            return MCPApp(
                id: peer.id,
                name: peer.displayName,
                bundleIdentifier: peer.bundleIdentifier ?? (isShown ? session.state.agent?.bundleIdentifier : nil),
                pid: peer.pid,
                simulatorUDID: peer.deviceUDID,
                simulatorName: peer.deviceUDID.flatMap { udid in simulators.first { $0.id == udid }?.device.name },
                isShownInVoly: isShown
            )
        }
    }

    func overview() async -> MCPOverview {
        guard let session else { return MCPOverview(simulators: [], apps: []) }
        await session.simulators.refreshAndWait(includingRunningApps: true)
        await session.android.refreshAndWait()
        await session.refreshDiscovery()
        let simulators = session.simulators.simulators.map { simulator in
            MCPSimulator(
                udid: simulator.id,
                name: simulator.device.name,
                runtime: simulator.runtimeName,
                integration: Self.describe(simulator),
                isIntegrationActive: simulator.integration.isActive,
                appsWithoutAgent: simulator.runningApps.filter { !$0.isInstrumented }.map(\.bundleIdentifier)
            )
        }
        let androidDevices = session.android.snapshot.devices.map(AndroidMCP.simulator)
        return MCPOverview(simulators: simulators + androidDevices, apps: await apps())
    }

    private static func describe(_ simulator: VolySimulatorManager.Simulator) -> String {
        if simulator.isBusy { return "Voly is setting up" }
        switch simulator.integration {
        case .active:
            return "apps launched here are inspectable"
        case .paused:
            return "Voly's integration is paused here"
        case .unsupported(let reason, _):
            return "not supported on this runtime (\(reason))"
        case .inactive:
            return simulator.error.map { "Voly's integration failed: \($0)" }
                ?? "Voly's integration is off for this simulator (Voly menu → Runtime Integration)"
        }
    }

    func send(_ command: Command, to appID: String) async throws -> Response {
        guard let session else { throw WebSocketClient.ClientError.notConnected }
        do {
            return try await session.send(command, toPeer: appID)
        } catch WebSocketClient.ClientError.agentError(let error) {
            // The tools phrase the app's own errors themselves.
            throw error
        } catch WebSocketClient.ClientError.notConnected {
            throw InspectorError.unavailable(
                "That app is no longer running, or its connection to Voly was lost. list_apps shows what is inspectable now."
            )
        }
    }

    func selection() async -> (appID: String, viewID: ObjectID)? {
        guard let session, let peer = session.state.activePeerID, let view = session.state.selectedViewID else {
            return nil
        }
        return (peer, view)
    }

    func select(view: ObjectID, in appID: String) async throws {
        guard let session else { throw WebSocketClient.ClientError.notConnected }
        try await session.select(view, inPeer: appID)
    }

    func appDidChange(_ appID: String) async {
        await session?.reloadAfterExternalChange(peerID: appID)
    }

    func relaunch(bundleIdentifier: String, simulatorUDID: String) async throws {
        guard let session else { throw WebSocketClient.ClientError.notConnected }
        if session.android.isAndroidDevice(simulatorUDID) {
            try await session.android.relaunch(package: bundleIdentifier, on: simulatorUDID)
            return
        }
        let previousPID = session.connections.peers.first {
            $0.bundleIdentifier == bundleIdentifier && $0.deviceUDID == simulatorUDID
        }?.pid
        try await session.simulators.relaunch(bundleIdentifier: bundleIdentifier, on: simulatorUDID,
                                              replacing: previousPID)
    }

    func captureDisplay(of app: MCPApp) async throws -> Data? {
        guard app.platform == .android, let serial = app.simulatorUDID, let session else { return nil }
        return try await session.android.screenshot(serial: serial)
    }

    func launch(_ app: MCPApp, arguments: [String]) async throws {
        try await launch(app, arguments: arguments, capture: false)
    }

    private func launch(_ app: MCPApp, arguments: [String], capture: Bool) async throws {
        guard let session, let bundle = app.bundleIdentifier, let serial = app.simulatorUDID, let pid = app.pid,
              (await apps()).contains(where: {
                  $0.id == app.id && $0.pid == pid && $0.bundleIdentifier == bundle &&
                      $0.simulatorUDID == serial && $0.platform == app.platform
              }) else {
            throw InspectorError.unavailable("Choose a connected simulator app.")
        }
        if app.platform == .android {
            try await session.android.captureLaunch(package: bundle, on: serial, pid: pid, arguments: arguments)
            await session.refreshDiscovery()
        } else {
            try await session.simulators.relaunch(bundleIdentifier: bundle, on: serial, arguments: arguments,
                                                  replacing: pid, capture: capture)
        }
    }

    func captureLaunch(bundleIdentifier: String, simulatorUDID: String) async throws {
        guard let session, let device = session.simulators.simulators.first(where: { $0.id == simulatorUDID }),
              let running = device.runningApps.first(where: { !$0.isInstrumented && $0.bundleIdentifier == bundleIdentifier }) else {
            throw InspectorError.unavailable("The app changed. Refresh list_apps before capturing launch.")
        }
        try await session.simulators.relaunch(bundleIdentifier: bundleIdentifier, on: simulatorUDID,
                                              replacing: running.pid, capture: true)
    }

    func captureLaunch(_ app: MCPApp) async throws {
        try await launch(app, arguments: [], capture: true)
    }

    func diagnosticHistory() async -> [JSONValue] {
        (service?.recentCalls ?? []).map { ["name": .string($0.name), "date": .string($0.date.ISO8601Format())] }
    }

    func noteToolCall(_ name: String) async {
        if !local { service?.note(name) }
    }
}

extension InspectorSession {
    /// Reuse tool logic for explicit local gestures. Only the socket uses agent access settings.
    func runInspectorTool(_ name: String, _ args: [String: JSONValue] = [:]) async throws -> MCPToolResult {
        guard let peer = state.activePeerID else { throw InspectorError.unavailable("Connect to an app first.") }
        let tools = MCPToolbox(inspector: MCPSessionBridge(service: agentAccess, session: self, local: true),
                               editHistory: editHistory, diagnosticsState: diagnosticsState, lab: lab)
        var input = args
        input["app"] = .string(peer)
        guard let result = await tools.call(name, arguments: .object(input)) else {
            throw InspectorError.unavailable("Unknown action: \(name)")
        }
        let replacesProcess = name == "capture_launch" || (name == "device_control" && ["launch", "permission"].contains(args["action"]?.stringValue ?? ""))
        guard state.activePeerID == peer || replacesProcess else { throw InspectorError.unavailable("The selected app changed.") }
        if result.isError { throw InspectorError.unavailable(result.text) }
        return result
    }
}
