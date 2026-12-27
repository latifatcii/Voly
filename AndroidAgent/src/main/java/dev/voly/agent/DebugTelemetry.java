package dev.voly.agent;

import android.os.Debug;
import android.os.Process;
import android.os.SystemClock;
import android.view.Choreographer;

import org.json.JSONObject;

/** Short sampling lease renewed by an explicit telemetry request. Main thread only. */
final class DebugTelemetry implements Choreographer.FrameCallback {
    private static final DebugTelemetry sampler = new DebugTelemetry();
    private long start, cpu, expires, lastFrame;
    private int frames;
    private double longest;

    static JSONObject sample() {
        return sampler.read();
    }

    private JSONObject read() {
        long now = SystemClock.elapsedRealtime();
        long currentCpu = Process.getElapsedCpuTime();
        long elapsed = now - start;
        boolean ready = start > 0 && now < expires && elapsed > 0;
        JSONObject out = Json.object();
        Json.put(out, "cpu", ready ? 100.0 * (currentCpu - cpu) / elapsed : 0.0);
        Json.put(out, "memory_mb", Debug.getPss() / 1024.0);
        Json.put(out, "fps", ready ? 1000.0 * frames / elapsed : 0.0);
        Json.put(out, "hang_ms", ready ? longest : 0.0);
        Json.put(out, "warming_up", !ready);
        if (!ready) {
            lastFrame = 0;
            Choreographer.getInstance().removeFrameCallback(this);
            Choreographer.getInstance().postFrameCallback(this);
        }
        start = now;
        expires = now + 5000;
        cpu = currentCpu;
        frames = 0;
        longest = 0;
        return out;
    }

    @Override public void doFrame(long time) {
        if (SystemClock.elapsedRealtime() >= expires) return;
        if (lastFrame != 0) {
            double interval = (time - lastFrame) / 1e6;
            if (interval >= 100) longest = Math.max(longest, interval);
        }
        lastFrame = time;
        frames++;
        Choreographer.getInstance().postFrameCallback(this);
    }
}
