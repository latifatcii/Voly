import Foundation

extension MCPToolbox {
    static let deviceTool: MCPTool = {
        let coordinate: JSONValue = ["type":"array", "items":["type":"number"], "minItems":2, "maxItems":2]
        return MCPTool(
            name: "device_control", title: "Control a simulator or emulator",
            description: """
            Requires full write access and Simulator controls. Targets the device running app. Changes persist. \
            Use run_ui_matrix for temporary display settings. Location and display affect every app. \
            Recording saves an unmasked display video under Movies/Voly. Launch and permissions may end the debug session. \
            Push, status_bar, clear_location, contrast and permission reset are iOS only. \
            Android route playback lasts up to 60s and leaves the last location active.
            """,
            inputSchema: schema([
                app, ("action", string("Action to perform.", options: [
                    "appearance", "size", "contrast", "status_bar", "location", "clear_location", "route",
                    "permission", "push", "launch", "record"
                ])),
                ("value", string("appearance: light/dark. size: \(DisplaySetting.size.choices.joined(separator: ", ")). contrast: normal/high. status_bar: clean/clear. permission: grant/revoke/reset.")),
                ("service", string("Permission to change. Android location is coarse, calendar and contacts are read access.",
                                   options: LabDevice.services)),
                ("latitude", number("Location latitude, −90…90.")), ("longitude", number("Location longitude, −180…180.")),
                ("points", ["type":"array", "items":coordinate, "minItems":2, "maxItems":500,
                            "description":"Route as [latitude, longitude] pairs. Alternatively pass gpx."]),
                ("gpx", string("UTF-8 GPX route text up to 1 MB.")),
                ("speed", number("Route speed in m/s, 0.5–100. Default 20.")),
                ("payload", ["type":"object", "description":"APNs JSON with aps, at most 4096 bytes."]),
                ("arguments", ["type":"array", "items":string("iOS argument or Android key=value string extra."), "maxItems":32]),
                ("seconds", integer("Unmasked screen recording duration in seconds, 1–60.")),
                ("display", string("iOS defaults to auto, matching the app to an integrated screen. Use primary for the outer iPhone Duo screen, primary-1 for the inner screen, or a screen name, ID or UUID. Android defaults to primary and accepts decimal physical display IDs as strings."))
            ], required: ["action"]), changesApp: true)
    }()

    func requireDevicePermission() async throws {
        guard await inspector.access == .full, await inspector.allowsDeviceControls else {
            throw ToolError("Enable full write access and AI Agents → Diagnostics → Simulator controls in Voly.")
        }
    }

    func controlDevice(_ input: Arguments, _ app: MCPApp) async throws -> MCPToolResult {
        try await requireDevicePermission()
        let device = try LabDevice(app: app, run: lab.deviceRunner)
        guard let action = input.string("action"), await lab.reserve(device.lockKey) else {
            throw ToolError("Choose one action and wait for any running device operation to finish.")
        }
        do {
            try Task.checkCancellation()
            let result = try await perform(action, input, device: device, app: app)
            await lab.release(device.lockKey)
            return result
        } catch {
            await lab.release(device.lockKey)
            throw error
        }
    }

    private func perform(_ action: String, _ input: Arguments, device: LabDevice, app: MCPApp) async throws -> MCPToolResult {
        let value = input.string("value") ?? ""
        var response: JSONValue = ["action": .string(action), "app": .string(app.id), "device": .string(device.id)]
        let detail: String
        switch action {
        case "appearance", "size", "contrast":
            guard let setting = DisplaySetting(rawValue: action) else { throw ToolError("Unknown display setting.") }
            let native = try setting.native(value, for: device.platform)
            try await device.write(setting, native: native)
            await inspector.appDidChange(app.id)
            detail = "\(action.capitalized) set to \(value)."
        case "location":
            let coordinate = try LabCoordinate(input.double("latitude"), input.double("longitude"))
            try await device.locate(coordinate)
            detail = "Location set to \(coordinate.pair)."
        case "clear_location":
            try await device.sim("location", ["clear"])
            detail = "Stopped location simulation."
        case "route":
            let path = try LabCoordinate.route(input)
            let speed = input.raw["speed"] == nil ? 20 : input.double("speed") ?? 0
            guard (0.5...100).contains(speed) else { throw ToolError("Use a speed of 0.5–100 m/s.") }
            if device.android {
                let samples = try LabCoordinate.samples(path, metersPerSecond: speed)
                let start = ContinuousClock.now
                for sample in samples {
                    try await Task.sleep(until: start.advanced(by: .seconds(sample.seconds)), clock: .continuous)
                    try await requireDevicePermission()
                    try await device.locate(sample.point)
                }
                detail = "Completed \(path.count) points. The last location stays active."
            } else {
                try await device.sim("location", ["start", "--speed=\(speed)"] + path.map(\.pair))
                detail = "Started \(path.count) points at \(speed) m/s. Clear location to stop."
            }
        case "permission":
            let service = input.string("service") ?? ""
            try await device.changePermission(service: service, action: value)
            detail = "\(service.capitalized) · \(value) for \(device.bundle). You may need to reopen the app."
        case "status_bar":
            guard ["clean", "clear"].contains(value) else { throw ToolError("Choose clean or clear.") }
            try await device.sim("status_bar", value == "clear" ? ["clear"] : [
                "override", "--time", "9:41", "--dataNetwork", "wifi", "--wifiMode", "active", "--wifiBars", "3",
                "--cellularMode", "active", "--cellularBars", "4", "--batteryState", "charged", "--batteryLevel", "100"
            ])
            detail = value == "clean" ? "9:41 · Wi-Fi · full signal · 100% battery." : "Cleared status bar overrides."
        case "push":
            try await device.push(input.raw["payload"])
            detail = "Sent a simulated notification to \(device.bundle). Delivery depends on the app’s notification settings."
        case "launch":
            let arguments = try device.launchArguments(input.raw["arguments"])
            try await requireDevicePermission()
            try await inspector.launch(app, arguments: arguments)
            detail = "Relaunched \(device.bundle). Use list_apps for the new handle."
        case "record":
            guard let seconds = input.int("seconds"), (1...60).contains(seconds) else {
                throw ToolError("Choose a recording length from 1 to 60 seconds.")
            }
            guard let requested = (input.raw["display"] ?? .string(device.android ? "primary" : "auto")).stringValue else {
                throw ToolError("Send the recording display name or ID as a string.")
            }
            var display = requested
            if !device.android && requested == "auto" {
                let listing = try await device.sim("io", ["enumerate"])
                let panels = SimulatorPanel.integrated(in: listing)
                if panels.count > 1 {
                    try await requireDevicePermission()
                    let screen = try await describeScreen(.init(maxDepth: 0, checkLayout: false, includeAccessibility: false), in: app)
                    display = try SimulatorPanel.matching(panels, width: screen.screenSize.width * screen.scale,
                                                         height: screen.screenSize.height * screen.scale)
                } else {
                    display = panels.first?.name ?? "primary"
                }
            }
            let url = try await device.record(seconds: seconds, display: display) {
                try await requireDevicePermission()
                guard await inspector.apps().contains(where: { $0.id == app.id && $0.simulatorUDID == device.id }) else {
                    throw ToolError("Recording discarded because the target process disconnected.")
                }
            }
            response = ["action": .string(action), "app": .string(app.id), "device": .string(device.id),
                        "path": .string(url.path), "seconds": .int(Int64(seconds)), "display": .string(display)]
            detail = "Saved an unmasked recording of display \(display) in \(url.path)"
        default:
            throw ToolError("Unknown device action. See device_control for available actions.")
        }
        return .report(detail, data: response)
    }
}

extension LabDevice {
    static let androidPermissions = [
        "location": "ACCESS_COARSE_LOCATION", "precise-location": "ACCESS_FINE_LOCATION", "contacts": "READ_CONTACTS",
        "microphone": "RECORD_AUDIO", "calendar": "READ_CALENDAR", "camera": "CAMERA", "notifications": "POST_NOTIFICATIONS"
    ]
    static let iosPermissions = [
        "location", "location-always", "contacts", "contacts-limited", "photos", "photos-add", "microphone",
        "calendar", "media-library", "motion", "reminders", "siri"
    ]
    static let services = Set(iosPermissions + androidPermissions.keys).sorted()

    func locate(_ point: LabCoordinate) async throws {
        if android { try await adb(["emu", "geo", "fix", String(point.lon), String(point.lat)]) }
        else { try await sim("location", ["set", point.pair]) }
    }

    func changePermission(service: String, action: String) async throws {
        guard ["grant", "revoke", "reset"].contains(action) else { throw ToolError("Choose grant, revoke or reset.") }
        if android {
            guard let key = Self.androidPermissions[service], action != "reset" else {
                throw ToolError("Use grant or revoke for an Android runtime permission declared by this package.")
            }
            try await adb(["shell", "pm", action, bundle, "android.permission." + key])
        } else {
            guard Self.iosPermissions.contains(service) else { throw ToolError("Unsupported iOS Simulator permission.") }
            try await sim("privacy", [action, service, bundle])
        }
    }

    func push(_ payload: JSONValue?) async throws {
        guard !android else { throw ToolError("Push simulation requires iOS Simulator.") }
        guard let payload, payload["aps"]?.objectValue != nil, payload.encoded().count <= 4096,
              payload["Simulator Target Bundle"] == nil || payload["Simulator Target Bundle"] == .string(bundle) else {
            throw ToolError("Supply an APNs object up to 4096 bytes with an aps dictionary targeting this app.")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("notification.apns")
        try payload.encoded().write(to: file, options: .atomic)
        try await sim("push", [bundle, file.path])
    }

    func launchArguments(_ raw: JSONValue?) throws -> [String] {
        guard let list = raw?.arrayValue, list.count <= 32 else { throw ToolError("Supply up to 32 launch arguments.") }
        var result: [String] = []
        for entry in list {
            guard let item = entry.stringValue, (1...512).contains(item.utf8.count),
                  item.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw ToolError("Use one non-empty argument per line, at most 512 bytes each.")
            }
            if android {
                guard item.range(of: #"^[A-Za-z][A-Za-z0-9_.-]{0,63}=[A-Za-z0-9_./:@,+-]+\z"#, options: .regularExpression) != nil,
                      let delimiter = item.firstIndex(of: "=") else {
                    throw ToolError("Android requires one key=value string extra per line. Avoid spaces and shell characters.")
                }
                result += ["--es", String(item[..<delimiter]), String(item[item.index(after: delimiter)...])]
            } else {
                let reserved = ["--stdout", "--stderr", "--console", "--console-pty", "--arch", "--wait-for-debugger",
                                "-w", "-a", "--checked-allocations", "--terminate-running-process"]
                guard !reserved.contains(String(item.prefix { $0 != "=" })) else { throw ToolError("Reserved simulator option.") }
                result.append(item)
            }
        }
        return result
    }
}
