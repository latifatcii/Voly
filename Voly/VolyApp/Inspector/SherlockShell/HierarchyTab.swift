import SwiftUI
import VolyHost

/// Contents of the Simulators tab: booted simulators, their integration
/// switch, the apps running in them, and manual connect.
struct SimulatorsTab: View {
    @Bindable var session: InspectorSession
    @State private var tryingSample = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if tryingSample {
                    InspectorSampleView { tryingSample = false }
                } else {
                    SessionErrorLabel(session: session)
                    if session.state.connectionStatus == .disconnected {
                        SampleEntry { tryingSample = true }
                    }
                    PeerListView(session: session)
                    if session.state.connectionStatus != .disconnected {
                        SampleEntry { tryingSample = true }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Contents of the View Tree tab: the view hierarchy of the app being
/// inspected.
struct HierarchyTab: View {
    @Bindable var session: InspectorSession
    @Bindable var measurement: MeasurementPane
    /// Jump to the Simulators tab, offered when there is nothing to show here.
    let onShowSimulators: () -> Void

    private var connectionTip: String {
        if !session.connections.peers.isEmpty {
            return "Select a running app in Simulators to inspect its views."
        }
        let simulators = session.simulators.simulators
        let devices = session.android.snapshot.devices
        if let app = simulators.flatMap(\.runningApps).first(where: \.instrumentsOnNextLaunch) {
            return "\(app.bundleIdentifier) started before Voly. Relaunch it from Simulators to load the inspector."
        }
        for app in devices.flatMap(\.apps) {
            switch app.state {
            case .notDebuggable:
                return "Run a debuggable Android build of \(app.package) to inspect it."
            case .excluded:
                return "\(app.package) is excluded. Open its menu in Simulators to include it."
            case .failed:
                return "Voly could not attach to \(app.package). Open Simulators to review the error and retry."
            case .inspectable:
                return "Connecting to \(app.package)…"
            }
        }
        if !devices.isEmpty && devices.allSatisfy({ !$0.isIntegrationEnabled }) {
            return "Turn on Inspect apps for your Android device in Simulators, then launch a debug build."
        }
        if simulators.isEmpty && devices.isEmpty {
            return "Boot an iOS simulator or Android emulator, then run your app. Android requires a debug build."
        }
        return "Open Simulators to check runtime integration, then launch your iOS app or Android debug build."
    }

    var body: some View {
        VStack(spacing: 0) {
            SessionErrorLabel(session: session)
            if session.state.connectionStatus == .disconnected {
                VolyEmptyState(
                    symbol: "rectangle.3.group",
                    title: "No app connected",
                    message: connectionTip,
                    actionTitle: "Show Simulators",
                    action: onShowSimulators
                )
            } else {
                if session.state.connectionStatus == .connected {
                    AuditPanel(session: session, measurement: measurement).id(session.state.activePeerID)
                }
                HierarchyBrowser(session: session, measurement: measurement)
            }
        }
    }
}

/// The session's latest error, shown wherever the user is likely to be
/// looking when it happens.
private struct SessionErrorLabel: View {
    @Bindable var session: InspectorSession

    var body: some View {
        if let error = session.lastError {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "exclamationmark.triangle")
                Text(error)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                Spacer(minLength: 0)
            }
            .font(.system(size: 10.5))
            .foregroundStyle(VolyTheme.warning)
            .padding(.horizontal, VolyTheme.gutter + 2)
            .padding(.vertical, 7)
            .background(VolyTheme.warning.opacity(0.08))
        }
    }
}
