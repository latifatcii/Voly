import XCTest
@preconcurrency import AVFoundation
import VolyModels
import VolyProtocol
@testable import VolyHost

private actor MatrixInspector: MCPInspecting {
    let app: MCPApp
    let access: MCPAccess
    let allowsDeviceControls: Bool
    var temporaryWriteTarget: String? { app.id }
    var commands: [[String]] = []
    var launchArguments: [String] = []
    var language: String? = "en"
    var direction: LayoutDirectionMode = .leftToRight
    var display = ["appearance": "light", "content_size": "large", "increase_contrast": "disabled"]
    var night = "auto"
    var scale = "null"
    var reads = 0
    var failOnSecondRead = false
    var followsAppearance = true
    var status = ""
    var login: String?
    var recreates = false
    var timeout = false
    var traitMode: String?

    func simulateTraits(_ mode: String) {
        traitMode = mode
        useSystemLanguage()
    }
    func localLogin(recreates: Bool = false, timeout: Bool = false) {
        useSystemLanguage()
        login = "Giriş Yap"
        self.recreates = recreates
        self.timeout = timeout
    }

    init(android: Bool = false, device: String? = nil, controls: Bool = true, access: MCPAccess = .full) {
        self.access = access
        allowsDeviceControls = controls
        app = MCPApp(id: "peer", name: "Storefront", bundleIdentifier: "com.example.Storefront", pid: 1,
                     simulatorUDID: device ?? (android ? "emulator-5554" : "88888888-1111-2222-3333-444444444444"),
                     simulatorName: "Test & Device", isShownInVoly: true, platform: android ? .android : .iOS)
    }

    nonisolated func toolbox() -> MCPToolbox {
        MCPToolbox(inspector: self, lab: InspectionLab { _, args, _ in try await self.execute(args) })
    }

    func execute(_ args: [String]) throws -> String {
        commands.append(args)
        if args[0] == "simctl" {
            if args[1] == "push" {
                let data = try Data(contentsOf: URL(fileURLWithPath: args[4]))
                status = try JSONValue.parse(data)["aps"]?["alert"]?.stringValue ?? ""
            }
            guard args[1] == "ui" else { return "" }
            if args.count == 5 { display[args[3]] = args[4] }
            return display[args[3]] ?? "unsupported"
        }
        let command = Array(args.dropFirst(2))
        if command.starts(with: ["shell", "cmd", "uimode", "night"]) {
            if command.count == 5 { night = command[4] }
            return "Night mode: " + night
        }
        if command.starts(with: ["shell", "settings"]) {
            if command[2] == "delete" { scale = "null" }
            if command[2] == "put" { scale = command[5] }
            return scale
        }
        if command.first == "pull" { try Data("mp4".utf8).write(to: URL(fileURLWithPath: command[2])) }
        return ""
    }

    func mode(fail: Bool = false, appearance: Bool = true) {
        failOnSecondRead = fail
        followsAppearance = appearance
    }

    func useSystemLanguage() {
        language = nil
        direction = .system
    }

    func apps() async -> [MCPApp] { [app] }
    func overview() async -> MCPOverview { .init(simulators: [], apps: [app]) }
    func selection() async -> (appID: String, viewID: ObjectID)? { nil }
    func select(view: ObjectID, in appID: String) async throws {}
    func appDidChange(_ appID: String) async {}
    func relaunch(bundleIdentifier: String, simulatorUDID: String) async throws {}
    func launch(_ app: MCPApp, arguments: [String]) async throws { launchArguments = arguments }
    func noteToolCall(_ name: String) async {}

    func send(_ command: Command, to appID: String) async throws -> Response {
        switch command {
        case .describeScreen:
            reads += 1
            if reads == 2 && failOnSecondRead { throw InspectorError.unavailable("fixture screen lost") }
            if reads == 2 && timeout { throw ToolError("Timed out waiting for test fixture.") }
            let sample = InspectorSample().screen
            var roots = sample.roots
            if let login {
                var label = ViewDescription(id: recreates && reads > 1 ? 701 : 700, className: "UILabel",
                    frame: sample.roots[0].frame, isHidden: false, alpha: 1, clipsToBounds: false)
                label.text = login
                label.accessibilityIdentifier = "action.login"
                roots = [label]
            }
            let android = app.platform == .android
            let theme = android ? (night == "yes" ? "dark" : "light") : (display["appearance"] ?? "")
            let category = display["content_size"] == "large" ? "L" : "XXXL"
            var screen = ScreenDescription(appName: sample.appName, bundleIdentifier: sample.bundleIdentifier,
                screenSize: sample.screenSize, scale: sample.scale, orientation: sample.orientation,
                appearance: followsAppearance ? theme : "light", contentSizeCategory: android ? scale + "x" : category,
                topViewController: sample.topViewController, roots: roots, viewCount: 5, isTruncated: false)
            if let traitMode {
                var traits = ScreenTraitSummary(rootDirection: direction == .rightToLeft ? "RTL" : "LTR")
                traits.truncated = traitMode == "truncated"
                traits.hasSwiftUIHost = traitMode == "hosting"
                if traitMode == "mixed", direction == .rightToLeft {
                    traits.differentDirection = 1
                    traits.forcedLTR = 1
                }
                screen.traits = traits
            }
            return .screenDescription(screen)
        case .setLocalizationOverride(let request):
            language = request.language
            if login != nil { login = recreates && language == nil ? "Giriş Yap" : "Log in" }
            direction = request.layoutDirectionMode
        case .localizationState: break
        default: throw ToolError("Unexpected command")
        }
        return .localization(.init(available: ["en", "fr", "ar"].map { .init(code: $0, displayName: $0, isRightToLeft: $0 == "ar") },
                                  developmentLanguage: "en", systemLanguage: "en", activeOverride: language,
                                  layoutDirectionMode: direction, isLayoutRightToLeft: direction == .rightToLeft,
                                  interceptedLookups: [], lastRefresh: nil))
    }
}

final class MatrixTests: XCTestCase {
    private var checks: JSONValue { ["checks": [["id": "product_title", "rule": "noTruncation"]]] }

    func testMixedDirectionAndSwiftUIBoundaryCannotCreditRTLChecks() async throws {
        for mode in ["mixed", "hosting"] {
            let mock = MatrixInspector(controls: false)
            await mock.simulateTraits(mode)
            let result = await mock.toolbox().call("run_ui_matrix", arguments: ["rtl":true, "config":checks])
            let row = try XCTUnwrap(result?.structuredContent?["results"]?.arrayValue?.first)
            XCTAssertEqual(row["requestedDirection"], "RTL")
            XCTAssertEqual(row["observedDirection"], "RTL")
            XCTAssertEqual(row["partial"], true)
            XCTAssertEqual(row["audit"]?["passed"], 0)
            XCTAssertEqual(row["audit"]?["skipped"], 1)
            XCTAssertEqual(result?.structuredContent?["restored"], true)
        }
    }

    func testIncompleteTraitObservationCannotVerifyRestoration() async throws {
        let mock = MatrixInspector(controls: false)
        await mock.simulateTraits("truncated")
        let result = await mock.toolbox().call("run_ui_matrix", arguments: ["rtl":true])
        let data = try XCTUnwrap(result?.structuredContent)
        XCTAssertEqual(data["restored"], false)
        XCTAssertEqual(data["uiRestorationVerified"], false)
        XCTAssertEqual(data["partialRestoration"], true)
        XCTAssertEqual(data["relaunchRequired"], .null)
    }

    func testRestoringSettingsAloneCannotClaimUIRestoration() async throws {
        for tool in ["run_ui_matrix", "test_localizations"] {
            let mock = MatrixInspector(controls: false)
            await mock.localLogin()
            let result = await mock.toolbox().call(tool, arguments: ["languages":["en"]])
            let data = try XCTUnwrap(result?.structuredContent)
            XCTAssertEqual(data["settingsRestored"], true)
            XCTAssertEqual(data["uiRestorationVerified"], false)
            XCTAssertEqual(data["restored"], false)
            XCTAssertEqual(data["partial"], true)
            XCTAssertFalse(result?.text.contains("Giriş Yap") == true)
            XCTAssertFalse(result?.text.contains("Log in") == true)
        }
    }

    func testScreenRecreationVerifiesActualTextRatherThanViewID() async throws {
        let mock = MatrixInspector()
        await mock.localLogin(recreates: true)
        let result = await mock.toolbox().call("run_ui_matrix", arguments: ["languages":["en"]])
        XCTAssertEqual(result?.structuredContent?["uiRestorationVerified"], true)
        XCTAssertEqual(result?.structuredContent?["restored"], true)
    }

    func testTimeoutRestoresOriginalSettingsEvenIfVisibleTextRemainsChanged() async throws {
        let mock = MatrixInspector()
        await mock.localLogin(timeout: true)
        let result = await mock.toolbox().call("test_localizations", arguments: ["languages":["en"]])
        XCTAssertEqual(result?.isError, true)
        XCTAssertTrue(result?.text.contains("Timed out") == true)
        XCTAssertTrue(result?.text.contains("visible") == true)
        let language = await mock.language
        XCTAssertNil(language)
    }

    func testMatrixRunsSavedChecksAndRestoresLanguageDirectionAndAllThreeDisplaySettings() async throws {
        let mock = MatrixInspector()
        let tools = mock.toolbox()
        let result = await tools.call("run_ui_matrix", arguments: [
            "languages":["fr"], "rtl":true, "appearances":["light", "dark"], "sizes":["xxxl"],
            "contrast":["high"], "config":checks
        ])
        let rows = try XCTUnwrap(result?.structuredContent?["results"]?.arrayValue, result?.text ?? "")
        XCTAssertEqual(rows.compactMap { $0["appearance"]?.stringValue }, ["light","dark"])
        XCTAssertEqual(rows.compactMap { $0["direction"]?.stringValue }, ["RTL","RTL"])
        XCTAssertEqual(rows.compactMap { $0["audit"]?["violations"]?.intValue }, [1,1])
        XCTAssertEqual(result?.structuredContent?["violations"], 2)
        XCTAssertEqual(result?.structuredContent?["restored"], true)
        let display = await mock.display, language = await mock.language, direction = await mock.direction
        XCTAssertEqual(display, ["appearance": "light", "content_size":"large", "increase_contrast":"disabled"])
        XCTAssertEqual(language, "en")
        XCTAssertEqual(direction, .leftToRight)
    }

    func testLegacyLanguageCheckAlsoAcceptsSavedRulesWithoutDevicePermission() async {
        let mock = MatrixInspector(controls: false)
        let result = await mock.toolbox().call("test_localizations", arguments: ["languages":["fr"], "config":checks])
        XCTAssertEqual(result?.structuredContent?["violations"], 1, result?.text ?? "")
        let commands = await mock.commands
        XCTAssertTrue(commands.isEmpty)
    }

    func testUnsupportedVariantsAreInconclusiveNotPassingOrFailing() async throws {
        let mock = MatrixInspector()
        await mock.mode(appearance: false)
        let result = await mock.toolbox().call("run_ui_matrix", arguments: ["appearances":["dark"], "config":checks])
        let row = try XCTUnwrap(result?.structuredContent?["results"]?.arrayValue?.first)
        XCTAssertEqual(row["partial"], true)
        XCTAssertEqual(row["audit"]?["skipped"], 1)
        XCTAssertEqual(row["audit"]?["violations"], 0)
        XCTAssertEqual(row["audit"]?["passed"], 0)
        XCTAssertEqual(row["requested"]?["appearance"], "dark")
        XCTAssertEqual(row["simulatorAppearance"], "dark")
        XCTAssertEqual(row["observedAppearance"], "light")
        XCTAssertEqual(row["appearance"], "light")
        XCTAssertTrue(row["label"]?.stringValue?.contains("dark requested, light shown") == true)
        XCTAssertEqual(row["observedAudit"]?["violations"], 1)
        XCTAssertEqual(result?.structuredContent?["violations"], 0)
        XCTAssertEqual(result?.structuredContent?["restored"], true)
    }

    func testRTLWithSystemLanguageRestoresOriginalDirection() async throws {
        let mock = MatrixInspector(controls: false)
        await mock.useSystemLanguage()
        let result = await mock.toolbox().call("run_ui_matrix", arguments: ["rtl":true, "config":checks])
        let row = try XCTUnwrap(result?.structuredContent?["results"]?.arrayValue?.first)
        XCTAssertEqual(row["direction"], "RTL")
        XCTAssertEqual(row["language"], "en")
        XCTAssertEqual(row["audit"]?["violations"], 1)
        let language = await mock.language, mode = await mock.direction
        XCTAssertNil(language)
        XCTAssertEqual(mode, .system)
    }

    func testLanguageImpliedRTLIsVerifiedAgainstObservedLayout() async throws {
        let mock = MatrixInspector(controls: false)
        let result = await mock.toolbox().call("run_ui_matrix", arguments: ["languages":["ar"], "config":checks])
        let row = try XCTUnwrap(result?.structuredContent?["results"]?.arrayValue?.first)
        XCTAssertEqual(row["direction"], "LTR")
        XCTAssertEqual(row["partial"], true)
        XCTAssertEqual(row["audit"]?["skipped"], 1)
        XCTAssertNil(row["observedAudit"])
        XCTAssertEqual(result?.structuredContent?["restored"], true)
    }

    func testDeviceControlRequiresFullAccessAndDevicePermissionEvenWithTemporaryGrant() async {
        for mock in [MatrixInspector(controls: false), MatrixInspector(access: .readOnly), MatrixInspector(access: .off)] {
            let tools = mock.toolbox()
            let direct = await tools.call("device_control", arguments: ["action":"size", "value":"large"])
            let matrix = await tools.call("run_ui_matrix", arguments: ["sizes":["large"]])
            XCTAssertEqual(direct?.isError, true)
            XCTAssertEqual(matrix?.isError, true)
            let commands = await mock.commands
            XCTAssertTrue(commands.isEmpty)
        }
    }

    func testBadInputsFailBeforeChangingTheDevice() async {
        let mock = MatrixInspector()
        let tools = mock.toolbox()
        let plans: [JSONValue] = [
            ["languages":["fr","fr"]], ["sizes":["huge"]], ["appearances":["light","sepia"]],
            ["languages":["fr", "en"], "sizes":.array(DevicePresets.textSizes.map(JSONValue.string)), "contrast":["normal","high"]],
            ["config":["chekcs":[]]], ["rtl":true, "languages":["invalid"]],
            ["appearance":["light","dark"]], ["screenshots":"unmasked"]
        ]
        for plan in plans {
            let result = await tools.call("run_ui_matrix", arguments: plan)
            XCTAssertEqual(result?.isError, true, result?.text ?? "")
        }
        let actions: [JSONValue] = [
            ["action":"location", "latitude":91, "longitude":30], ["action":"permission","service":"all","value":"grant"],
            ["action":"route","points":[[42,30],[31,190]]], ["action":"status_bar","value":"all"],
            ["action":"push","payload":["aps":[:], "Simulator Target Bundle":"other.app"]],
            ["action":"push","payload":["aps":["alert":.string(String(repeating: "a", count: 5000))]]],
            ["action":"launch","arguments":["--stdout=/tmp/other"]], ["action":"record","seconds":61]
        ]
        for action in actions {
            let result = await tools.call("device_control", arguments: action)
            XCTAssertEqual(result?.isError, true, result?.text ?? "")
        }
        let commands = await mock.commands
        XCTAssertTrue(commands.isEmpty)
    }

    func testPhysicalDevicesAndArbitrarySerialsCannotReceiveDeviceCommands() async {
        for mock in [MatrixInspector(device: "booted"), MatrixInspector(android: true, device: "R9ABC"),
                     MatrixInspector(android: true, device: "emulator-5554 --all")] {
            let result = await mock.toolbox().call("device_control", arguments: ["action":"appearance","value":"dark"])
            XCTAssertEqual(result?.isError, true)
            let commands = await mock.commands
            XCTAssertTrue(commands.isEmpty)
        }
    }

    func testScreenFailureRestoresBothAndReleasesDevice() async {
        let mock = MatrixInspector()
        await mock.mode(fail: true)
        let tools = mock.toolbox()
        let result = await tools.call("run_ui_matrix", arguments: ["appearances":["dark"], "languages":["fr"]])
        XCTAssertEqual(result?.isError, true)
        let display = await mock.display, language = await mock.language
        XCTAssertEqual(display["appearance"], "light")
        XCTAssertEqual(language, "en")
        let next = await tools.call("device_control", arguments: ["action":"appearance", "value":"dark"])
        XCTAssertEqual(next?.isError, false, next?.text ?? "")
    }

    func testCancellationRestoresOverridesAndRejectsConcurrentActions() async throws {
        let mock = MatrixInspector()
        let tools = mock.toolbox()
        let running = Task { await tools.call("run_ui_matrix", arguments: ["appearances":["dark"], "languages":["fr"]]) }
        for _ in 0..<50 {
            if await mock.language == "fr" { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let concurrent = await tools.call("device_control", arguments: ["action":"appearance","value":"light"])
        XCTAssertEqual(concurrent?.isError, true)
        running.cancel()
        let cancelled = await running.value
        XCTAssertEqual(cancelled?.isError, true)
        let display = await mock.display, language = await mock.language
        XCTAssertEqual(display["appearance"], "light")
        XCTAssertEqual(language, "en")
    }

    func testTransactionDoesNotOverwriteExternalChanges() async throws {
        let mock = MatrixInspector()
        let device = try LabDevice(app: mock.app) { _, args, _ in try await mock.execute(args) }
        var state = DisplayTransaction(device)
        try await state.prepare([.size])
        try await state.apply(.size, value: "xxxl")
        try await device.write(.size, native: "small")
        let errors = await state.restore()
        let current = try await device.read(.size)
        XCTAssertEqual(errors.count, 1)
        XCTAssertEqual(current, "small")
    }

    func testFailedSecondWriteRestoresLastKnownOrUnconfirmedChange() async throws {
        for accepted in [true, false] {
            let mock = MatrixInspector()
            let device = try LabDevice(app: mock.app) { _, args, _ in
                if args.last == "medium" {
                    if accepted { _ = try await mock.execute(args) }
                    throw ToolError("Write interrupted")
                }
                return try await mock.execute(args)
            }
            var state = DisplayTransaction(device)
            try await state.prepare([.size])
            try await state.apply(.size, value: "small")
            do {
                try await state.apply(.size, value: "medium")
                XCTFail("Expected interrupted write")
            } catch {}
            let errors = await state.restore()
            let current = try await device.read(.size)
            XCTAssertTrue(errors.isEmpty)
            XCTAssertEqual(current, "large")
        }
    }

    func testLaunchArgumentsPreserveInjectionAndProcessArgumentBoundaries() async throws {
        let shell = SimctlLauncherTests.RecordingShell()
        let path = URL(fileURLWithPath: "/test/VolyAgent.dylib")
        _ = try await SimctlLauncher(shell: shell).launch(deviceUDID: "UDID", bundleIdentifier: "com.test.App",
                                                          dylibPath: path, arguments: ["-Example", "two words"])
        let launch = try XCTUnwrap(shell.invocations.first)
        XCTAssertEqual(launch.arguments.suffix(3), ["com.test.App", "-Example", "two words"])
        XCTAssertEqual(launch.environment?["SIMCTL_CHILD_DYLD_INSERT_LIBRARIES"], path.path)
    }

    func testAndroidRestoresAutoAndAbsentFontScale() async {
        let mock = MatrixInspector(android: true)
        let result = await mock.toolbox().call("run_ui_matrix", arguments: ["appearances":["dark"], "sizes":["xxxl"]])
        XCTAssertEqual(result?.structuredContent?["restored"], true, result?.text ?? "")
        let commands = await mock.commands, night = await mock.night, scale = await mock.scale
        XCTAssertTrue(commands.contains(["-s","emulator-5554","shell","settings","put","system","font_scale","1.3"]))
        XCTAssertEqual(night, "auto")
        XCTAssertEqual(scale, "null")
    }

    func testAndroidActionsAreBoundToPackageAndCoordinatesAreReordered() async throws {
        let mock = MatrixInspector(android: true)
        let tools = mock.toolbox()
        let actions: [JSONValue] = [
            ["action":"location","latitude":41,"longitude":29],
            ["action":"permission","service":"contacts","value":"revoke"],
            ["action":"launch","arguments":["flag=enabled"]]
        ]
        for action in actions {
            let result = await tools.call("device_control", arguments: action)
            XCTAssertEqual(result?.isError, false, result?.text ?? "")
        }
        let reject: [JSONValue] = [
            ["action":"permission","service":"contacts","value":"reset"], ["action":"contrast","value":"high"],
            ["action":"launch","arguments":["x=value; echo hello"]], ["action":"clear_location"],
            ["action":"route","points":[[0,0],[40,35]]]
        ]
        for action in reject {
            let result = await tools.call("device_control", arguments: action)
            XCTAssertEqual(result?.isError, true)
        }
        let commands = await mock.commands
        XCTAssertEqual(commands.count, 2)
        XCTAssertEqual(commands[0], ["-s","emulator-5554","emu","geo","fix","29.0","41.0"])
        XCTAssertEqual(commands[1].suffix(3), ["revoke","com.example.Storefront","android.permission.READ_CONTACTS"])
        let forwarded = await mock.launchArguments
        XCTAssertEqual(forwarded, ["--es", "flag", "enabled"])
        XCTAssertEqual(try AndroidAgentInstaller.stringExtras(forwarded), " --es flag enabled")
        XCTAssertThrowsError(try AndroidAgentInstaller.stringExtras(["--es", "key", "bad; value"]))
        XCTAssertThrowsError(try AndroidAgentInstaller.stringExtras(["-n", "other", "app"]))
    }

    func testAndroidMoviePullAndCleanupAreBoundToSameGeneratedPath() async throws {
        let mock = MatrixInspector(android: true)
        let device = try LabDevice(app: mock.app) { _, args, _ in try await mock.execute(args) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let movie = try await device.record(seconds: 3, movies: root)
        let commands = await mock.commands
        XCTAssertEqual(try Data(contentsOf: movie), Data("mp4".utf8))
        XCTAssertEqual(commands.count, 3)
        XCTAssertEqual(Array(commands[0].dropLast()), ["-s", "emulator-5554", "shell", "screenrecord", "--time-limit", "3"])
        XCTAssertEqual(commands.first?.last, "/sdcard/" + movie.lastPathComponent)
        XCTAssertEqual(commands[1].suffix(2), [commands[0].last!, movie.path])
        XCTAssertEqual(commands[2].suffix(3), ["rm","-f",commands[0].last!])
    }

    func testRecordingUsesAnAndroidPhysicalIDWithoutRoundingAndRejectsInvalidInput() async throws {
        let mock = MatrixInspector(android: true)
        let tools = mock.toolbox()
        for value: JSONValue in [1, true, .null, "", "-1", "+3", "2\n", "1;exit", "external", "18446744073709551616"] {
            let result = await tools.call("device_control", arguments: ["action":"record", "seconds":1, "display":value])
            XCTAssertEqual(result?.isError, true, result?.text ?? "")
        }
        let device = try LabDevice(app: mock.app) { _, args, _ in try await mock.execute(args) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let display = "4619827677550801152"
        _ = try await device.record(seconds: 1, display: display, movies: root)
        let commands = await mock.commands
        XCTAssertEqual(commands.count, 3)
        XCTAssertEqual(Array(commands[0].dropLast()), ["-s", "emulator-5554", "shell", "screenrecord", "--time-limit", "1", "--display-id", display])
    }

    /// A local stand-in for simctl that only finalizes on SIGINT. It refuses
    /// ambiguous display selection just as a dual-screen Simulator does.
    private func simulatorRecorder(in root: URL) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let script = root.appendingPathComponent("fake-simctl")
        let source = #"""
        #!/bin/sh
        case "$6" in
            --display=primary|--display=primary-1|--display=internal) ;;
            *) echo 'Invalid display. Expected internal or external.' >&2; exit 1 ;;
        esac
        : > "$7"
        if [ -f "$0.legacy" ] && [ "$6" = "--display=primary" ]; then
            echo 'Invalid display. Expected internal or external.' >&2; exit 1
        fi
        trap 'printf "%s\n" "$@" > "$7.args"; cp "$0.mov" "$7"; exit $?' INT
        trap 'exit 1' TERM
        echo 'Recording started' >&2
        while true; do sleep 0.05; done
        """#
        try Data(source.utf8).write(to: script)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return script
    }

    /// A local H.264 clip, without requiring ffmpeg or a running simulator.
    private func writeFrames(_ milliseconds: [Int64], to movie: URL, brightness: UInt8? = nil) async throws {
        let writer = try AVAssetWriter(outputURL: movie, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 128
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else { throw ToolError("Cannot start the video fixture.") }
        writer.startSession(atSourceTime: .zero)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        for time in milliseconds {
            var image: CVPixelBuffer?
            CVPixelBufferCreate(nil, 160, 128, kCVPixelFormatType_32BGRA, nil, &image)
            let frame = try XCTUnwrap(image)
            CVPixelBufferLockBaseAddress(frame, [])
            let value = brightness ?? UInt8(time % 255)
            memset(CVPixelBufferGetBaseAddress(frame), Int32(value), CVPixelBufferGetDataSize(frame))
            CVPixelBufferUnlockBaseAddress(frame, [])
            while !input.isReadyForMoreMediaData, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            guard input.isReadyForMoreMediaData, adaptor.append(frame, withPresentationTime: CMTime(value: time, timescale: 1000))
            else { throw ToolError("Cannot write a video fixture frame.") }
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }

    func testStaticTailPreservesEveryOriginalFrameTimestamp() async throws {
        let movie = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: movie) }
        func frameTimes() async throws -> [Double] {
            let asset = AVURLAsset(url: movie)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let track = try XCTUnwrap(tracks.first)
            let reader = try AVAssetReader(asset: asset)
            let source = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            reader.add(source)
            XCTAssertTrue(reader.startReading())
            var times: [Double] = []
            while let sample = source.copyNextSampleBuffer() {
                if sample.numSamples > 0 { times.append(sample.presentationTimeStamp.seconds) }
            }
            return times
        }
        try await writeFrames([0, 100, 250, 450], to: movie)
        let before = try await frameTimes()
        XCTAssertEqual(before.count, 4)
        try await LabDevice.preserveRecordingDuration(movie, seconds: 3)
        let after = try await frameTimes()
        XCTAssertEqual(before, after)
        let duration = try await AVURLAsset(url: movie).load(.duration)
        XCTAssertEqual(duration.seconds, 3, accuracy: 0.01)
    }

    func testDuoRecordingTargetsPrimaryOrChosenScreenAndSupportsLegacySimctl() async throws {
        let mock = MatrixInspector()
        let device = try LabDevice(app: mock.app)
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let script = try simulatorRecorder(in: root)
        try await writeFrames([0], to: script.appendingPathExtension("mov"), brightness: 12)
        let first = try await device.record(seconds: 1, movies: root, simulatorTool: script)
        let second = try await device.record(seconds: 1, display: "primary-1", movies: root, simulatorTool: script)
        try Data().write(to: script.appendingPathExtension("legacy"))
        let legacy = try await device.record(seconds: 1, movies: root, simulatorTool: script)
        for (movie, display) in [(first, "primary"), (second, "primary-1"), (legacy, "internal")] {
            let duration = try await AVURLAsset(url: movie).load(.duration)
            XCTAssertEqual(duration.seconds, 1, accuracy: 0.01)
            let args = try String(contentsOf: movie.appendingPathExtension("args"), encoding: .utf8).split(separator: "\n").map(String.init)
            XCTAssertEqual(args, ["simctl", "io", device.id, "recordVideo", "--codec=h264", "--display=\(display)", movie.path])
            XCTAssertEqual(try fm.attributesOfItem(atPath: movie.path)[.posixPermissions] as? Int, 0o600)
            XCTAssertFalse(fm.fileExists(atPath: movie.path + ".log"))
        }
    }

    func testDuoRecordingMatchesAppPixelsToIntegratedPanelRegardlessOfRotation() throws {
        let listing = """
          Port:
            Power state: On
            Connected Screens:
            (1) LCD:
                Screen ID: 1
                Device Name: primary
                Screen Type: Integrated
                Pixel Size: {1398, 2034}
            (2) TVOut:
                Screen ID: 2
                Device Name: external-0
                Screen Type: TVOut
                Pixel Size: {2007, 2853}
            (3) LCD-1:
                Screen ID: 3
                Device Name: primary-1
                Screen Type: Integrated
                Pixel Size: {2007, 2853}
        """
        let panels = SimulatorPanel.integrated(in: listing)
        XCTAssertEqual(panels.map(\.name), ["primary", "primary-1"])
        XCTAssertEqual(try SimulatorPanel.matching(panels, width: 1398, height: 2034), "primary")
        XCTAssertEqual(try SimulatorPanel.matching(panels, width: 2853, height: 2007), "primary-1")
        XCTAssertEqual(try SimulatorPanel.matching(panels, width: 2006, height: 2852), "primary-1")
        XCTAssertThrowsError(try SimulatorPanel.matching(panels, width: 810, height: 2034))
        XCTAssertThrowsError(try SimulatorPanel.matching(panels + panels, width: 1398, height: 2034))
    }

    func testDuoRejectsOnlySingleBlackSecondaryFrameWithoutSwitchingScreens() async throws {
        let device = try LabDevice(app: MatrixInspector().app)
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let script = try simulatorRecorder(in: root)
        let black = script.appendingPathExtension("mov")
        try await writeFrames([0], to: black, brightness: 0)
        do {
            _ = try await device.record(seconds: 1, display: "primary-1", movies: root, simulatorTool: script)
            XCTFail("An inactive screen must not be reported as a successful recording.")
        } catch let error as ToolError {
            XCTAssertTrue(error.message.contains("primary-1"))
            XCTAssertTrue(error.message.contains("black frame"))
            XCTAssertTrue(error.message.contains("unfold"))
            XCTAssertTrue(error.message.contains("Auto"))
        }
        // The fake recorder writes an argument log for every recording attempt.
        let files = try fm.contentsOfDirectory(at: root.appendingPathComponent("Voly"), includingPropertiesForKeys: nil)
        XCTAssertEqual(files.map(\.pathExtension), ["args"])
        let args = try String(contentsOf: XCTUnwrap(files.first), encoding: .utf8)
        XCTAssertTrue(args.contains("--display=primary-1\n"))

        // The primary display keeps its previous behavior. A black opening
        // frame on the second display also says nothing about the rest.
        try await LabDevice.preserveRecordingDuration(black, seconds: 1, display: "primary")
        let moving = root.appendingPathComponent("moving.mov")
        try await writeFrames([0, 128], to: moving)
        try await LabDevice.preserveRecordingDuration(moving, seconds: 1, display: "primary-1")
    }

    func testSimulatorRecordingRejectsWrongScreenAndCleansUpAfterAccessExpires() async throws {
        let mock = MatrixInspector()
        let device = try LabDevice(app: mock.app)
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let script = try simulatorRecorder(in: root)
        let folder = root.appendingPathComponent("Voly")
        for display in ["--force", "primary\n", "", "disconnected"] {
            do {
                _ = try await device.record(seconds: 1, display: display, movies: root, simulatorTool: script)
                XCTFail("Should never switch away from a requested screen")
            } catch let error as ToolError {
                if display == "disconnected" { XCTAssertTrue(error.message.contains("disconnected")) }
                else { XCTAssertFalse(fm.fileExists(atPath: folder.path)) }
            }
        }
        do {
            _ = try await device.record(seconds: 2, movies: root, simulatorTool: script) {
                if try !FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty { throw ToolError("Access expired") }
            }
            XCTFail("Recording was kept after access expired")
        } catch let error as ToolError {
            XCTAssertEqual(error.message, "Access expired")
        }
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    func testRevokingRecordingAccessDiscardsTheEmulatorFileBeforePull() async throws {
        let mock = MatrixInspector(android: true)
        let device = try LabDevice(app: mock.app) { _, args, _ in try await mock.execute(args) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            _ = try await device.record(seconds: 2, movies: root) {
                if await !mock.commands.isEmpty { throw ToolError("Access expired") }
            }
            XCTFail("Recording was kept after access expired")
        } catch let error as ToolError {
            XCTAssertEqual(error.message, "Access expired")
        }
        let commands = await mock.commands
        let remote = try XCTUnwrap(commands.first?.last)
        XCTAssertEqual(commands.count, 2)
        XCTAssertEqual(commands.last?.suffix(3), ["rm", "-f", remote])
        XCTAssertFalse(commands.contains { $0.contains("pull") })
    }

    func testGPXImportRejectsEntitiesAndInvalidPointsAndHandlesNamespaces() throws {
        let valid = #"<gpx xmlns="http://www.topografix.com/GPX/1/1"><trk><trkseg><trkpt lat="0" lon="179.999"/><trkpt lat="0" lon="-179.999"/></trkseg></trk></gpx>"#
        let points = try DeviceRoute.waypoints(gpx: Data(valid.utf8))
        XCTAssertEqual(try DeviceRoute.distanceInMeters(points: points), 222.4, accuracy: 0.1)
        let coordinates = try LabCoordinate.route(Arguments(["points":points]))
        let plan = try LabCoordinate.samples(coordinates, metersPerSecond: 20)
        XCTAssertEqual(plan.last?.seconds ?? 0, 11.12, accuracy: 0.02)
        XCTAssertTrue(plan.allSatisfy { abs($0.point.lon) > 179 })
        for invalid in ["<gpx/>", "<!DOCTYPE gpx><gpx/>", "<html/>", valid.replacingOccurrences(of: "179.999", with: "181")] {
            XCTAssertThrowsError(try DeviceRoute.waypoints(gpx: Data(invalid.utf8)))
        }
    }

    func testSimulatorCommandsTargetOnlySelectedAppAndCleanUpPayloadFile() async throws {
        let mock = MatrixInspector()
        let tools = mock.toolbox()
        let gpx = #"<gpx><rte><rtept lat="41" lon="29"/><rtept lat="41.01" lon="29.02"/></rte></gpx>"#
        let actions: [JSONValue] = [
            ["action":"push","payload":["aps":["alert":"Hi"]]], ["action":"launch","arguments":["-Flag","two words"]],
            ["action":"permission","service":"location","value":"reset"], ["action":"status_bar","value":"clean"],
            ["action":"route","gpx":.string(gpx),"speed":12], ["action":"clear_location"]
        ]
        for action in actions {
            let result = await tools.call("device_control", arguments: action)
            XCTAssertEqual(result?.isError, false, result?.text ?? "")
        }
        let commands = await mock.commands, push = await mock.status, arguments = await mock.launchArguments
        XCTAssertEqual(push, "Hi")
        XCTAssertEqual(arguments, ["-Flag","two words"])
        XCTAssertEqual(commands.count, 5)
        XCTAssertTrue(commands.allSatisfy { $0[0] == "simctl" && $0[2] == mock.app.simulatorUDID })
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(commands[0].last)))
        XCTAssertEqual(commands[1].suffix(3), ["reset","location","com.example.Storefront"])
        XCTAssertTrue(commands[2].contains("9:41"))
        XCTAssertEqual(commands[3].suffix(4), ["start","--speed=12.0","41.0,29.0","41.01,29.02"])
        XCTAssertEqual(commands[4].last, "clear")
    }
}
