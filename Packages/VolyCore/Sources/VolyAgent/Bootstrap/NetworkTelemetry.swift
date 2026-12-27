#if targetEnvironment(simulator) && canImport(UIKit)
import UIKit
import Darwin

/// Runs only while the developer polls telemetry. Frame gaps are an indication
/// of main-thread stalls, not stack samples or proof of the cause of a hang.
@MainActor
final class VolyTelemetry: NSObject {
    static let shared = VolyTelemetry()
    private var displayLink: CADisplayLink?
    private var previousSample: (time: CFTimeInterval, cpu: Double)?
    private var previousFrame: CFTimeInterval?
    private var frames = 0
    private var worstGap = 0.0
    private var lastPoll = 0.0

    func sample() -> String {
        let now = CACurrentMediaTime()
        lastPoll = now
        if displayLink == nil {
            let link = CADisplayLink(target: self, selector: #selector(tick))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
        let seconds = Self.cpuSeconds()
        let dt = previousSample.map { now - $0.time } ?? 0
        var cpu = 0.0
        if let previousSample, dt > 0 {
            cpu = max(0, (seconds - previousSample.cpu) * 100 / dt)
        }
        let result: [String: Any] = [
            "cpu": cpu, "memory_mb": Self.residentMemory(),
            "fps": dt > 0 ? Double(frames) / dt : 0,
            "hang_ms": worstGap * 1000, "warming_up": previousSample == nil
        ]
        previousSample = (now, seconds)
        frames = 0
        worstGap = 0
        if let data = try? JSONSerialization.data(withJSONObject: result) {
            return String(decoding: data, as: UTF8.self)
        }
        return #"{"error":"No performance sample."}"#
    }

    @objc private func tick() {
        let now = CACurrentMediaTime()
        if now - lastPoll > 5 {
            displayLink?.invalidate()
            displayLink = nil
            previousFrame = nil
            previousSample = nil
            worstGap = 0
            frames = 0
            return
        }
        if UIApplication.shared.applicationState != .active {
            previousFrame = nil
            return
        }
        if let previousFrame, now - previousFrame >= 0.25 {
            worstGap = max(worstGap, now - previousFrame)
        }
        previousFrame = now
        frames += 1
    }

    private static func cpuSeconds() -> Double {
        var stats = rusage()
        guard getrusage(RUSAGE_SELF, &stats) == 0 else { return 0 }
        return Double(stats.ru_utime.tv_sec + stats.ru_stime.tv_sec)
            + Double(Int64(stats.ru_utime.tv_usec) + Int64(stats.ru_stime.tv_usec)) / 1_000_000
    }

    private static func residentMemory() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.stride)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : 0
    }
}
#endif
