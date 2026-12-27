import XCTest
import VolyProtocol
@testable import VolyHost

final class SimctlLauncherTests: XCTestCase {
    final class RecordingShell: ShellExecutor {
        struct Invocation {
            let executable: URL
            let arguments: [String]
            let environment: [String: String]?
        }
        nonisolated(unsafe) var invocations: [Invocation] = []
        nonisolated(unsafe) var stubbedExit: Int32 = 0
        nonisolated(unsafe) var stubbedStdout: String = "com.test.App: 12345\n"
        nonisolated(unsafe) var stubbedStderr: String = ""

        func run(executable: URL, arguments: [String], environment: [String: String]?) async throws -> ShellResult {
            invocations.append(.init(executable: executable, arguments: arguments, environment: environment))
            return ShellResult(
                exitCode: stubbedExit,
                stdout: Data(stubbedStdout.utf8),
                stderr: Data(stubbedStderr.utf8)
            )
        }
    }

    func test_launch_sets_SIMCTL_CHILD_DYLD_INSERT_LIBRARIES_in_environment() async throws {
        let shell = RecordingShell()
        let launcher = SimctlLauncher(shell: shell)
        _ = try await launcher.launch(
            deviceUDID: "UDID-1",
            bundleIdentifier: "com.test.App",
            dylibPath: URL(fileURLWithPath: "/a/b/VolyAgent.dylib")
        )

        XCTAssertEqual(shell.invocations.count, 1)
        let inv = shell.invocations[0]
        XCTAssertEqual(inv.executable.path, "/usr/bin/xcrun")
        XCTAssertEqual(inv.arguments, [
            "simctl", "launch", "--terminate-running-process", "UDID-1", "com.test.App"
        ])
        XCTAssertEqual(inv.environment?["SIMCTL_CHILD_DYLD_INSERT_LIBRARIES"], "/a/b/VolyAgent.dylib")
    }

    func test_launch_parses_pid_from_stdout() async throws {
        let shell = RecordingShell()
        shell.stubbedStdout = "com.test.App: 77777\n"
        let launcher = SimctlLauncher(shell: shell)
        let result = try await launcher.launch(
            deviceUDID: "UDID-1",
            bundleIdentifier: "com.test.App",
            dylibPath: URL(fileURLWithPath: "/a/b/VolyAgent.dylib")
        )
        XCTAssertEqual(result.pid, 77777)
        XCTAssertEqual(result.bundleIdentifier, "com.test.App")
    }

    func test_launch_throws_on_nonzero_exit() async throws {
        let shell = RecordingShell()
        shell.stubbedExit = 1
        shell.stubbedStderr = "nope"
        let launcher = SimctlLauncher(shell: shell)
        do {
            _ = try await launcher.launch(
                deviceUDID: "U", bundleIdentifier: "b",
                dylibPath: URL(fileURLWithPath: "/d")
            )
            XCTFail("expected throw")
        } catch SimctlLauncher.LauncherError.launchFailed(let code, let err) {
            XCTAssertEqual(code, 1)
            XCTAssertEqual(err, "nope")
        } catch {
            XCTFail("wrong error: \(error)")
        }
    }

    func testLaunchPreservesDeveloperLibrariesAndReplacesStaleVolyCopies() async throws {
        let shell = RecordingShell()
        let launcher = SimctlLauncher(shell: shell, inheritedLibraries:
            "/Tools/A.dylib:/old/VolyAgent.dylib::/Tools/B.dylib:/new/VolyAgent.dylib")
        let xctest = "SIMCTL_CHILD_XCTestBundleInjectPath"
        _ = try await launcher.launch(deviceUDID: "D", bundleIdentifier: "com.test.App",
            dylibPath: URL(fileURLWithPath: "/new/VolyAgent.dylib"),
            additionalEnvironment: [xctest: "/Tests/AppTests.xctest"])
        let env = try XCTUnwrap(shell.invocations.first?.environment)
        XCTAssertEqual(env["SIMCTL_CHILD_DYLD_INSERT_LIBRARIES"], "/Tools/A.dylib:/Tools/B.dylib:/new/VolyAgent.dylib")
        XCTAssertEqual(env[xctest], "/Tests/AppTests.xctest")
    }

    func testCaptureOffersTheSameAgentToBothLoadersInOneLaunch() async throws {
        let shell = RecordingShell()
        let helpers = "/Tools/A.dylib:/Tools/B.dylib"
        let launcher = SimctlLauncher(shell: shell, inheritedLibraries: helpers + ":/old/VolyAgent.dylib")
        let agent = URL(fileURLWithPath: "/Voly Runtime/current/VolyAgent.dylib")
        _ = try await launcher.launch(deviceUDID: "D", bundleIdentifier: "com.test.App",
                                      dylibPath: agent, capture: true)
        XCTAssertEqual(shell.invocations.count, 1, "A second launch can repeat startup requests")
        let launch = try XCTUnwrap(shell.invocations.first)
        XCTAssertEqual(launch.arguments, ["simctl", "launch", "--terminate-running-process", "D", "com.test.App"])
        let env = try XCTUnwrap(launch.environment)
        XCTAssertEqual(env["SIMCTL_CHILD_DYLD_INSERT_LIBRARIES"], helpers + ":" + agent.path)
        XCTAssertEqual(env["SIMCTL_CHILD_XCTestBundleInjectPath"], agent.path)

        // A simulator helper can rebuild the library list but still load the
        // XCTest path. Nothing should be persisted for a later normal launch.
        _ = try await launcher.launch(deviceUDID: "D", bundleIdentifier: "com.test.App", dylibPath: agent)
        XCTAssertNil(shell.invocations.last?.environment?["SIMCTL_CHILD_XCTestBundleInjectPath"])
    }

    func testCapturePreservesXCTestEnvironmentAndRunnerLaunches() async throws {
        let key = "SIMCTL_CHILD_XCTestBundleInjectPath"
        let librariesKey = "SIMCTL_CHILD_DYLD_INSERT_LIBRARIES"
        let agent = URL(fileURLWithPath: "/Voly/VolyAgent.dylib")
        let cases: [(String, [String: String])] = [
            ("com.test.App", [key: "/Xcode/libXCTestBundleInject.dylib"]),
            ("com.test.App", [key: ""]),
            ("com.test.App", ["SIMCTL_CHILD_XCTestConfigurationFilePath": "/Tests/run.xctestconfiguration"]),
            ("com.test.App", ["SIMCTL_CHILD_XCInjectBundleInto": "/Tests/App"]),
            ("com.test.App", [librariesKey: "/Xcode/libXCTestBundleInject.dylib"]),
            ("com.test.App.xctrunner", [:]),
            ("com.test.App.xctest", [:])
        ]
        for (bundle, settings) in cases {
            let shell = RecordingShell()
            shell.stubbedStdout = bundle + ": 1024"
            _ = try await SimctlLauncher(shell: shell, inheritedLibraries: "").launch(
                deviceUDID: "D", bundleIdentifier: bundle, dylibPath: agent,
                additionalEnvironment: settings, capture: true)
            let env = try XCTUnwrap(shell.invocations.first?.environment)
            XCTAssertEqual(env[key], settings[key], bundle)
            for (name, value) in settings where name != librariesKey { XCTAssertEqual(env[name], value) }
            XCTAssertEqual(env[librariesKey], (settings[librariesKey].map { $0 + ":" } ?? "") + agent.path)
            XCTAssertEqual(shell.invocations.count, 1)
        }
    }

    func testLaunchHonorsExplicitChildSettings() async throws {
        let shell = RecordingShell()
        let launcher = SimctlLauncher(shell: shell, inheritedLibraries: "/inherited.dylib")
        let key = "SIMCTL_CHILD_DYLD_INSERT_LIBRARIES"
        _ = try await launcher.launch(deviceUDID: "D", bundleIdentifier: "com.test.App",
            dylibPath: URL(fileURLWithPath: "/Voly Agent/VolyAgent.dylib"),
            additionalEnvironment: [key: "/test.dylib", "SIMCTL_CHILD_VOLY_DISABLE_NETWORK": "1"])
        XCTAssertEqual(shell.invocations.first?.environment?[key], "/test.dylib:/Voly Agent/VolyAgent.dylib")
    }

    func testOptOutAndExcludedAppsAreNotTerminated() async throws {
        let shell = RecordingShell()
        let launcher = SimctlLauncher(shell: shell)
        for flag in ["VOLY_DISABLE", "VOLY_DISABLE_NETWORK", "VOLY_AGENT_ENABLED", "excluded", "sdk"] {
            do {
                _ = try await launcher.launch(deviceUDID: "D", bundleIdentifier: "com.test.App",
                    dylibPath: URL(fileURLWithPath: "/agent"),
                    additionalEnvironment: ["SIMCTL_CHILD_" + flag: "1"],
                    arguments: flag == "sdk" ? ["--voly-agent-enabled"] : [],
                    policy: InjectionPolicy(excludedBundleIDs: flag == "excluded" ? ["com.test.App"] : []),
                    capture: true)
                XCTFail("Expected an opt-out for \(flag)")
            } catch SimctlLauncher.LauncherError.disabled { }
        }
        XCTAssertTrue(shell.invocations.isEmpty)
    }

    func testLaunchOnlyAcceptsPositivePIDFromRequestedBundle() async throws {
        let shell = RecordingShell()
        let launcher = SimctlLauncher(shell: shell)
        func launch(_ output: String) async throws -> Int32 {
            shell.stubbedStdout = output
            return try await launcher.launch(deviceUDID: "D", bundleIdentifier: "com.test.App",
                                             dylibPath: URL(fileURLWithPath: "/agent")).pid
        }
        let pid = try await launch("warning: 34\ncom.test.App: 123\nother: 900\n")
        XCTAssertEqual(pid, 123)
        for output in ["other: 900", "com.test.App: 0", "com.test.App: -1", "com.test.App: 9999999999999"] {
            do {
                _ = try await launch(output)
                XCTFail("Accepted invalid PID from \(output)")
            } catch SimctlLauncher.LauncherError.couldNotParsePid { }
        }
    }

    private let launch = SimctlLauncher.LaunchResult(deviceUDID: "D", bundleIdentifier: "com.test.App", pid: 73)

    func testHandshakeMustComeFromExactNewProcess() throws {
        func agent(device: String = "D", bundle: String = "com.test.App", pid: Int32? = 73) -> HandshakeAccepted {
            HandshakeAccepted(protocolVersion: 1, sessionID: UUID(), agentName: "Voly", agentVersion: "1",
                              bundleIdentifier: bundle, processName: "App", pid: pid, simulatorUDID: device)
        }
        XCTAssertNoThrow(try launch.validate(agent()))
        for wrong in [agent(device: "D2"), agent(bundle: "other"), agent(pid: 72), agent(pid: nil)] {
            XCTAssertThrowsError(try launch.validate(wrong))
        }
    }

    func testLaunchCaptureRequiresActiveTraceAndAcceptsAnEmptyTrace() throws {
        func reply(_ payload: String) -> Response { .debugResult(DebugAction(name: "trace_read", payload: payload)) }
        XCTAssertNoThrow(try launch.validateCapture(reply(#"{"paused":false,"observer_installed":true,"events":[]}"#)))
        XCTAssertThrowsError(try launch.validateCapture(.ack))
        for payload in [#"{"paused":true,"observer_installed":true,"events":[]}"#,
                        #"{"paused":false,"observer_installed":false,"events":[]}"#,
                        #"{"paused":false,"events":[]}"#, #"{"error":"disabled"}"#, "{}", "bad JSON"] {
            XCTAssertThrowsError(try launch.validateCapture(reply(payload)))
        }
    }

    @MainActor
    func testConfirmationWaitsForDelayedAgent() async throws {
        var attempts = 0
        try await launch.confirm(replacing: 72, pollInterval: .milliseconds(1), isAlive: { $0 == 73 }) {
            attempts += 1
            return attempts == 3
        }
        XCTAssertEqual(attempts, 3)
    }

    @MainActor
    func testConfirmationRejectsOldOrExitedProcess() async throws {
        do {
            try await launch.confirm(replacing: 73, isAlive: { _ in true }) { XCTFail(); return true }
            XCTFail("Reused old PID")
        } catch SimctlLauncher.LauncherError.sameProcess(73) { }
        do {
            try await launch.confirm(replacing: 72, isAlive: { _ in false }) { XCTFail(); return true }
            XCTFail("Reported success after process exit")
        } catch SimctlLauncher.LauncherError.processExited(73) { }
    }

    @MainActor
    func testConfirmationTimesOutForMissingAndUnresponsiveAgents() async throws {
        for stalled in [false, true] {
            do {
                try await launch.confirm(timeout: .milliseconds(20), isAlive: { _ in true }) {
                    if stalled { try await Task.sleep(for: .seconds(30)) }
                    return false
                }
                XCTFail("Reported successful capture without a handshake")
            } catch SimctlLauncher.LauncherError.agentTimeout("com.test.App", 73) { }
        }
    }

    @MainActor
    func testCancelledConfirmationDoesNotReportSuccess() async throws {
        let operation = Task { [launch] in
            try await launch.confirm(isAlive: { _ in true }) { false }
        }
        await Task.yield()
        operation.cancel()
        do {
            try await operation.value
            XCTFail("Cancelled launch reported success")
        } catch is CancellationError { }
    }
}
