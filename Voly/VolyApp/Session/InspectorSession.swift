import CoreGraphics
import Foundation
import Network
import OSLog
import VolyCodables
import VolyProtocol
import VolyModels
import VolyHost

nonisolated(unsafe) private let log = Logger(subsystem: "com.latifatci.Voly", category: "InspectorSession")

/// The top-level inspector session. Owns the connection, the state store, and
/// orchestrates the higher-level flows (connect → load hierarchy → select → edit).
@MainActor
@Observable
final class InspectorSession {
    let connections = ConnectionManager()
    let state = InspectorStateStore()
    let measurement = MeasurementPane()
    let hoverMonitor = SimulatorHoverMonitor()
    /// The connection the inspector UI is driving.
    private var client: WebSocketClient?
    /// Every live agent connection, keyed by peer id. Several apps can stay
    /// connected at once; `client` is the one commands currently go to, and
    /// each client is bound to the single process its handshake verified.
    private var clients: [ConnectionManager.Peer.ID: WebSocketClient] = [:]
    private static let maxPooledConnections = 8
    /// Peers with a background connection attempt in flight.
    private var connectingPeerIDs: Set<ConnectionManager.Peer.ID> = []
    @ObservationIgnored private var pendingPickTransition: Task<Void, Never>?
    @ObservationIgnored private var pickingPeers: [String: UUID] = [:]
    @ObservationIgnored private var connectionRevision = 0
    @ObservationIgnored private var inspectorVisible = false
    @ObservationIgnored private var poolRevision = 0
    private var windowFocus: DeviceWindowFocus = .none
    private var manualTarget = false
    @ObservationIgnored private var peerDevices: [String: String] = [:]
    private var selectedPeer: ConnectionManager.Peer?
    /// Booted simulators and their per-simulator runtime integration.
    @ObservationIgnored private(set) lazy var simulators = VolySimulatorManager { [weak self] launch, capture in
        guard let self else { throw WebSocketClient.ClientError.notConnected }
        return try await self.confirmAgent(for: launch, capture: capture)
    }
    /// Android emulators and the agents attached to the apps running in them.
    let android = AndroidDeviceManager()
    let sourceNavigator = VolySourceNavigator()
    let screenshots = VolyScreenshotManager()
    /// AI agents' way in (MCP). Started by the app delegate.
    let agentAccess = MCPService()
    let editHistory = LiveEditHistory()
    let diagnosticsState = DiagnosticsState()
    // The network, device and testing tabs need real interactions in the target app.
    var wantsAutomaticPicking = true
    let lab = InspectionLab()
    var lastError: String?
    var lastMeasurementSummary: MeasurementSummary?

    /// Trailing-debounce handle for measurement updates. Fast mouse movement
    /// over the hierarchy would otherwise send a `.measure` command per frame.
    private var pendingMeasurementTask: Task<Void, Never>?
    /// When true, the first peer discovered over Bonjour is connected to
    /// automatically. Reset to false if the user explicitly disconnects.
    var autoConnectEnabled: Bool = true
    private var hasAutoConnected: Bool = false
    private let portFileWatcher = PortFileWatcher()
    private var fileDiscoveryTimer: Timer?
    @ObservationIgnored private weak var navigationPoll: WebSocketClient?

    /// - Parameter startDiscovery: false builds a session that never looks
    ///   for or connects to agents — used to render the UI from fixtures.
    init(startDiscovery: Bool = true) {
        hoverMonitor.session = self
        guard startDiscovery else { return }
        startFileDiscoveryLoop()
        connections.startBrowsing()
        android.policyProvider = { [weak self] in self?.simulators.policy ?? InjectionPolicy() }
        android.onAgentsChanged = { [weak self] agents in
            self?.connections.updateAndroidPeers(agents)
        }
        connections.onPeerAppeared = { [weak self] peer in
            guard let self, self.autoConnectEnabled else { return }
            if !self.hasAutoConnected, self.state.connectionStatus == .disconnected, self.canAutoSelect(peer) {
                self.hasAutoConnected = true
                log.notice("auto-connecting to first discovered peer: \(peer.displayName, privacy: .public)")
                Task { [weak self] in
                    await self?.connect(to: peer, automatically: true)
                }
            } else if peer.deviceUDID != nil || peer.androidSerial != nil {
                // Keep other agents ready for a focus switch. Their socket
                // staying connected does not give them control of taps.
                Task { [weak self] in
                    guard let self, self.autoConnectEnabled else { return }
                    await self.connectInBackground(peer, discovery: true)
                }
            }
        }
    }

    var needsDeviceSelection: Bool {
        windowFocus == .unidentifiedSimulator && !manualTarget
    }

    private func matchesFocus(_ peer: ConnectionManager.Peer) -> Bool {
        switch windowFocus {
        case .simulator(let udid):
            return (peer.deviceUDID ?? peerDevices[peer.id]) == udid
        case .android:
            guard let serial = peer.androidSerial else { return false }
            let emulators = android.snapshot.devices.map(\.device).filter(\.isEmulator)
            return emulators.count == 1 && emulators[0].serial == serial
        case .unidentifiedSimulator, .none:
            return false
        }
    }

    private func canAutoSelect(_ peer: ConnectionManager.Peer) -> Bool {
        if !manualTarget, windowFocus != .none, !matchesFocus(peer) { return false }
        // A restart reserves its device, unless the user deliberately
        // moved to a different one in the meantime.
        guard let previous = selectedPeer, let device = previous.deviceUDID,
              let pid = previous.pid, simulators.restartingPIDs.contains(pid) else { return true }
        if !manualTarget, matchesFocus(peer), !matchesFocus(previous) { return true }
        return peer.deviceUDID == device && peer.bundleIdentifier == previous.bundleIdentifier && peer.pid != pid
    }

    /// Only a change in the front device overrides an explicit app
    /// selection. Keep the target even if its process hasn't connected yet.
    func followDevice(_ focus: DeviceWindowFocus) {
        guard inspectorVisible else { return }
        windowFocus = focus
        manualTarget = false
        hoverMonitor.invalidateRegion()
        if focus == .unidentifiedSimulator {
            // Don't show the last device's measurements while the window
            // identity is unknown. The user can still choose an app.
            invalidateMeasurements()
            state.selectedViewID = nil
        }
        let alreadyOnDevice = selectedPeer.map(matchesFocus) == true && client != nil
        guard autoConnectEnabled, !alreadyOnDevice, focus != .none, focus != .unidentifiedSimulator else {
            reconcilePicking()
            return
        }
        let candidates = connections.peers.filter { matchesFocus($0) && canAutoSelect($0) }
        let previous = selectedPeer
        if let previous, previous.deviceUDID != nil, matchesFocus(previous),
           let pid = previous.pid, simulators.restartingPIDs.contains(pid), candidates.isEmpty {
            reconcilePicking()
            return
        }
        let peer = candidates.first { $0.bundleIdentifier == previous?.bundleIdentifier }
            ?? candidates.first { clients[$0.id] != nil } ?? candidates.first
        // Never display the previous phone's tree as if it belonged to an
        // uninstrumented device, or leave a tap interceptor on that phone.
        leaveActiveAgent()
        reconcilePicking()
        guard let peer else {
            hasAutoConnected = false
            return
        }
        let revision = connectionRevision
        Task { [weak self] in
            guard let self, self.connectionRevision == revision, self.inspectorVisible else { return }
            await self.connect(to: peer, automatically: true)
        }
    }

    func connect(to peer: ConnectionManager.Peer, automatically: Bool = false) async {
        if automatically {
            guard autoConnectEnabled else { return }
            guard canAutoSelect(peer) else {
                await connectInBackground(peer)
                return
            }
        } else if inspectorVisible {
            manualTarget = true
        }
        lastError = nil
        if !automatically { autoConnectEnabled = true }
        if state.activePeerID == peer.id, client != nil {
            reconcilePicking()
            return
        }
        leaveActiveAgent()
        selectedPeer = peer
        reconcilePicking()
        let revision = connectionRevision
        state.connectionStatus = .connecting

        // One socket per process. Reuse a concurrent MCP/discovery handshake.
        for _ in 0..<50 where clients[peer.id] == nil && connectingPeerIDs.contains(peer.id) {
            try? await Task.sleep(for: .milliseconds(100))
            guard revision == connectionRevision else { return }
        }
        if let pooled = clients[peer.id] {
            await activate(pooled, peerID: peer.id)
            return
        }
        guard connectingPeerIDs.insert(peer.id).inserted else {
            state.connectionStatus = .disconnected
            return
        }
        defer { connectingPeerIDs.remove(peer.id) }
        let generation = poolRevision
        let client = WebSocketClient()
        do {
            try await client.connect(to: peer.endpoint, authToken: peer.token, expectedPID: peer.pid)
            await pool(client, peerID: peer.id, generation: generation)
            guard revision == connectionRevision else { return }
            await activate(client, peerID: peer.id)
            log.notice("connected to \(peer.displayName, privacy: .public) pid=\(peer.pid ?? -1) sim=\(peer.deviceUDID ?? "-", privacy: .public)")
        } catch {
            guard revision == connectionRevision else { return }
            state.connectionStatus = .disconnected
            lastError = error.localizedDescription
            log.error("connect to \(peer.displayName, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func connectManually(host: String, port: UInt16) async {
        lastError = nil
        manualTarget = true
        leaveActiveAgent()
        reconcilePicking()
        let revision = connectionRevision
        state.connectionStatus = .connecting
        let generation = poolRevision
        let client = WebSocketClient()
        let endpoint = Network.NWEndpoint.hostPort(
            host: Network.NWEndpoint.Host(host),
            port: Network.NWEndpoint.Port(rawValue: port)!
        )
        do {
            try await client.connect(to: endpoint)
            guard revision == connectionRevision else { await client.disconnect(); return }
            let id = "manual:\(host):\(port)"
            await pool(client, peerID: id, generation: generation)
            guard revision == connectionRevision else { return }
            await activate(client, peerID: id)
        } catch {
            guard revision == connectionRevision else { return }
            state.connectionStatus = .disconnected
            lastError = error.localizedDescription
        }
    }

    private func pool(_ client: WebSocketClient, peerID: String, generation: Int) async {
        let device = await client.agent?.simulatorUDID
        guard generation == poolRevision else { await client.disconnect(); return }
        if clients.count >= Self.maxPooledConnections,
           let evicted = clients.keys.first(where: { $0 != state.activePeerID }) {
            pickingPeers[evicted] = nil
            peerDevices[evicted] = nil
            let retired = clients.removeValue(forKey: evicted)
            Task { [weak self] in
                await retired?.disconnect()
                await self?.forgetEdits(evicted)
            }
        }
        peerDevices[peerID] = device ?? connections.peers.first { $0.id == peerID }?.deviceUDID
        clients[peerID] = client
        state.connectedPeerIDs = Set(clients.keys)
        pumpEvents(client: client, peerID: peerID)
        reconcilePicking()
    }

    /// Connect without taking over the inspector. The app becomes active
    /// when the user picks a view in it or clicks it in the list.
    private func connectInBackground(_ peer: ConnectionManager.Peer, discovery: Bool = false) async {
        guard clients[peer.id] == nil, connectingPeerIDs.insert(peer.id).inserted else { return }
        defer { connectingPeerIDs.remove(peer.id) }
        let generation = poolRevision
        let client = WebSocketClient()
        do {
            try await client.connect(to: peer.endpoint, authToken: peer.token, expectedPID: peer.pid)
        } catch {
            log.info("background connect to \(peer.displayName, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        guard clients[peer.id] == nil else {
            await client.disconnect()
            return
        }
        log.notice("connected in background to \(peer.displayName, privacy: .public) pid=\(peer.pid ?? -1) sim=\(peer.deviceUDID ?? "-", privacy: .public)")
        await pool(client, peerID: peer.id, generation: generation)
        if discovery, generation == poolRevision, autoConnectEnabled, self.client == nil,
           state.connectionStatus == .disconnected, canAutoSelect(peer) {
            selectedPeer = peer
            hasAutoConnected = true
            await activate(client, peerID: peer.id)
        }
    }

    private func activate(_ client: WebSocketClient, peerID: String) async {
        guard clients[peerID] === client else { return }
        self.client = client
        state.resetForNewAgent()
        measurement.reset()
        lastMeasurementSummary = nil
        let agent = await client.agent
        guard self.client === client else { return }
        if agentAccess.temporaryWriteTarget != peerID { agentAccess.temporaryWriteTarget = nil }
        state.agent = agent
        state.activePeerID = peerID
        state.connectedPeerIDs = Set(clients.keys)
        state.connectionStatus = .connected
        hoverMonitor.invalidateRegion()
        reconcilePicking()
        await refreshHierarchy()
        guard client === self.client else { return }   // switched again meanwhile
        await refreshRuntimeState()
    }

    /// Invalidate in-flight work synchronously, before any socket awaits.
    private func leaveActiveAgent() {
        connectionRevision &+= 1
        invalidateMeasurements()
        if let client { enqueue([.clearMeasure, .clearSelection], on: client) }
        agentAccess.temporaryWriteTarget = nil
        client = nil
        state.resetForNewAgent()
        state.activePeerID = nil
        state.connectionStatus = .disconnected
        selectedPeer = nil
    }

    private func switchActive(to client: WebSocketClient, peerID: String) async {
        guard client !== self.client, clients[peerID] === client, pickingPeers[peerID] != nil else { return }
        leaveActiveAgent()
        selectedPeer = connections.peers.first { $0.id == peerID }
        await activate(client, peerID: peerID)
    }

    func reconnect() async {
        guard let peer = selectedPeer else { return }
        await disconnect()
        await connect(to: peer)
    }

    private func forgetEdits(_ peer: String) async {
        if agentAccess.temporaryWriteTarget == peer { agentAccess.temporaryWriteTarget = nil }
        await editHistory.remove(peer: peer)
    }

    func disconnect() async {
        poolRevision &+= 1
        autoConnectEnabled = false
        hasAutoConnected = false
        let pooled = clients
        stopPicking()
        leaveActiveAgent()
        clients.removeAll()
        peerDevices.removeAll()
        state.connectedPeerIDs = []
        await pendingPickTransition?.value
        for (id, agent) in pooled { await agent.disconnect(); await forgetEdits(id) }
    }

    private func startFileDiscoveryLoop() {
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [weak self] in
                await self?.pollPortFiles()
                // A background app may suspend until it returns to the foreground.
                // Keep at most one outstanding UI refresh per active connection.
                guard let self, let current = self.client, self.navigationPoll !== current else { return }
                self.navigationPoll = current
                await self.refreshNavigationState()
                if self.navigationPoll === current { self.navigationPoll = nil }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        fileDiscoveryTimer = timer
    }

    private func pollPortFiles() async {
        do {
            var devices = try await SimInventory().listDevices(bootedOnly: true)
            #if DEBUG
            if let only = ScriptedRun.simulators { devices = devices.filter { only.contains($0.udid) } }
            #endif
            var agents = portFileWatcher.scan(deviceUDIDs: devices.map(\.udid))
            #if DEBUG
            if !ScriptedRun.testApps.isEmpty {
                agents.removeAll { !ScriptedRun.testApps.contains($0.bundleIdentifier) }
            }
            #endif
            connections.updateFileDiscoveredPeers(agents)
        } catch {
            log.error("pollPortFiles: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: - High-level operations

    func refreshHierarchy() async {
        guard let client else { return }
        do {
            let response = try await client.send(.getHierarchy)
            if case .hierarchy(let snapshot) = response, client === self.client {
                state.hierarchy = snapshot
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func loadSubtree(for id: ObjectID, depth: Int = 2) async {
        guard let client else { return }
        do {
            let response = try await client.send(.getSubtree(objectID: id, maxDepth: depth))
            if case .subtree(let node) = response, client === self.client {
                state.merge(subtree: node)
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    @ObservationIgnored private var selectionRevision = 0
    @ObservationIgnored private var propertyRevision = 0
    @ObservationIgnored private var constraintRevision = 0
    @ObservationIgnored private var editRefresh: Task<Void, Never>?

    func select(_ id: ObjectID, explicitRequest: Bool = false) async {
        guard inspectorVisible || explicitRequest, let client else { return }
        selectionRevision &+= 1
        let revision = selectionRevision
        log.notice("select(\(id)) called")
        // Make sure the hierarchy cache contains the target BEFORE we set
        // selectedViewID. Otherwise expansion/scroll run against a stale tree,
        // can't locate the node, and the middle panel stays collapsed.
        if state.findNode(id: id) == nil {
            log.info("select: node \(id) not in cached tree → refreshHierarchy")
            await refreshHierarchy()
        } else {
            log.info("select: node \(id) found in cached tree")
        }
        // Expand the ancestor chain first so the row is guaranteed to exist in
        // the rendered list by the time we set selectedViewID; the onChange
        // handler in HierarchyBrowser can then just scroll.
        guard self.client === client, selectionRevision == revision else { return }
        state.expandAncestors(of: id)
        log.info("select: expandedNodeIDs=\(self.state.expandedNodeIDs)")
        if state.selectedViewID != id {
            state.sourceLookup = .idle
            state.propertyBag = nil
            state.constraints = []
        }
        state.selectedViewID = id
        // Mirror the selection onto the device overlay so the user sees the
        // same view highlighted in the simulator. Fire-and-forget — the
        // highlight is cosmetic and shouldn't block selection.
        enqueue([.highlight(objectID: id)], on: client)
        guard self.client === client, selectionRevision == revision else { return }
        await loadProperties(for: id)
        guard self.client === client, selectionRevision == revision else { return }
        await loadConstraints(for: id)
    }

    func loadProperties(for id: ObjectID) async {
        guard let client, state.selectedViewID == id else { return }
        propertyRevision &+= 1
        let revision = propertyRevision
        do {
            let response = try await client.send(.getProperties(objectID: id))
            if case .properties(let bag) = response, bag.objectID == id, client === self.client,
               state.selectedViewID == id, revision == propertyRevision {
                state.propertyBag = bag
            }
        } catch {
            guard client === self.client, state.selectedViewID == id, revision == propertyRevision else { return }
            lastError = error.localizedDescription
        }
    }

    func loadConstraints(for id: ObjectID) async {
        guard let client, state.selectedViewID == id else { return }
        constraintRevision &+= 1
        let revision = constraintRevision
        do {
            let response = try await client.send(.getConstraints(objectID: id))
            if case .constraints(let list) = response, client === self.client,
               state.selectedViewID == id, revision == constraintRevision {
                state.constraints = list
            }
        } catch {
            guard client === self.client, state.selectedViewID == id, revision == constraintRevision else { return }
            lastError = error.localizedDescription
        }
    }

    func setProperty(_ request: SetPropertyRequest) async {
        await applyEdit(.setProperty(request), view: request.objectID)
    }

    func setConstraint(_ request: SetConstraintRequest) async {
        await applyEdit(.setConstraint(request), view: request.anchorObjectID)
    }

    private func applyEdit(_ command: Command, view: ObjectID) async {
        guard let client, let peer = state.activePeerID, state.selectedViewID == view else { return }
        do {
            _ = try await editHistory.apply(command, peer: peer, android: isActiveAgentAndroid, origin: "Inspector") {
                try await client.send($0)
            }
            guard client === self.client else { return }
            // A returned one-level subtree would drop deeper descendants, and
            // an edited constraint may also move siblings. Refresh the whole
            // hierarchy once a burst of edits has settled.
            editRefresh?.cancel()
            editRefresh = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
                guard let self, self.client === client else { return }
                await self.refreshHierarchy()
            }
            if case .setProperty = command {
                await loadProperties(for: view)
            } else {
                await loadConstraints(for: view)
            }
        } catch {
            guard client === self.client else { return }
            state.actionStatus = ActionStatus(message: (error as? InspectorError)?.humanDescription ?? error.localizedDescription, isError: true)
        }
    }

    // MARK: - Interactive overlays

    @ObservationIgnored private var pickRevision = 0

    func inspectorDidShow() {
        inspectorVisible = true
    }

    func inspectorDidHide() {
        inspectorVisible = false
        windowFocus = .none
        manualTarget = false
        stopPicking()
    }

    func enterPickMode(announceMissingAccessibility: Bool = true) async {
        guard inspectorVisible, !state.pickModeActive else { return }
        if announceMissingAccessibility, needsDeviceSelection, client != nil {
            manualTarget = true
        }
        pendingMeasurementTask?.cancel()
        state.pickModeActive = true
        reconcilePicking()
        _ = hoverMonitor.start(announceIfUntrusted: announceMissingAccessibility)
        await pendingPickTransition?.value
    }

    func exitPickMode(preserveSelection: Bool = false) async {
        stopPicking(preserveSelection: preserveSelection)
        await pendingPickTransition?.value
    }

    /// Queuing is serialized, replies are not. A suspended background app
    /// must never hold up delivery of exit to any other app.
    private func enqueue(_ commands: [Command], on client: WebSocketClient, entry: UUID? = nil) {
        let previous = pendingPickTransition
        pendingPickTransition = Task {
            await previous?.value
            await client.submitOverlay(commands, entry: entry)
        }
    }

    private func invalidateMeasurements() {
        selectionRevision &+= 1
        pendingMeasurementTask?.cancel()
        hoverMonitor.invalidateRegion()
        measurement.reset()
        lastMeasurementSummary = nil
    }

    private func stopPicking(preserveSelection: Bool = false) {
        pickRevision &+= 1
        state.pickModeActive = false
        hoverMonitor.stop()
        invalidateMeasurements()
        // The flag can already be false after Esc or a tab change.
        // Erase highlights on every connection, including background ones.
        reconcilePicking(eraseAll: true)
        if !preserveSelection {
            state.selectedViewID = nil
            state.sourceLookup = .idle
        }
    }

    private func reconcilePicking(eraseAll: Bool = false) {
        for (id, pooled) in clients {
            // Click-to-switch stays local to the chosen device. A manual
            // connection may have no simulator identity at all.
            let eligible: Bool
            if manualTarget || windowFocus == .none {
                eligible = pooled === client
            } else if case .simulator(let udid) = windowFocus {
                eligible = peerDevices[id] == udid
            } else {
                eligible = windowFocus == .android && isActiveAgentAndroid && pooled === client
            }
            if inspectorVisible && state.pickModeActive && eligible {
                if pickingPeers[id] == nil {
                    let entry = UUID()
                    pickingPeers[id] = entry
                    enqueue([.enterPickMode], on: pooled, entry: entry)
                }
            } else if pickingPeers.removeValue(forKey: id) != nil || eraseAll {
                enqueue([.exitPickMode, .clearMeasure, .clearSelection], on: pooled)
            }
        }
    }

    var canMeasureHover: Bool {
        guard inspectorVisible, state.pickModeActive, let peer = state.activePeerID else { return false }
        guard pickingPeers[peer] != nil else { return false }
        // An explicit app selection can differ from the front window. Never
        // map that window's pointer coordinates into another device.
        switch windowFocus {
        case .simulator(let udid): return activeSimulatorUDID == udid
        case .android: return isActiveAgentAndroid && selectedPeer.map(matchesFocus) == true
        case .unidentifiedSimulator, .none: return false
        }
    }

    func clearHoverMeasurement() {
        measurement.hoverID = nil
        lastMeasurementSummary = nil
        if canMeasureHover, let client { enqueue([.clearMeasure], on: client) }
    }

    /// Live hit-test + measurement + draw on the agent, in one round-trip.
    /// The agent resolves anchor + cursor-hit views, computes the overlay
    /// using fresh window-coord frames, draws it, and returns the summary
    /// for the header badge + the hovered view's id for the UI hoverID state.
    ///
    /// Chosen over a client-side approach because snapshot `windowFrame`
    /// data can be stale, and views like iOS 26's floating-bar passthrough
    /// container override `point(inside:with:)` in ways the snapshot can't
    /// represent.
    func liveMeasureHover(
        anchor: ObjectID,
        x: Double,
        y: Double,
        sceneID: ObjectID
    ) async -> (otherID: ObjectID?, summary: MeasurementSummary?) {
        guard canMeasureHover, let client else { return (nil, nil) }
        do {
            let response = try await client.send(.measureHover(
                anchorID: anchor, x: x, y: y, sceneID: sceneID))
            if case .measureHoverResult(let otherID, let summary) = response {
                return (otherID, summary)
            }
        } catch {
            // Silently drop — hover errors are cosmetic; next move will retry.
        }
        return (nil, nil)
    }

    func clearSelection() async {
        selectionRevision &+= 1
        state.selectedViewID = nil
        state.sourceLookup = .idle
        if let client { enqueue([.clearSelection], on: client) }
    }

    private var defaultsRequest = 0

    func listUserDefaults(suite: String? = nil) async {
        guard let client else { return }
        defaultsRequest += 1
        let request = defaultsRequest
        do {
            let response = try await client.send(.userDefaultsList(suite: suite))
            guard self.client === client, request == defaultsRequest else { return }
            guard case .userDefaults(let items) = response else { throw InspectorError.unavailable("Could not read preferences.") }
            state.userDefaults = items
            state.actionStatus = nil
        } catch {
            guard self.client === client, request == defaultsRequest else { return }
            state.actionStatus = ActionStatus(message: (error as? InspectorError)?.humanDescription ?? error.localizedDescription, isError: true)
        }
    }

    @discardableResult
    func setUserDefault(_ request: UserDefaultsSetRequest) async -> Bool {
        await changeDefault(.userDefaultsSet(request), suite: request.suite)
    }

    @discardableResult
    func deleteUserDefault(suite: String?, key: String) async -> Bool {
        await changeDefault(.userDefaultsDelete(suite: suite, key: key), suite: suite)
    }

    private func changeDefault(_ command: Command, suite: String?) async -> Bool {
        guard let client else { return false }
        do {
            guard case .ack = try await client.send(command) else { throw InspectorError.unavailable("Preference change was not confirmed.") }
            guard self.client === client else { return false }
            await listUserDefaults(suite: suite)
            return self.client === client
        } catch {
            guard self.client === client else { return false }
            state.actionStatus = ActionStatus(message: (error as? InspectorError)?.humanDescription ?? error.localizedDescription, isError: true)
            return false
        }
    }

    func openURL(_ url: URL) async -> (Bool, String?) {
        do {
            let response = try await client?.send(.openURL(url: url)) ?? .ack
            if case .urlResult(let success, let err) = response {
                return (success, err)
            }
        } catch {
            return (false, error.localizedDescription)
        }
        return (false, nil)
    }

    /// Schedule a measurement-overlay update after a short debounce. Cancels
    /// any in-flight update. Pass `other == nil` to clear the overlay.
    ///
    /// No-op when `pickModeActive` — the simulator-hover path
    /// (`liveMeasureHover`) already does hit-test + compute + draw on the
    /// agent with live frames, so double-running this would redraw using
    /// stale snapshot frames.
    func scheduleMeasurementUpdate(anchor: ObjectID?, other: ObjectID?) {
        guard inspectorVisible, !state.pickModeActive, let client else { return }
        pendingMeasurementTask?.cancel()
        pendingMeasurementTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(16))
            guard !Task.isCancelled, let self, self.inspectorVisible, self.client === client,
                  !self.state.pickModeActive else { return }
            self.performMeasurementUpdate(anchor: anchor, other: other)
        }
    }

    private func performMeasurementUpdate(anchor: ObjectID?, other: ObjectID?) {
        guard let client else {
            log.info("performMeasurementUpdate: no client")
            return
        }

        // No anchor or no "other" → clear everything.
        guard let anchor, let other else {
            log.info("performMeasurementUpdate: anchor=\(anchor.map(String.init) ?? "nil") other=\(other.map(String.init) ?? "nil") → clearMeasure")
            lastMeasurementSummary = nil
            enqueue([.clearMeasure], on: client)
            return
        }

        guard let anchorNode = state.findNode(id: anchor),
              let otherNode  = state.findNode(id: other) else {
            log.info("performMeasurementUpdate: findNode failed (anchor=\(anchor) other=\(other)) — snapshot stale?")
            lastMeasurementSummary = nil
            enqueue([.clearMeasure], on: client)
            return
        }

        let sharedWindow = state.containingWindowID(of: anchor)
            == state.containingWindowID(of: other)

        guard let overlay = FrameMeasurement.compute(
            anchor: anchorNode, other: otherNode, sharedWindow: sharedWindow)
        else {
            log.info("performMeasurementUpdate: FrameMeasurement.compute returned nil (anchor=\(anchor) other=\(other) sharedWindow=\(sharedWindow))")
            lastMeasurementSummary = sharedWindow
                ? nil  // NaN / zero-size / other degenerate — hide the badge
                : MeasurementSummary(kind: .crossWindow, horizontal: nil, vertical: nil)
            enqueue([.clearMeasure], on: client)
            return
        }
        let aFrame = (anchorNode.windowFrame ?? anchorNode.frame).cg
        let oFrame = (otherNode.windowFrame ?? otherNode.frame).cg
        log.notice("performMeasurementUpdate: anchor=\(anchor)(\(anchorNode.className, privacy: .public) wf=\(Int(aFrame.minX)),\(Int(aFrame.minY)),\(Int(aFrame.width))x\(Int(aFrame.height))) other=\(other)(\(otherNode.className, privacy: .public) wf=\(Int(oFrame.minX)),\(Int(oFrame.minY)),\(Int(oFrame.width))x\(Int(oFrame.height))) kind=\(String(describing: overlay.summary.kind), privacy: .public) → sending .measure")

        // sameView → header shows "same view", no on-simulator guides needed.
        if overlay.summary.kind == .sameView {
            lastMeasurementSummary = overlay.summary
            enqueue([.clearMeasure], on: client)
            return
        }

        lastMeasurementSummary = overlay.summary
        enqueue([.measure(overlay: overlay)], on: client)
    }

    // MARK: - Runtime features

    /// Simulator the active agent runs in, if it is a simulator app.
    var activeSimulatorUDID: String? {
        state.agent?.simulatorUDID ?? selectedPeer?.deviceUDID
    }

    /// The inspector is driving an Android app.
    var isActiveAgentAndroid: Bool {
        state.agent?.isAndroid ?? (client != nil && selectedPeer?.androidSerial != nil)
    }

    /// adb serial of the emulator or device the active Android app runs on.
    var activeAndroidSerial: String? {
        guard client != nil, isActiveAgentAndroid else { return nil }
        return selectedPeer?.androidSerial
            ?? state.activePeerID.flatMap { id in connections.peers.first { $0.id == id }?.androidSerial }
    }

    /// Localization + navigation state for the newly active agent.
    private func refreshRuntimeState() async {
        await refreshLocalizationState()
        await refreshNavigationState()
    }

    func refreshLocalizationState() async {
        guard let client else { return }
        if case .localization(let localization)? = try? await client.send(.localizationState),
           client === self.client {
            state.localization = localization
        }
    }

    /// `language == nil` restores the app's own language behaviour.
    func setLocalization(language: String?, layoutDirection: LayoutDirectionMode) async {
        guard let client, let peer = state.activePeerID else { return }
        guard await lab.reserve(peer) else {
            state.actionStatus = ActionStatus(message: "A language check is already running.", isError: true)
            return
        }
        defer { Task { await lab.release(peer) } }
        guard self.client === client else { return }
        let request = LocalizationOverrideRequest(
            language: language, layoutDirectionMode: layoutDirection, refreshUI: true
        )
        do {
            let response = try await client.send(.setLocalizationOverride(request))
            guard case .localization(let localization) = response, client === self.client else { return }
            state.localization = localization
            state.actionStatus = ActionStatus(message: Self.describe(localization), isError: false)
            log.notice("localization override: \(language ?? "system", privacy: .public)")
            await refreshHierarchy()
        } catch {
            state.actionStatus = ActionStatus(message: error.localizedDescription, isError: true)
        }
    }

    func refreshLocalizedUI() async {
        guard let client else { return }
        do {
            let response = try await client.send(.refreshLocalizedUI)
            guard case .localization(let localization) = response, client === self.client else { return }
            state.localization = localization
            state.actionStatus = ActionStatus(message: Self.describe(localization), isError: false)
            await refreshHierarchy()
        } catch {
            state.actionStatus = ActionStatus(message: error.localizedDescription, isError: true)
        }
    }

    private static func describe(_ localization: LocalizationState) -> String {
        let language = localization.activeOverride.map { code in
            localization.available.first { $0.code == code }?.displayName ?? code
        } ?? "System language"
        let actual = localization.isLayoutRightToLeft ? "RTL" : "LTR"
        var parts = [language, actual]
        if (localization.layoutDirectionMode == .rightToLeft && !localization.isLayoutRightToLeft)
            || (localization.layoutDirectionMode == .leftToRight && localization.isLayoutRightToLeft) {
            parts.append("Requested layout direction not applied")
        }
        guard let refresh = localization.lastRefresh else { return parts.joined(separator: " · ") }
        parts.append("\(refresh.updated) updated")
        if refresh.unresolved > 0 { parts.append("\(refresh.unresolved) not refreshable in place") }
        if refresh.ambiguous > 0 { parts.append("\(refresh.ambiguous) ambiguous") }
        return parts.joined(separator: " · ")
    }

    func refreshNavigationState() async {
        guard let client else { return }
        if case .navigationState(let navigation)? = try? await client.send(.navigationState),
           client === self.client, state.navigation != navigation {
            state.navigation = navigation
        }
    }

    func navigate(_ action: NavigationAction) async {
        guard let client else { return }
        do {
            let response = try await client.send(.navigate(action))
            guard case .navigationResult(let result) = response, client === self.client else { return }
            state.navigation = result.state
            log.notice("navigate \(action.rawValue, privacy: .public): performed=\(result.performed) \(result.message ?? "", privacy: .public)")
            if result.performed {
                state.actionStatus = nil
                // Let the transition settle, then show the new screen.
                try? await Task.sleep(for: .milliseconds(650))
                guard client === self.client else { return }
                await refreshNavigationState()
                await refreshHierarchy()
            } else {
                state.actionStatus = ActionStatus(message: result.message ?? "Not available.", isError: true)
            }
        } catch {
            state.actionStatus = ActionStatus(message: error.localizedDescription, isError: true)
        }
    }

    /// Resolve the selection to source and open the best answer in Xcode.
    /// When the same class maps to several files the choice is left to the
    /// user, in the header.
    func jumpToSource() async {
        guard let client, let id = state.selectedViewID else { return }
        if case .resolved(id, let lookup) = state.sourceLookup, let best = lookup.locations.first,
           !lookup.isAmbiguous {
            await openSource(best)
            return
        }
        state.sourceLookup = .resolving(id)
        do {
            let response = try await client.send(.resolveSource(objectID: id))
            guard case .sourceInfo(let info) = response else { throw WebSocketClient.ClientError.unexpectedResponse }
            let identifier = state.findNode(id: id)?.accessibilityIdentifier
            let original = await sourceNavigator.resolve(info)
            let lookup = await Task.detached {
                LiveSourcePatch.refine(original, identifier: identifier)
            }.value
            guard state.selectedViewID == id, client === self.client else { return }
            state.sourceLookup = .resolved(id, lookup)
            log.notice("source lookup for \(info.className, privacy: .public): \(lookup.locations.count) location(s)")
            if let best = lookup.locations.first, !lookup.isAmbiguous { await openSource(best) }
        } catch {
            guard state.selectedViewID == id else { return }
            state.sourceLookup = .resolved(id, SourceLookup(locations: [], note: error.localizedDescription))
        }
    }

    func openSource(_ location: SourceLocation) async {
        do {
            try await sourceNavigator.open(location)
        } catch {
            state.actionStatus = ActionStatus(message: error.localizedDescription, isError: true)
        }
    }

    func captureScreenshot(_ mode: VolyScreenshotManager.Mode, to destination: VolyScreenshotManager.Destination) async {
        let appName = state.agent?.processName ?? selectedPeer?.displayName
        do {
            let image: VolyScreenshotManager.Capture
            switch mode {
            case .fullSimulator where activeAndroidSerial != nil:
                // The emulator's display through adb; it comes as shown, already upright.
                guard let serial = activeAndroidSerial else { throw VolyScreenshotManager.CaptureError.noSimulator }
                let png = try await android.screenshot(serial: serial)
                let size = PNGSize.read(png)
                image = .init(png: png, pixelWidth: size?.width ?? 0, pixelHeight: size?.height ?? 0)
            case .fullSimulator:
                guard let udid = await resolveScreenshotSimulator() else {
                    throw VolyScreenshotManager.CaptureError.noSimulator
                }
                // The framebuffer is always device-upright; ask the app which
                // way its interface is turned so the saved image matches.
                var orientation = InterfaceOrientation.unknown
                if let client, activeSimulatorUDID == udid,
                   case .screenInfo(let info)? = try? await client.send(.screenInfo) {
                    orientation = info.orientation
                }
                image = try await screenshots.captureSimulator(udid: udid, orientation: orientation)
            case .application:
                guard let client else { throw WebSocketClient.ClientError.notConnected }
                guard case .screenshot(let shot) = try await client.send(.captureScreenshot(.application)) else {
                    throw WebSocketClient.ClientError.unexpectedResponse
                }
                image = .init(png: shot.png, pixelWidth: shot.pixelWidth, pixelHeight: shot.pixelHeight)
            case .selectedView:
                guard let client else { throw WebSocketClient.ClientError.notConnected }
                guard let id = state.selectedViewID else { throw VolyScreenshotManager.CaptureError.noSelection }
                guard case .screenshot(let shot) = try await client.send(.captureScreenshot(.view(id))) else {
                    throw WebSocketClient.ClientError.unexpectedResponse
                }
                image = .init(png: shot.png, pixelWidth: shot.pixelWidth, pixelHeight: shot.pixelHeight)
            }
            let subject = mode == .selectedView
                ? state.selectedViewID.flatMap { state.findNode(id: $0)?.className }
                : nil
            let message = try screenshots.deliver(image, mode: mode, appName: appName, subject: subject, to: destination)
            state.actionStatus = ActionStatus(message: message, isError: false)
            log.notice("screenshot \(String(describing: mode), privacy: .public): \(image.pixelWidth)x\(image.pixelHeight)")
        } catch {
            state.actionStatus = ActionStatus(message: error.localizedDescription, isError: true)
            log.error("screenshot \(String(describing: mode), privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func resolveScreenshotSimulator() async -> String? {
        if let udid = activeSimulatorUDID { return udid }
        return try? await SimInventory().listDevices(bootedOnly: true).first?.udid
    }

    // MARK: - AI agent access

    /// Look for agents now rather than at the next poll.
    func refreshDiscovery() async {
        // MCP discovery must not wait for navigation state from the UI's app.
        await pollPortFiles()
    }

    /// Only a handshaken connection to the exact simctl process counts. Reuse
    /// the pool because another connection would evict the UI's own session.
    private func confirmAgent(for launch: SimctlLauncher.LaunchResult, capture: Bool) async throws -> Bool {
        func target() -> ConnectionManager.Peer? {
            connections.peers.first {
                $0.deviceUDID == launch.deviceUDID && $0.pid == launch.pid &&
                    $0.bundleIdentifier == launch.bundleIdentifier && $0.token?.isEmpty == false
            }
        }
        if target() == nil {
            // Avoid spawning simctl for every poll while the app starts.
            guard portFileWatcher.scan(deviceUDIDs: [launch.deviceUDID]).contains(where: {
                $0.pid == launch.pid && $0.bundleIdentifier == launch.bundleIdentifier
            }) else { return false }
            await refreshDiscovery()
        }
        guard let peer = target() else { return false }
        await connectInBackground(peer)
        try Task.checkCancellation()
        guard let client = clients[peer.id], let agent = await client.agent else { return false }
        try launch.validate(agent)
        if capture {
            let response = try await client.send(SimctlLauncher.LaunchResult.captureProbe)
            try launch.validateCapture(response)
        }
        return clients[peer.id] === client
    }

    /// Send a command to any discovered app, connecting to it first if
    /// needed. Unlike the inspector's own operations this doesn't change
    /// which app the window is showing.
    func send(_ command: Command, toPeer peerID: String) async throws -> Response {
        if clients[peerID] == nil, let peer = connections.peers.first(where: { $0.id == peerID }) {
            await connectInBackground(peer)
            // Another attempt was already under way: give it a moment.
            for _ in 0..<30 where clients[peerID] == nil && connectingPeerIDs.contains(peerID) {
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        guard let client = clients[peerID] else { throw WebSocketClient.ClientError.notConnected }
        return try await client.send(command)
    }

    /// Something other than the inspector changed the app: show its
    /// current state if it is the one on screen.
    func reloadAfterExternalChange(peerID: String) async {
        guard peerID == state.activePeerID else { return }
        await refreshHierarchy()
        if let id = state.selectedViewID {
            await loadProperties(for: id)
            await loadConstraints(for: id)
        }
        await refreshRuntimeState()
    }

    /// Select a view on someone else's behalf, switching the inspector to
    /// its app first.
    func select(_ id: ObjectID, inPeer peerID: String) async throws {
        let revision = pickRevision
        if state.activePeerID != peerID {
            guard let peer = connections.peers.first(where: { $0.id == peerID }) else {
                throw WebSocketClient.ClientError.notConnected
            }
            await connect(to: peer)
            guard state.activePeerID == peerID else { throw WebSocketClient.ClientError.notConnected }
        }
        // MCP select_view can deliberately highlight even while hidden,
        // but a request begun before hide must not repaint afterwards.
        guard pickRevision == revision else { throw CancellationError() }
        await select(id, explicitRequest: true)
    }

    // MARK: - Events

    private func pumpEvents(client: WebSocketClient, peerID: String) {
        Task { @MainActor [weak self] in
            log.info("pumpEvents: started for \(peerID, privacy: .public)")
            for await incoming in client.events {
                guard let self else { return }
                guard self.clients[peerID] === client else { continue }
                let event = incoming.event
                switch event {
                case .selectionChanged, .hoverTarget:
                    guard let entry = incoming.pickSession, self.pickingPeers[peerID] == entry else { continue }
                default: break
                }
                if client !== self.client {
                    // A background app only speaks up for one thing: the user
                    // picked a view in it. That means "inspect this app now".
                    guard case .selectionChanged(let id) = event else { continue }
                    await self.switchActive(to: client, peerID: peerID)
                    if client === self.client, incoming.pickSession == self.pickingPeers[peerID] {
                        await self.select(id)
                    }
                    continue
                }
                log.notice("event received: \(String(describing: event), privacy: .public)")
                switch event {
                case .selectionChanged(let id):
                    if self.state.selectedViewID == id {
                        await self.clearSelection()
                    } else {
                        await self.select(id)
                    }
                case .hierarchyChanged:
                    await self.refreshHierarchy()
                case .viewInvalidated(let id):
                    await self.loadSubtree(for: id)
                case .connectionWarning(let message):
                    self.lastError = message
                case .hoverTarget(let id):
                    guard self.canMeasureHover else { continue }
                    self.measurement.hoverID = id
                }
            }
            log.info("pumpEvents: stream ended for \(peerID, privacy: .public)")
            // The stream ends when the connection closes (app terminated,
            // relaunched, or simulator shut down).
            guard let self else { return }
            if self.clients[peerID] === client {
                self.clients[peerID] = nil
                self.peerDevices[peerID] = nil
                self.pickingPeers[peerID] = nil
                await self.forgetEdits(peerID)
            }
            self.state.connectedPeerIDs = Set(self.clients.keys)
            guard client === self.client else { return }
            self.connectionRevision &+= 1
            self.invalidateMeasurements()
            self.client = nil
            self.state.connectionStatus = .disconnected
            self.state.resetForNewAgent()
            self.state.activePeerID = nil
            self.reconcilePicking()
            self.hasAutoConnected = false
            self.lastError = nil
            // A new peer may have already been announced while we were still
            // connected (race: new app's port file appears before the old
            // connection's TCP reset arrives). In that case onPeerAppeared
            // won't re-fire, so reach into the current peer list and pick up
            // whatever's there — preferring a relaunch of the same app.
            if self.autoConnectEnabled {
                let previous = self.selectedPeer
                let peers = self.connections.peers.filter { $0.id != peerID && self.canAutoSelect($0) }
                let next = peers.first {
                    $0.bundleIdentifier != nil && $0.bundleIdentifier == previous?.bundleIdentifier
                        && $0.deviceUDID == previous?.deviceUDID
                } ?? peers.first
                if let next {
                    self.hasAutoConnected = true
                    log.notice("pumpEvents: reconnecting to known peer \(next.displayName, privacy: .public)")
                    Task { [weak self] in
                        await self?.connect(to: next, automatically: true)
                    }
                }
            }
        }
    }
}
