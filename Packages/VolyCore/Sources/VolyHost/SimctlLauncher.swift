import Foundation
import VolyProtocol

public struct SimctlLauncher {
    public enum LauncherError: Error, Equatable, LocalizedError {
        case launchFailed(code: Int32, stderr: String)
        case couldNotParsePid(stdout: String)
        case disabled(String)
        case sameProcess(Int32)
        case processExited(Int32)
        case agentTimeout(String, Int32)
        case wrongAgent(Int32)
        case captureUnavailable

        public var errorDescription: String? {
            switch self {
            case .launchFailed(let code, let stderr):
                return "Simulator launch failed (\(code)). \(stderr)"
            case .couldNotParsePid:
                return "Simulator did not report a valid PID for the requested app. Check list_apps."
            case .disabled(let reason):
                return "Voly did not restart the app. \(reason)"
            case .sameProcess(let pid):
                return "Simulator returned the old process (PID \(pid)). Startup capture cannot be confirmed."
            case .processExited(let pid):
                return "The new app process (PID \(pid)) exited before Voly could connect. Check its launch log."
            case .agentTimeout(let bundle, let pid):
                return """
                    \(bundle) launched (PID \(pid)), but Voly could not verify its agent in time. \
                    Check for a paused debugger, VOLY_DISABLE or a competing simulator launch tool. \
                    Try a clean simulator with your debug build.
                    """
            case .wrongAgent(let pid):
                return "The agent did not confirm the expected app, simulator and PID \(pid)."
            case .captureUnavailable:
                return "The agent connected but could not confirm startup network observation. Check VOLY_DISABLE_NETWORK, competing instrumentation and the agent version."
            }
        }
    }

    public struct LaunchResult: Equatable, Sendable {
        public let deviceUDID: String
        public let bundleIdentifier: String
        public let pid: Int32

        public func validate(_ handshake: HandshakeAccepted) throws {
            guard !handshake.isAndroid, handshake.pid == pid, handshake.bundleIdentifier == bundleIdentifier,
                  handshake.simulatorUDID == deviceUDID else { throw LauncherError.wrongAgent(pid) }
        }

        /// Probe status without reading any of the app's actual request records.
        public static let captureProbe = Command.debugAction(DebugAction(
            name: "trace_read", payload: #"{"after":9223372036854775807,"limit":1}"#
        ))

        public func validateCapture(_ response: Response) throws {
            guard case .debugResult(let result) = response, result.name == "trace_read",
                  let status = try? JSONValue.parse(Data(result.payload.utf8)),
                  status["error"] == nil, status["events"]?.arrayValue != nil, status["paused"] == false,
                  status["observer_installed"] == true
            else { throw LauncherError.captureUnavailable }
        }

        /// simctl only confirms that a process started. Keep the whole discovery,
        /// handshake and optional capture check bounded, even at a breakpoint.
        @MainActor
        public func confirm(
            replacing previousPID: Int32? = nil, timeout: Duration = .seconds(20),
            pollInterval: Duration = .milliseconds(300),
            isAlive: @escaping (Int32) -> Bool = PortFileWatcher.kernelPidCheck,
            probe: @escaping @MainActor () async throws -> Bool
        ) async throws {
            guard previousPID != pid else { throw LauncherError.sameProcess(pid) }
            try Task.checkCancellation()
            let (stream, continuation) = AsyncThrowingStream<Void, Error>.makeStream()
            let verification = Task {
                do {
                    while !Task.isCancelled {
                        guard isAlive(pid) else { throw LauncherError.processExited(pid) }
                        if try await probe() {
                            continuation.finish()
                            return
                        }
                        try await Task.sleep(for: pollInterval)
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            let timer = Task {
                try await Task.sleep(for: timeout)
                continuation.finish(throwing: LauncherError.agentTimeout(bundleIdentifier, pid))
            }
            defer { verification.cancel(); timer.cancel() }
            for try await _ in stream {}
            try Task.checkCancellation()
        }
    }

    public let shell: ShellExecutor
    public let xcrunURL: URL
    private let inheritedLibraries: String

    private static let librariesKey = "SIMCTL_CHILD_DYLD_INSERT_LIBRARIES"

    public init(shell: ShellExecutor = SystemShellExecutor(),
                xcrunURL: URL = URL(fileURLWithPath: "/usr/bin/xcrun"),
                inheritedLibraries: String = ProcessInfo.processInfo.environment["SIMCTL_CHILD_DYLD_INSERT_LIBRARIES"] ?? "") {
        self.shell = shell
        self.xcrunURL = xcrunURL
        self.inheritedLibraries = inheritedLibraries
    }

    public func launch(deviceUDID: String,
                       bundleIdentifier: String,
                       dylibPath: URL,
                       additionalEnvironment: [String: String] = [:],
                       arguments: [String] = [],
                       policy: InjectionPolicy = InjectionPolicy(),
                       capture: Bool = false) async throws -> LaunchResult {
        guard policy.allows(bundleIdentifier: bundleIdentifier) else {
            throw LauncherError.disabled("Check the simulator app allow list and exclusions.")
        }
        var env = additionalEnvironment
        let settings = ProcessInfo.processInfo.environment.merging(env) { _, value in value }
        guard settings["SIMCTL_CHILD_VOLY_DISABLE"] != "1" else {
            throw LauncherError.disabled("The launch environment sets VOLY_DISABLE=1.")
        }
        guard settings["SIMCTL_CHILD_VOLY_AGENT_ENABLED"] != "1", !arguments.contains("--voly-agent-enabled") else {
            throw LauncherError.disabled("This launch uses the linked SDK agent.")
        }
        if capture && settings["SIMCTL_CHILD_VOLY_DISABLE_NETWORK"] == "1" {
            throw LauncherError.disabled("The launch environment sets VOLY_DISABLE_NETWORK=1.")
        }
        // Keep other simulator tools in their original order. An older Voly
        // path may already be present after an upgrade. Load one copy only.
        let existing = env[Self.librariesKey] ?? inheritedLibraries
        var libraries = existing.split(separator: ":").map(String.init).filter {
            $0 != dylibPath.path && ($0 as NSString).lastPathComponent != VolyRuntimeStager.agentFileName
        }
        libraries.append(dylibPath.path)
        env[Self.librariesKey] = libraries.joined(separator: ":")
        // Some simulator launch helpers rebuild the insert list and also load
        // the path from XCTestBundleInjectPath. Offer the same staged image
        // through both channels on this single, explicit capture launch.
        // Neither an existing test runner nor a normal relaunch should change.
        if capture && !Self.hasTestContext(settings, libraries: libraries, bundleID: bundleIdentifier) {
            env["SIMCTL_CHILD_XCTestBundleInjectPath"] = dylibPath.path
        }
        let args = [
            "simctl", "launch", "--terminate-running-process",
            deviceUDID, bundleIdentifier,
        ] + arguments
        let result = try await shell.run(executable: xcrunURL, arguments: args, environment: env)
        let stdout = String(data: result.stdout, encoding: .utf8) ?? ""
        let stderr = String(data: result.stderr, encoding: .utf8) ?? ""
        guard result.exitCode == 0 else {
            throw LauncherError.launchFailed(code: result.exitCode, stderr: stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        // Runtime warnings may contain unrelated numbers before or after the
        // PID. Never use a PID printed for a different bundle.
        let prefix = bundleIdentifier + ":"
        for line in stdout.split(whereSeparator: \.isNewline).reversed() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix(prefix),
                  let pid = Int32(trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)),
                  pid > 0 else { continue }
            return LaunchResult(deviceUDID: deviceUDID, bundleIdentifier: bundleIdentifier, pid: pid)
        }
        throw LauncherError.couldNotParsePid(stdout: stdout)
    }

    private static func hasTestContext(_ environment: [String: String], libraries: [String], bundleID: String) -> Bool {
        if bundleID.hasSuffix(".xctrunner") || bundleID.hasSuffix(".xctest") { return true }
        // A caller can intentionally pass an empty path. Preserve that too.
        if environment.keys.contains(where: {
            $0.hasPrefix("SIMCTL_CHILD_XCTest") || $0.hasPrefix("SIMCTL_CHILD_XCInjectBundle")
        }) { return true }
        return libraries.contains { ($0 as NSString).lastPathComponent == "libXCTestBundleInject.dylib" }
    }

    public func terminate(deviceUDID: String, bundleIdentifier: String) async {
        _ = try? await shell.run(
            executable: xcrunURL,
            arguments: ["simctl", "terminate", deviceUDID, bundleIdentifier],
            environment: nil
        )
    }
}
