@preconcurrency import AVFoundation
import Foundation

private struct LegacyDisplayRequired: Error {}

/// Simulator display names stay fixed when a Duo changes posture. Match the
/// foreground scene to an integrated panel, ignoring external monitors and
/// the power state of the framebuffer ports (both ports can report "On").
struct SimulatorPanel {
    let name: String
    let pixels: [Double]

    static func integrated(in listing: String) -> [Self] {
        listing.components(separatedBy: "Screen ID:").dropFirst().compactMap { block in
            let lines = block.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            guard lines.contains("Screen Type: Integrated") else { return nil }
            func value(_ key: String) -> String {
                guard let line = lines.first(where: { $0.hasPrefix(key) }) else { return "" }
                return line.dropFirst(key.count).trimmingCharacters(in: .whitespaces)
            }
            let size = value("Pixel Size:").trimmingCharacters(in: CharacterSet(charactersIn: "{}"))
            let dimensions = size.split(separator: ",").compactMap {
                Double($0.trimmingCharacters(in: .whitespaces))
            }
            return Self(name: value("Device Name:"), pixels: dimensions.sorted())
        }
    }

    static func matching(_ panels: [Self], width: Double, height: Double) throws -> String {
        let size = [width, height].sorted()
        let matches = panels.filter { panel in
            panel.pixels.count == 2 && zip(panel.pixels, size).allSatisfy {
                $0 > 0 && $1 > 0 && abs($0 - $1) <= 1
            }
        }
        guard matches.count == 1, let panel = matches.first, !panel.name.isEmpty else {
            throw ToolError("Could not identify the app’s screen. Show the app full screen or choose a specific display.")
        }
        return panel.name
    }
}

extension LabDevice {
    func record(seconds: Int, display: String = "primary", movies: URL? = nil,
                simulatorTool: URL = URL(fileURLWithPath: "/usr/bin/xcrun"),
                authorize: @escaping @Sendable () async throws -> Void = {}) async throws -> URL {
        guard (1...60).contains(seconds) else { throw ToolError("Choose a recording length from 1 to 60 seconds.") }
        if android {
            // adb shell reparses its arguments. A physical ID must be decimal,
            // and can exceed the precision of an MCP client's JSON numbers.
            guard display == "primary" || (display.range(of: #"^[0-9]{1,20}\z"#, options: .regularExpression) != nil
                && UInt64(display) != nil) else {
                throw ToolError("Choose primary or a decimal Android physical display ID.")
            }
        } else if display.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z"#, options: .regularExpression) == nil {
            throw ToolError("Choose a Simulator screen name, ID or UUID, such as primary or primary-1.")
        }
        try Task.checkCancellation()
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
                    let target = display == "primary" ? [] : ["--display-id", display]
                    try await adb(["shell", "screenrecord", "--time-limit", String(seconds)] + target + [remote],
                                  timeout: Double(seconds + 12))
                    try Task.checkCancellation()
                    try await authorize()
                    try await adb(["pull", remote, movie.path], timeout: 35)
                } catch {
                    _ = await Task.detached { try? await adb(["shell", "rm", "-f", remote]) }.value
                    throw error
                }
                _ = try await Task.detached { try await adb(["shell", "rm", "-f", remote]) }.value
            } else {
                do {
                    try await recordSimulator(simulatorTool, display: display, seconds: seconds, to: movie, authorize: authorize)
                } catch is LegacyDisplayRequired {
                    try Task.checkCancellation()
                    try await authorize()
                    try? fm.removeItem(at: movie)
                    try await recordSimulator(simulatorTool, display: "internal", seconds: seconds, to: movie, authorize: authorize)
                }
                try Task.checkCancellation()
                try await authorize()
                try await Self.preserveRecordingDuration(movie, seconds: seconds, display: display)
            }
            try Task.checkCancellation()
            try await authorize()
            guard let size = try? movie.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else {
                throw ToolError("The device did not capture any video frames.")
            }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: movie.path)
            return movie
        } catch {
            try? fm.removeItem(at: movie)
            throw error
        }
    }

    /// simctl can stop emitting samples while the display is still, even
    /// producing a one-frame movie. Remux the compressed frames with their
    /// original timestamps and explicitly end the final sample at the target.
    static func preserveRecordingDuration(_ movie: URL, seconds: Int, display: String = "primary") async throws {
        let asset = AVURLAsset(url: movie)
        let failure = ToolError("The simulator could not finalize the video for the requested duration.")
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw failure }
        let range = try await track.load(.timeRange)
        let duration = CMTime(value: Int64(seconds), timescale: 1)
        let tolerance = CMTime(value: 1, timescale: 60)
        guard range.isValid && range.duration.isNumeric else { throw failure }
        // A simctl movie can have a long edit list but short media samples.
        // AVFoundation reports the full edit duration while other players
        // stop at the last encoded sample. Always finalize the stream time.
        let end = range.start + max(range.duration, duration)

        let temporary = movie.deletingPathExtension().appendingPathExtension("extended.mov")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let reader = try AVAssetReader(asset: asset)
        let source = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        source.alwaysCopiesSampleData = false
        let writer = try AVAssetWriter(outputURL: temporary, fileType: .mov)
        guard let format = try await track.load(.formatDescriptions).first else { throw failure }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        input.transform = try await track.load(.preferredTransform)
        input.mediaTimeScale = try await track.load(.naturalTimeScale)
        guard reader.canAdd(source), writer.canAdd(input) else { throw failure }
        reader.add(source)
        writer.add(input)
        defer {
            if reader.status == .reading { reader.cancelReading() }
            if writer.status == .writing { writer.cancelWriting() }
        }
        guard reader.startReading(), writer.startWriting() else { throw failure }
        writer.startSession(atSourceTime: range.start)
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        func append(_ sample: CMSampleBuffer) async throws {
            try Task.checkCancellation()
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing, ContinuousClock.now < deadline else { throw failure }
                try await Task.sleep(for: .milliseconds(5))
            }
            guard input.append(sample) else { throw failure }
        }
        var frameCount = 0
        while let sample = source.copyNextSampleBuffer() {
            // Discard the reader's old end-of-media marker.
            guard sample.numSamples > 0 else { continue }
            try await append(sample)
            frameCount += sample.numSamples
        }
        guard reader.status == .completed, frameCount > 0 else { throw failure }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: end, decodeTimeStamp: end)
        var marker: CMSampleBuffer?
        guard CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: true, makeDataReadyCallback: nil,
            refcon: nil, formatDescription: nil, sampleCount: 0, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &marker) == noErr, let marker else { throw failure }
        CMSetAttachment(marker, key: kCMSampleBufferAttachmentKey_EndsPreviousSampleDuration,
                        value: kCFBooleanTrue, attachmentMode: kCMAttachmentMode_ShouldNotPropagate)
        try await append(marker)
        writer.endSession(atSourceTime: end)
        input.markAsFinished()
        await writer.finishWriting()
        try Task.checkCancellation()
        let finalized = AVURLAsset(url: temporary)
        guard writer.status == .completed, try await finalized.load(.duration) >= duration - tolerance else {
            throw failure
        }
        if frameCount == 1, !["primary", "primary-0", "internal"].contains(display.lowercased()),
           let track = try await finalized.loadTracks(withMediaType: .video).first,
           isBlackFrame(asset: finalized, track: track) {
            throw ToolError("Display \(display) returned only one black frame. Activate the selected display. For iPhone Duo, unfold for the inner screen or choose Auto to record the app’s screen.")
        }
        _ = try FileManager.default.replaceItemAt(movie, withItemAt: temporary)
    }

    /// An inactive Duo screen can produce a valid movie with one black frame.
    /// A still UI is valid. Discard only a fully decoded, entirely black frame.
    private static func isBlackFrame(asset: AVAsset, track: AVAssetTrack) -> Bool {
        guard let decoder = try? AVAssetReader(asset: asset) else { return false }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        guard decoder.canAdd(output) else { return false }
        decoder.add(output)
        guard decoder.startReading() else { return false }
        defer { if decoder.status == .reading { decoder.cancelReading() } }
        guard let frame = output.copyNextSampleBuffer()?.imageBuffer,
              CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(frame, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(frame) else { return false }
        let width = CVPixelBufferGetWidth(frame), height = CVPixelBufferGetHeight(frame)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(frame)
        guard width > 0, height > 0, bytesPerRow >= width * 4 else { return false }
        // Lossy H.264 can decode solid black as 0–2 out of 255. Check every
        // visible RGB channel, ignoring alpha and any padding after the row.
        for y in 0..<height {
            let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
            for x in stride(from: 0, to: width * 4, by: 4) {
                if row[x] > 2 || row[x + 1] > 2 || row[x + 2] > 2 { return false }
            }
        }
        return true
    }

    /// simctl needs SIGINT to finish writing the movie. Count from the first
    /// frame rather than launch so a slow simulator can record short clips.
    private func recordSimulator(_ tool: URL, display: String, seconds: Int, to movie: URL,
                                 authorize: @Sendable () async throws -> Void) async throws {
        let process = Process()
        process.executableURL = tool
        process.arguments = ["simctl", "io", id, "recordVideo", "--codec=h264", "--display=\(display)", movie.path]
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
            var nextCheck = ContinuousClock.now.advanced(by: .seconds(1))
            while true {
                try await Task.sleep(for: .milliseconds(100))
                let status = try String(contentsOf: log, encoding: .utf8)
                guard process.isRunning, ContinuousClock.now < deadline else {
                    if !process.isRunning, display == "primary", !status.localizedCaseInsensitiveContains("Recording started"),
                       SimulatorDisplay.needsLegacyPrimary(status) { throw LegacyDisplayRequired() }
                    throw ToolError("Could not record display \(display). Select a powered screen. \(status.prefix(250))")
                }
                if status.localizedCaseInsensitiveContains("Recording started") { break }
                if ContinuousClock.now >= nextCheck {
                    try await authorize()
                    nextCheck = ContinuousClock.now.advanced(by: .seconds(1))
                }
            }
            let end = ContinuousClock.now.advanced(by: .seconds(seconds))
            while ContinuousClock.now < end {
                try await Task.sleep(until: min(end, ContinuousClock.now.advanced(by: .seconds(1))), clock: .continuous)
                try await authorize()
                guard process.isRunning else { throw ToolError("Recording stopped early on display \(display).") }
            }
            process.interrupt()
            let finish = ContinuousClock.now.advanced(by: .seconds(15))
            while process.isRunning, ContinuousClock.now < finish { try await Task.sleep(for: .milliseconds(100)) }
            guard !process.isRunning, process.terminationStatus == 0 else {
                throw ToolError("The simulator could not finalize the recording.")
            }
        } catch {
            // Cancellation also cancels sleeps. Reap simctl independently
            // before removing partial output or releasing the device lock.
            if process.isRunning {
                await Task.detached {
                    guard process.isRunning else { return }
                    process.terminate()
                    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
                    while process.isRunning, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
                    if process.isRunning {
                        kill(process.processIdentifier, SIGKILL)
                        let limit = ContinuousClock.now.advanced(by: .seconds(1))
                        while process.isRunning, ContinuousClock.now < limit { try? await Task.sleep(for: .milliseconds(50)) }
                    }
                }.value
            }
            throw error
        }
    }
}
