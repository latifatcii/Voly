import AppKit
import VolyCodables
import VolyProtocol
import VolyHost
import VolyModels

private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ reason: String) { description = reason }
}

private func report(_ message: String) {
    FileHandle.standardOutput.write(Data((message + "\n").utf8))
}

@main
private enum InspectorFocus {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                let test = try FocusTest()
                do {
                    try await test.run()
                } catch {
                    report("FAIL \(error) \(test.status)")
                    await test.cleanup()
                    exit(1)
                }
                await test.cleanup()
                report("DONE")
                exit(0)
            } catch {
                report("FAIL \(error)")
                exit(2)
            }
        }
        app.run()
    }
}

private final class FocusTest {
    static let bundle = "local.voly.EarlyNetwork"
    let devices: [String]
    let session: InspectorSession
    let interactive: Bool
    let realWindows: Bool
    var focused: String?
    private var probes: [String: Command] = [:]
    lazy var coordinator: AppCoordinator = {
        if realWindows { return AppCoordinator(session: session) }
        return AppCoordinator(session: session, focusProvider: { [weak self] _ in self?.focused })
    }()

    init() throws {
        let args = Set(CommandLine.arguments.dropFirst())
        interactive = args.contains("--interactive")
        realWindows = args.contains("--real-windows")
        guard args.isSubset(of: ["--interactive", "--real-windows"]), !realWindows || interactive else {
            throw Failure("Usage: run.sh [--interactive [--real-windows]]")
        }
        let env = ProcessInfo.processInfo.environment
        let ids = (env["VOLY_SCRIPTED_SIMULATORS"] ?? "").components(separatedBy: ",")
        let support = VolyInjectionCoordinator.defaultSupportDirectory
        guard ids.count == 2, ids[0] != ids[1], ids.allSatisfy({ UUID(uuidString: $0)?.uuidString == $0 }),
              ScriptedRun.simulators == Set(ids), ScriptedRun.testApps == [Self.bundle],
              env["VOLY_SCRIPTED_APPS"] == Self.bundle, env["VOLY_DIAGNOSTICS_TESTS"] != "1",
              support.lastPathComponent.hasPrefix("voly-focus."),
              try FileManager.default.contentsOfDirectory(atPath: support.path).isEmpty
        else { throw Failure("Use run.sh with two fixture UDIDs and VOLY_SCRIPTED_APPS=\(Self.bundle)") }
        devices = ids
        focused = ids[0]

        // showInspector refreshes the inventory even without coordinator.start().
        // Keep both its bridge state and integration preferences isolated.
        UserDefaults.standard.removeVolatileDomain(forName: UserDefaults.argumentDomain)
        UserDefaults.standard.setVolatileDomain([
            IntegrationPreference.allSimulatorsKey: false,
            IntegrationPreference.enabledKey: [String]()
        ], forName: UserDefaults.argumentDomain)
        session = InspectorSession()
        guard !session.simulators.preference.allSimulators, session.simulators.preference.enabled.isEmpty
        else { throw Failure("Integration must stay disabled") }
    }

    var panel: NSPanel? {
        NSApp.windows.compactMap { $0 as? NSPanel }.first { $0.title == "Voly" }
    }

    var status: String {
        let active = devices.firstIndex { $0 == session.state.agent?.simulatorUDID }.map { $0 == 0 ? "A" : "B" } ?? "-"
        return "active=\(active) peers=\(session.state.connectedPeerIDs.count) visible=\(panel?.isVisible == true) " +
            "pick=\(session.state.pickModeActive) selected=\(session.state.selectedViewID != nil) " +
            "hover=\(session.measurement.hoverID != nil) summary=\(session.lastMeasurementSummary != nil)"
    }

    func wait(_ description: String, for check: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !check() {
            guard ContinuousClock.now < deadline else { throw Failure("Timeout waiting for \(description)") }
            try await Task.sleep(for: .milliseconds(40))
        }
    }

    func run() async throws {
        try await wait("both fixture agents") {
            let peers = session.connections.peers.filter { session.state.connectedPeerIDs.contains($0.id) }
            return peers.count == 2 && peers.allSatisfy { $0.bundleIdentifier == Self.bundle }
                && Set(peers.compactMap(\.deviceUDID)) == Set(devices)
        }
        // Start on B so an opening focus of A has to beat the cached peer
        // even when both agents have the same process and bundle names.
        guard let initial = session.connections.peers.first(where: { $0.deviceUDID == devices[1] }) else {
            throw Failure("Missing B")
        }
        await session.connect(to: initial)
        guard session.state.activePeerID == initial.id else { throw Failure("Could not preselect B") }
        report("PRESELECT \(status)")
        // No AppCoordinator.start(), system shortcuts, injection or MCP server.
        coordinator.showInspector()
        if !realWindows { try await expectFocus(0) }
        report("READY \(status)")
        if interactive { try await drive() }
        else { try await regression() }
    }

    func expectFocus(_ index: Int) async throws {
        try await wait("ready inspector on \(index == 0 ? "A" : "B")") {
            panel?.isVisible == true && session.state.pickModeActive && session.state.connectionStatus == .connected
                && session.state.agent?.simulatorUDID == devices[index]
                && session.state.agent?.bundleIdentifier == Self.bundle
                && session.state.hierarchy?.scenes.first?.windowsInline.isEmpty == false
        }
    }

    func commandE() throws {
        guard let panel, panel.isVisible,
              let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, characters: "e", charactersIgnoringModifiers: "e", isARepeat: false, keyCode: 14),
              panel.performKeyEquivalent(with: event), !panel.isVisible else {
            throw Failure("The panel did not consume ⌘E and hide")
        }
    }

    func closeButton() throws {
        guard let panel, panel.isVisible, let button = panel.standardWindowButton(.closeButton) else {
            throw Failure("Missing close button")
        }
        button.performClick(nil)
    }

    func expectClean(_ label: String, hidden: Bool) async throws {
        // Also sample after the next focus poll and SwiftUI observation pass.
        try await Task.sleep(for: .milliseconds(650))
        guard let panel, panel.isVisible != hidden, session.state.pickModeActive != hidden,
              session.state.selectedViewID == nil, session.measurement.effectiveOtherID == nil,
              session.lastMeasurementSummary == nil, session.state.connectedPeerIDs.count == 2
        else { throw Failure("Stale state after \(label)") }
        // A false panel flag alone is not proof. Reuse a live measurement
        // that previously succeeded on this exact process and scene.
        for (peer, probe) in probes where hidden || peer != session.state.activePeerID {
            try await verifyRelease(peer, probe)
        }
        report("PASS \(label) \(status)")
    }

    func verifyRelease(_ peer: String, _ probe: Command) async throws {
        let response = try await session.send(probe, toPeer: peer)
        guard case .measureHoverResult(nil, nil) = response else {
            throw Failure("An inactive agent still accepted live hover")
        }
    }

    func selectAndMeasure() async throws {
        func find(_ name: String, in nodes: [ViewNode]) -> ViewNode? {
            for node in nodes {
                if node.accessibilityIdentifier == name { return node }
                if let child = find(name, in: node.childrenInline ?? []) { return child }
            }
            return nil
        }
        guard let scene = session.state.hierarchy?.scenes.first,
              let button = find("request-orders", in: scene.windowsInline),
              let target = find("post-orders", in: scene.windowsInline)?.windowFrame?.cg
        else { throw Failure("Missing fixture buttons") }
        await session.select(button.id)
        try await Task.sleep(for: .milliseconds(100))
        guard session.state.selectedViewID == button.id else { throw Failure("Selection failed") }
        if !session.state.pickModeActive { return }
        // Use the live agent hit test without moving the user's pointer.
        let result = await session.liveMeasureHover(anchor: button.id, x: target.midX, y: target.midY, sceneID: scene.id)
        guard let hit = result.otherID, hit != button.id, let summary = result.summary else {
            throw Failure("Missing live measurement between fixture buttons")
        }
        guard let peer = session.state.activePeerID else { throw Failure("Agent disappeared") }
        probes[peer] = .measureHover(anchorID: button.id, x: target.midX, y: target.midY, sceneID: scene.id)
        session.measurement.hoverID = hit
        session.lastMeasurementSummary = summary
    }

    func regression() async throws {
        for index in [1, 0] {
            try await selectAndMeasure()
            focused = devices[index]
            try await expectFocus(index)
            try await expectClean(index == 1 ? "A→B" : "B→A", hidden: false)
        }
        // Explicit selection and a background read must not be overwritten
        // by polling the same focus, or measure the wrong screen.
        guard let other = session.connections.peers.first(where: { $0.deviceUDID == devices[1] }),
              let original = session.state.activePeerID else { throw Failure("Missing peers") }
        await session.connect(to: other)
        _ = try await session.send(.getHierarchy, toPeer: original)
        try await expectFocus(1)
        try await expectClean("manual choice survives a background read", hidden: false)
        guard !session.canMeasureHover else { throw Failure("Cross-device hover") }
        focused = nil
        try await wait("ambiguous window") { session.needsDeviceSelection }
        for (peer, probe) in probes { try await verifyRelease(peer, probe) }
        report("PASS unidentified window releases both agents")
        focused = devices[0]
        try await expectFocus(0)
        try await selectAndMeasure()
        try commandE()
        try await expectClean("⌘E", hidden: true)
        for _ in 0..<5 {
            coordinator.toggleInspector()
            try commandE()
        }
        try await expectClean("five immediate open/close cycles", hidden: true)
        focused = devices[1]
        coordinator.toggleInspector()
        try await expectFocus(1)
        try await selectAndMeasure()
        try closeButton()
        try await expectClean("reopen on B and click close", hidden: true)
        coordinator.toggleInspector()
        try await expectFocus(1)
        await session.exitPickMode()
        try await selectAndMeasure()
        guard !session.state.pickModeActive else { throw Failure("Pick unexpectedly on") }
        // Recreate the old host/agent divergence. The host thinks picking
        // is off while both receivers still own a greedy pick window.
        guard probes.count == 2 else { throw Failure("Both peers must be probed") }
        for (peer, probe) in probes {
            _ = try await session.send(.enterPickMode, toPeer: peer)
            guard case .measureHoverResult(.some, .some) = try await session.send(probe, toPeer: peer)
            else { throw Failure("Could not reproduce stale remote picker") }
        }
        try commandE()
        try await expectClean("⌘E with selection and picking off", hidden: true)
    }

    func drive() async throws {
        report("Commands: A B toggle status close select pickoff quit")
        while let input = await Task.detached(operation: { readLine() }).value {
            switch input.lowercased() {
            case "a", "b":
                guard !realWindows else { report("Change focus in Device Hub"); continue }
                focused = devices[input.lowercased() == "a" ? 0 : 1]
            case "toggle":
                if panel?.isVisible == true { try commandE() }
                else { coordinator.toggleInspector() }
            case "close": try closeButton()
            case "select": try await selectAndMeasure()
            case "pickoff": await session.exitPickMode()
            case "status": break
            case "quit": return
            default: report("Unknown command"); continue
            }
            try await Task.sleep(for: .milliseconds(650))
            report(status)
        }
    }

    func cleanup() async {
        if panel?.isVisible == true { coordinator.hideInspector() }
        await session.exitPickMode()
        await session.disconnect()
    }
}
