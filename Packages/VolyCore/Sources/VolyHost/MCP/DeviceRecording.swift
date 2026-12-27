import Foundation

extension LabDevice {
    func record(seconds: Int, movies: URL? = nil,
                authorize: @escaping @Sendable () async throws -> Void = {}) async throws -> URL {
        try await authorize()
        let fm = FileManager.default
        let directory = (movies ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Movies"))
            .appendingPathComponent("Voly", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let name = "Voly-" + UUID().uuidString
        let movie = directory.appendingPathComponent(name + (android ? ".mp4" : ".mov"))
        do {
            if android {
                let remote = "/sdcard/\(name).mp4"
                do {
                    try await adb(["shell", "screenrecord", "--time-limit", String(seconds), remote], timeout: Double(seconds + 12))
                    try Task.checkCancellation()
                    try await authorize()
                    try await adb(["pull", remote, movie.path], timeout: 35)
                } catch {
                    _ = await Task.detached { try? await adb(["shell", "rm", "-f", remote]) }.value
                    throw error
                }
                try await adb(["shell", "rm", "-f", remote])
            } else {
                try await recordSimulator(seconds: seconds, to: movie, authorize: authorize)
            }
            try Task.checkCancellation()
            try await authorize()
            guard let size = try movie.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else {
                throw ToolError("The device did not capture any video frames.")
            }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: movie.path)
            return movie
        } catch {
            try? fm.removeItem(at: movie)
            throw error
        }
    }

    /// simctl needs SIGINT to finish writing the movie. Count from the first
    /// frame rather than launch so a slow simulator can record short clips.
    private func recordSimulator(seconds: Int, to movie: URL,
                                 authorize: @Sendable () async throws -> Void) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["simctl", "io", id, "recordVideo", "--codec=h264", movie.path]
        process.standardOutput = FileHandle.nullDevice
        let log = movie.appendingPathExtension("log")
        guard FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw ToolError("Could not create a recording in Movies/Voly.")
        }
        defer { try? FileManager.default.removeItem(at: log) }
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }
        process.standardError = output
        try process.run()
        do {
            let deadline = ContinuousClock.now.advanced(by: .seconds(12))
            while true {
                try await Task.sleep(for: .milliseconds(100))
                let status = try String(contentsOf: log, encoding: .utf8)
                guard process.isRunning, ContinuousClock.now < deadline else {
                    throw ToolError("Simulator could not start recording. \(status.prefix(250))")
                }
                if status.localizedCaseInsensitiveContains("Recording started") { break }
            }
            let end = ContinuousClock.now.advanced(by: .seconds(seconds))
            while ContinuousClock.now < end {
                try await Task.sleep(until: min(end, ContinuousClock.now.advanced(by: .seconds(1))), clock: .continuous)
                try await authorize()
            }
            guard process.isRunning else { throw ToolError("Recording stopped early.") }
            process.interrupt()
            let finish = ContinuousClock.now.advanced(by: .seconds(15))
            while process.isRunning, ContinuousClock.now < finish { try await Task.sleep(for: .milliseconds(100)) }
            guard !process.isRunning, process.terminationStatus == 0 else {
                throw ToolError("The simulator could not finalize the recording.")
            }
        } catch {
            if process.isRunning { process.terminate() }
            throw error
        }
    }
}
