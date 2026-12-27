import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VolyHost
import VolyModels
import VolyProtocol

/// Manual device changes use the same validation, process locks and device
/// identification as automated checks. The active peer supplies the target.
struct DeviceControlPanel: View {
    @Bindable var session: InspectorSession
    @State private var tab = Tab.display
    @State private var size = "large"
    @State private var service = "location"
    @State private var permission = "grant"
    @State private var payload = """
    {
      "aps": {
        "alert": { "title": "Voly", "body": "Your order is ready." }
      }
    }
    """
    @State private var arguments = ""
    @State private var latitude = ""
    @State private var longitude = ""
    @State private var route: JSONValue?
    @State private var routeName = ""
    @State private var distance = 0.0
    @State private var speed = 12.0
    @State private var seconds = 10
    @State private var recordingDisplay = "auto"
    @State private var customDisplay = ""
    @State private var pending: Action?
    @State private var operation: Task<Void, Never>?
    @State private var action = ""
    @State private var message = ""
    @State private var failed = false
    @State private var movie: URL?

    private enum Tab: String, CaseIterable {
        case display = "Display", location = "Location", app = "App", capture = "Record"
    }

    private struct Action: Identifiable {
        let id = UUID()
        let peer: String
        let title: String
        let reason: String
        let fields: [String: JSONValue]
    }

    private var android: Bool { session.isActiveAgentAndroid }
    private var bundle: String { session.state.agent?.bundleIdentifier ?? "Selected app" }
    private var peer: String? { session.state.activePeerID }
    private var available: Bool {
        guard let target = session.connections.peers.first(where: { $0.id == peer }) else { return false }
        if let serial = target.androidSerial { return AndroidDevicePolicy.isEmulator(serial) }
        return target.deviceUDID.flatMap(UUID.init(uuidString:)) != nil
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 13) {
                if available {
                    HStack(spacing: 7) {
                        Image(systemName: android ? "iphone.gen3" : "iphone")
                        Text(bundle).font(VolyTheme.code()).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 2)
                        VolyChip(text: android ? "Emulator" : "Simulator")
                    }
                    Picker("Device controls", selection: $tab) {
                        ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented)
                    feedback
                    Group {
                        switch tab {
                        case .display: display
                        case .location: locations
                        case .app: appControls
                        case .capture: recording
                        }
                    }.disabled(operation != nil)
                } else {
                    VolyEmptyState(symbol: "iphone", title: "Select a simulated device",
                        message: "Connect an app running on an iOS Simulator or Android Emulator to use these controls.")
                    feedback
                }
            }
            .padding(VolyTheme.gutter)
        }
        .buttonStyle(VolyTextButtonStyle())
        .controlSize(.small)
        .font(VolyTheme.small)
        .onChange(of: peer) {
            pending = nil
            arguments = ""
            service = "location"
            permission = "grant"
            route = nil
            latitude = ""
            longitude = ""
            recordingDisplay = "auto"
            customDisplay = ""
            movie = nil
            if operation == nil { message = "" }
        }
        .alert(item: $pending) { item in
            Alert(title: Text(item.title), message: Text(item.reason),
                  primaryButton: .default(Text("Continue")) { run(item) }, secondaryButton: .cancel())
        }
    }

    @ViewBuilder private var feedback: some View {
        if operation != nil {
            HStack {
                ProgressView().controlSize(.small)
                Text(action == "record" ? "Recording for \(seconds) seconds…" : action == "route" ? "Sending route…" : "Applying change…")
                Spacer()
                if action == "route" && android {
                    Button("Stop") { operation?.cancel() }
                }
            }.volyCard()
        } else if !message.isEmpty {
            HStack(alignment: .top) {
                Image(systemName: failed ? "exclamationmark.triangle" : "checkmark.circle")
                    .foregroundStyle(failed ? VolyTheme.warning : VolyTheme.ok)
                Text(message).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                Spacer(minLength: 2)
                Button { message = "" } label: { Label("Dismiss", systemImage: "xmark") }.buttonStyle(VolyIconButtonStyle())
            }.volyCard()
        }
    }

    @ViewBuilder private var display: some View {
        VolySection("Appearance") {
            VStack(alignment: .leading, spacing: 11) {
                VolyRow(label: "Theme", labelWidth: 72) {
                    HStack {
                        Button { apply("appearance", value: "light") } label: { Label("Light", systemImage: "sun.max") }
                        Button { apply("appearance", value: "dark") } label: { Label("Dark", systemImage: "moon") }
                    }
                }
                VolyRow(label: "Text size", labelWidth: 72) {
                    HStack {
                        Picker("Text size", selection: $size) {
                            ForEach(DevicePresets.textSizes, id: \.self) {
                                Text(DevicePresets.textSizeLabel($0, android: android)).tag($0)
                            }
                        }.labelsHidden()
                        Button("Apply") { apply("size", value: size) }
                    }
                }
                if !android {
                    VolyRow(label: "Contrast", labelWidth: 72) {
                        HStack {
                            Button("Normal") { apply("contrast", value: "normal") }
                            Button("High") { apply("contrast", value: "high") }
                        }
                    }
                }
                Divider()
                Text("Changes stay active across apps. Use the UI test matrix in Lab for temporary variations and automatic restore.")
                    .foregroundStyle(VolyTheme.dim)
            }.volyCard()
        }
        if !android {
            VolySection("Status bar") {
                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 7) {
                        Text("9:41").font(VolyTheme.body.bold())
                        Spacer()
                        Image(systemName: "cellularbars")
                        Image(systemName: "wifi")
                        Image(systemName: "battery.100percent")
                    }.volyField().accessibilityLabel("9:41, full signal and battery")
                    HStack {
                        Button("Apply preset") { apply("status_bar", value: "clean") }
                        Button("Clear overrides") { apply("status_bar", value: "clear") }
                    }
                }.volyCard()
            }
        }
    }

    private var coordinate: (Double, Double)? {
        guard let lat = Double(latitude), let lon = Double(longitude), (-90...90).contains(lat), (-180...180).contains(lon) else { return nil }
        return (lat, lon)
    }

    @ViewBuilder private var locations: some View {
        VolySection("Simulated location") {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    VolyTextField("Latitude", text: $latitude).accessibilityLabel("Latitude")
                    VolyTextField("Longitude", text: $longitude).accessibilityLabel("Longitude")
                }
                HStack {
                    Menu("Places") {
                        Button("Istanbul") { latitude = "41.0082"; longitude = "28.9784" }
                        Button("London") { latitude = "51.5072"; longitude = "-0.1276" }
                        Button("San Francisco") { latitude = "37.7749"; longitude = "-122.4194" }
                    }.fixedSize()
                    Spacer()
                    Button("Set location") {
                        if let (lat, lon) = coordinate { apply("location", ["latitude": .double(lat), "longitude": .double(lon)]) }
                    }.disabled(coordinate == nil)
                    if !android { Button("Clear") { apply("clear_location") } }
                }
                Text("Use decimal coordinates. The new location applies to every app on this device.")
                    .foregroundStyle(VolyTheme.dim)
            }.volyCard()
        }
        VolySection("Route playback") {
            VStack(alignment: .leading, spacing: 9) {
                let duration = distance / speed
                let tooLong = android && duration > 60
                HStack {
                    Button("Import GPX…") { loadFile(gpx: true) }
                    if let points = route?.arrayValue {
                        Text(routeName).lineLimit(1).truncationMode(.middle)
                        VolyChip(text: "\(points.count) points", color: VolyTheme.selection)
                    }
                }
                if route != nil {
                    HStack {
                        Text("\(distance / 1000, specifier: "%.2f") km · \(Int(ceil(duration))) s")
                            .monospacedDigit().foregroundStyle(tooLong ? VolyTheme.warning : VolyTheme.dim)
                        if tooLong { Text("Choose a faster speed or shorter route.").foregroundStyle(VolyTheme.warning) }
                    }
                }
                HStack {
                    Text("Speed")
                    Slider(value: $speed, in: 0.5...100, step: 0.5).accessibilityLabel("Speed in meters per second")
                    Text("\(speed, specifier: "%.1f") m/s").monospacedDigit()
                }
                HStack {
                    Button("Start route") {
                        if let route { apply("route", ["points": route, "speed": .double(speed)]) }
                    }.disabled(route == nil || tooLong)
                    if !android { Button("Stop & clear") { apply("clear_location") } }
                }
                Text(android ? "Up to 60 seconds. The last position stays active after playback." :
                     "Import a GPX track with 2–500 points. Playback continues on the simulator after closing this panel.")
                    .foregroundStyle(VolyTheme.dim)
            }.volyCard()
        }
    }

    @ViewBuilder private var appControls: some View {
        VolySection("App permission") {
            VStack(alignment: .leading, spacing: 9) {
                Picker("Permission", selection: $service) {
                    ForEach(DevicePresets.permissions(android: android), id: \.self) { key in
                        Text(permissionLabel(key)).tag(key)
                    }
                }.labelsHidden()
                HStack {
                    Picker("Action", selection: $permission) {
                        Text("Grant").tag("grant")
                        Text("Revoke").tag("revoke")
                        if !android { Text("Reset").tag("reset") }
                    }.pickerStyle(.segmented).labelsHidden()
                    Button("Apply…") {
                        apply("permission", ["service": .string(service)], value: permission, confirm: "Change permission?",
                              reason: "\(permission.capitalized) \(permissionLabel(service)) access for \(bundle). The operating system may close this app.")
                    }
                }
            }.volyCard()
        }
        if !android {
            VolySection("Simulated push notification") {
                VStack(alignment: .leading, spacing: 8) {
                    editor($payload, name: "APNs payload", height: 88)
                    HStack {
                        Button("Load .apns…") { loadFile(gpx: false) }
                        Spacer()
                        Text("\(payload.utf8.count) B").foregroundStyle(VolyTheme.dim)
                        Button("Send push") {
                            do { apply("push", ["payload": try .parse(Data(payload.utf8))]) }
                            catch { fail("Use valid JSON with an aps dictionary.") }
                        }
                    }
                }.volyCard()
            }
        }
        VolySection(android ? "Launch extras" : "Launch arguments") {
            VStack(alignment: .leading, spacing: 8) {
                Text(android ? "One key=value string extra per line. Avoid spaces." : "One argument per line. Put a flag and its value on separate lines.")
                    .foregroundStyle(VolyTheme.dim)
                editor($arguments, name: "Launch arguments", height: 62)
                Button("Relaunch app…") {
                    let list = arguments.split(whereSeparator: \.isNewline).map { JSONValue.string(String($0)) }
                    apply("launch", ["arguments": .array(list)], confirm: "Relaunch \(bundle)?",
                          reason: "This ends the current debug session and discards unsaved state.")
                }
            }.volyCard()
        }
    }

    private func permissionLabel(_ key: String) -> String {
        if android {
            switch key {
            case "location": return "Approximate location"
            case "contacts": return "Read contacts"
            case "calendar": return "Read calendar"
            default: break
            }
        }
        return key.replacingOccurrences(of: "-", with: " ").capitalized
    }

    private var recording: some View {
        let selected = android && recordingDisplay == "auto" ? "primary" : recordingDisplay
        let target = selected == "custom" ? customDisplay.trimmingCharacters(in: .whitespacesAndNewlines) : selected
        return VolySection("Record display") {
            VStack(alignment: .leading, spacing: 10) {
                Picker("Screen", selection: $recordingDisplay) {
                    if android {
                        Text("Primary").tag("auto")
                    } else {
                        Text("Auto · App screen").tag("auto")
                        Text("Primary · Duo outer screen").tag("primary")
                        Text("iPhone Duo · Inner screen").tag("primary-1")
                        Text("External").tag("external")
                    }
                    Text(android ? "Physical display ID…" : "Screen name or ID…").tag("custom")
                }
                if !android && recordingDisplay == "primary-1" {
                    Text("Unfold iPhone Duo before recording its inner screen.").foregroundStyle(VolyTheme.dim)
                }
                if recordingDisplay == "custom" {
                    TextField(android ? "Decimal physical display ID" : "Screen name, ID or UUID", text: $customDisplay)
                        .textFieldStyle(.plain).volyField()
                }
                HStack {
                    Stepper("Duration · \(seconds) s", value: $seconds, in: 1...60)
                    Spacer()
                    Button { apply("record", ["seconds": .int(Int64(seconds)), "display": .string(target)],
                                   confirm: target == "auto" ? "Record the app’s display for \(seconds) seconds?" : "Record display \(target) for \(seconds) seconds?",
                                   reason: "All apps and notifications on this screen will be visible. Voly saves the unmasked video to Movies/Voly.") }
                    label: { Label("Record…", systemImage: "record.circle") }
                    .disabled(target.isEmpty || target.utf8.count > 64)
                }
                Text("1–60 seconds without audio. Hide sensitive content before you start.")
                    .foregroundStyle(VolyTheme.dim)
                if let movie {
                    Divider()
                    Text(movie.lastPathComponent).font(VolyTheme.code(10)).lineLimit(1).truncationMode(.middle)
                    HStack {
                        Button("Play video") { NSWorkspace.shared.open(movie) }
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([movie]) }
                    }
                }
            }.volyCard()
        }
    }

    private func editor(_ text: Binding<String>, name: String, height: CGFloat) -> some View {
        TextEditor(text: text).font(VolyTheme.code(11)).scrollContentBackground(.hidden)
            .frame(height: height).volyField().accessibilityLabel(name)
    }

    private func loadFile(gpx: Bool) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = gpx ? [UTType(filenameExtension: "gpx") ?? .xml] :
            [.json, UTType(filenameExtension: "apns") ?? .data]
        let owner = peer
        guard panel.runModal() == .OK, let url = panel.url, peer == owner else { return }
        if gpx { route = nil } else { payload = "" }
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= 1_048_576 else { fail("Choose a file up to 1 MB."); return }
            let data = try Data(contentsOf: url)
            if gpx {
                let points = try DeviceRoute.waypoints(gpx: data)
                distance = try DeviceRoute.distanceInMeters(points: points)
                route = points
                routeName = url.lastPathComponent
            } else {
                let object = try JSONValue.parse(data)
                guard object["aps"]?.objectValue != nil else { fail("This file has no aps dictionary."); return }
                payload = String(decoding: data, as: UTF8.self)
            }
            message = ""
        } catch { fail(error.localizedDescription) }
    }

    private func apply(_ name: String, _ input: [String: JSONValue] = [:], value: String? = nil,
                       confirm: String? = nil, reason: String = "") {
        guard let peer else { return }
        var fields = input
        fields["action"] = .string(name)
        fields["value"] = value.map(JSONValue.string)
        let item = Action(peer: peer, title: confirm ?? name, reason: reason, fields: fields)
        if confirm != nil { pending = item } else { run(item) }
    }

    private func fail(_ detail: String) {
        failed = true
        message = detail
    }

    private func run(_ item: Action) {
        guard operation == nil, item.peer == peer else { return }
        message = ""
        failed = false
        action = item.fields["action"]?.stringValue ?? ""
        operation = Task {
            defer { operation = nil }
            guard item.peer == peer else { return }
            do {
                let result = try await session.runInspectorTool("device_control", item.fields)
                if let path = result.structuredContent?["path"]?.stringValue {
                    movie = URL(fileURLWithPath: path)
                }
                message = result.text
            } catch {
                if Task.isCancelled { fail("Stopped route playback. The last position remains active.") }
                else { fail((error as? InspectorError)?.humanDescription ?? error.localizedDescription) }
            }
        }
    }
}
