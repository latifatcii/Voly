import Foundation
import VolyModels

/// Only device-scoped Voly actions use this path. A caller never supplies a
/// command, an executable, an output path or a device id.
struct LabDevice: Sendable {
    typealias Run = @Sendable (MCPPlatform, [String], TimeInterval) async throws -> String
    let platform: MCPPlatform
    let id: String
    let bundle: String
    private let run: Run

    init(app: MCPApp, run: @escaping Run = execute) throws {
        guard let id = app.simulatorUDID, let bundle = app.bundleIdentifier,
              bundle.range(of: #"^[A-Za-z0-9_][A-Za-z0-9_.-]{0,254}\z"#, options: .regularExpression) != nil else {
            throw ToolError("Select an app with a bundle identifier on a simulator or emulator.")
        }
        switch app.platform {
        case .android:
            guard AndroidDevicePolicy.isEmulator(id),
                  id.range(of: #"^emulator-[0-9]{1,5}\z"#, options: .regularExpression) != nil else { throw ToolError("Device tools only support Android emulators.") }
        case .iOS:
            guard UUID(uuidString: id) != nil else { throw ToolError("Choose an iOS Simulator.") }
        }
        self.id = id
        self.platform = app.platform
        self.bundle = bundle
        self.run = run
    }

    var android: Bool { platform == .android }
    var lockKey: String { Self.lockKey(platform, id) }
    static func lockKey(_ platform: MCPPlatform, _ id: String) -> String { "device:\(platform.rawValue):\(id.lowercased())" }

    static func execute(_ platform: MCPPlatform, _ args: [String], _ timeout: TimeInterval) async throws -> String {
        let executable: URL
        if platform == .android {
            guard AdbServerProbe.isRunning(),
                  let installed = AdbLocator.runningServerExecutable() ?? AdbLocator.locate() else {
                throw ToolError("Start your Android emulator and check the adb path.")
            }
            executable = installed
        } else {
            executable = URL(fileURLWithPath: "/usr/bin/xcrun")
        }
        // Reuse the existing bounded process runner. It passes argv directly
        // to Process and drains stdout and stderr independently.
        let output = try await AdbClient(executable: executable).run(args, timeout: timeout)
        let text = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard output.succeeded, !text.hasPrefix("KO:"), !text.hasPrefix("Error:"), !text.hasPrefix("Exception") else {
            let detail = output.errorText.isEmpty ? text : output.errorText
            throw ToolError(output.timedOut ? "The device did not answer in time." : "Device action failed. \(detail.prefix(320))")
        }
        return text
    }

    @discardableResult
    func sim(_ action: String, _ args: [String], timeout: TimeInterval = 10) async throws -> String {
        guard !android else { throw ToolError("This action is only available on iOS simulators.") }
        return try await run(.iOS, ["simctl", action, id] + args, timeout)
    }

    @discardableResult
    func adb(_ args: [String], timeout: TimeInterval = 10) async throws -> String {
        guard android else { throw ToolError("This action is only available on Android emulators.") }
        return try await run(.android, ["-s", id] + args, timeout)
    }

    func read(_ key: DisplaySetting) async throws -> String {
        if android {
            switch key {
            case .appearance:
                let mode = try await adb(["shell", "cmd", "uimode", "night"])
                if let value = mode.split(separator: " ").last.map(String.init), ["yes","no","auto"].contains(value) { return value }
            case .size:
                let raw = try await adb(["shell", "settings", "get", "system", "font_scale"])
                if raw == "null" { return raw }
                if let scale = Double(raw), (0.1...10).contains(scale) { return String(scale) }
            case .contrast: break
            }
        } else {
            let value = try await sim("ui", [key.simName])
            if key.nativeValues(for: .iOS).contains(value) { return value }
        }
        throw ToolError("Unable to read \(key.rawValue) on this runtime. No change was attempted.")
    }

    /// Only accepts normalized output of read() or a choice from native().
    func write(_ key: DisplaySetting, native value: String) async throws {
        if android {
            switch key {
            case .appearance:
                guard ["yes","no","auto"].contains(value) else { throw ToolError("Unsupported night mode.") }
                try await adb(["shell", "cmd", "uimode", "night", value])
            case .size:
                if value == "null" {
                    try await adb(["shell", "settings", "delete", "system", "font_scale"])
                } else {
                    guard let scale = Double(value), (0.1...10).contains(scale) else { throw ToolError("Invalid font scale.") }
                    try await adb(["shell", "settings", "put", "system", "font_scale", String(scale)])
                }
            case .contrast: throw ToolError("Increase Contrast requires iOS Simulator.")
            }
        } else {
            guard key.nativeValues(for: .iOS).contains(value) else { throw ToolError("Unsupported \(key.rawValue).") }
            try await sim("ui", [key.simName, value])
        }
        for attempt in 0..<4 {
            if attempt > 0 { try await Task.sleep(for: .milliseconds(150)) }
            if try await read(key) == value { return }
        }
        throw ToolError("Could not verify \(key.rawValue) on \(id). The runtime may not support this setting.")
    }
}

public enum DevicePresets {
    public static let textSizes = DisplaySetting.size.choices
    public static func textSizeLabel(_ value: String, android: Bool) -> String {
        let names = ["small": "Small", "medium": "Medium", "large": "Large"]
        let base = String(value.split(separator: "-").last ?? "")
        let name = (value.hasPrefix("accessibility-") ? "Accessibility " : "") + (names[base] ?? base.uppercased())
        if android, let scale = try? DisplaySetting.size.native(value, for: .android) { return name + " · " + scale + "×" }
        return value == "large" ? "Large · Default" : name
    }
    public static func permissions(android: Bool) -> [String] {
        android ? LabDevice.androidPermissions.keys.sorted() : LabDevice.iosPermissions
    }
}

enum DisplaySetting: String, CaseIterable, Sendable {
    case appearance, size, contrast

    var simName: String {
        switch self {
        case .appearance: "appearance"
        case .size: "content_size"
        case .contrast: "increase_contrast"
        }
    }

    /// The Android scales are presets, not claimed equivalents of iOS point sizes.
    private static let sizes: [(key: String, sim: String, category: String, scale: Double)] = [
        ("xs", "extra-small", "XS", 0.8), ("small", "small", "S", 0.85),
        ("medium", "medium", "M", 0.9), ("large", "large", "L", 1.0),
        ("xl", "extra-large", "XL", 1.1), ("xxl", "extra-extra-large", "XXL", 1.2),
        ("xxxl", "extra-extra-extra-large", "XXXL", 1.3),
        ("accessibility-medium", "accessibility-medium", "AccessibilityM", 1.4),
        ("accessibility-large", "accessibility-large", "AccessibilityL", 1.5),
        ("accessibility-xl", "accessibility-extra-large", "AccessibilityXL", 1.6),
        ("accessibility-xxl", "accessibility-extra-extra-large", "AccessibilityXXL", 1.8),
        ("accessibility-xxxl", "accessibility-extra-extra-extra-large", "AccessibilityXXXL", 2.0)
    ]

    var choices: [String] {
        switch self {
        case .appearance: ["light", "dark"]
        case .contrast: ["normal","high"]
        case .size: Self.sizes.map(\.key)
        }
    }

    func nativeValues(for platform: MCPPlatform) -> [String] {
        switch self {
        case .appearance: platform == .iOS ? choices : ["no","yes"]
        case .contrast: platform == .iOS ? ["disabled","enabled"] : []
        case .size: Self.sizes.map { platform == .iOS ? $0.sim : String($0.scale) }
        }
    }

    func native(_ value: String, for platform: MCPPlatform) throws -> String {
        let list = nativeValues(for: platform)
        guard let index = choices.firstIndex(of: value), list.indices.contains(index) else {
            throw ToolError("Unsupported \(rawValue) for \(platform.rawValue).")
        }
        return list[index]
    }

    func matches(_ value: String, screen: ScreenDescription, platform: MCPPlatform) -> Bool {
        switch self {
        case .appearance: return screen.appearance == value
        case .contrast: return true // Verified through simctl. Not in the app's description.
        case .size:
            guard let preset = Self.sizes.first(where: { $0.key == value }) else { return false }
            if platform == .iOS { return screen.contentSizeCategory == preset.category }
            let raw = screen.contentSizeCategory.trimmingCharacters(in: CharacterSet(charactersIn: "x"))
            guard let scale = Double(raw) else { return false }
            return abs(scale - preset.scale) < 0.01
        }
    }
}

/// A short-lived, device-wide transaction. Never reset a value another client
/// changed while the suite was running. Always try all remaining restores.
struct DisplayTransaction: Sendable {
    let device: LabDevice
    private var original: [DisplaySetting: String] = [:]
    private var applied: [DisplaySetting: String] = [:]
    private var pending: [DisplaySetting: String] = [:]

    init(_ device: LabDevice) { self.device = device }

    mutating func prepare(_ keys: [DisplaySetting]) async throws {
        for key in keys { original[key] = try await device.read(key) }
    }

    mutating func apply(_ key: DisplaySetting, value: String) async throws {
        let native = try key.native(value, for: device.platform)
        let current = try await device.read(key)
        guard current == (applied[key] ?? original[key]) else {
            throw ToolError("Another client changed \(key.rawValue). Voly stopped the matrix.")
        }
        if current != native {
            // A timeout can occur before the write or while verifying it.
            // Either our last confirmed value or this pending one may be live.
            pending[key] = native
            try await device.write(key, native: native)
            applied[key] = native
            pending[key] = nil
        }
    }

    func restore() async -> [String] {
        var errors: [String] = []
        for key in DisplaySetting.allCases.reversed() {
            guard let initial = original[key], applied[key] != nil || pending[key] != nil else { continue }
            do {
                let current = try await device.read(key)
                if current == initial { continue }
                guard current == applied[key] || current == pending[key] else {
                    errors.append("\(key.rawValue) was changed externally and was left untouched.")
                    continue
                }
                try await device.write(key, native: initial)
            } catch {
                errors.append("Restore \(key.rawValue) to \(initial) on \(device.id). \(MCPToolbox.message(error))")
            }
        }
        return errors
    }
}
