package dev.voly.agent;

import android.os.Build;
import android.os.SystemClock;
import android.util.JsonReader;
import android.util.JsonToken;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.IOException;
import java.io.StringReader;
import java.net.CacheRequest;
import java.net.CacheResponse;
import java.net.HttpURLConnection;
import java.net.ResponseCache;
import java.net.URI;
import java.net.URLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.ArrayDeque;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.UUID;

/** Process-local event buffer. Never retains a request, query string, header or response. */
final class DebugNetwork {
    private DebugNetwork() {}

    static volatile boolean enabled;
    static volatile boolean sawOkHttp;
    private static final PlatformObserver platform = new PlatformObserver();
    private static final ArrayDeque<JSONObject> events = new ArrayDeque<>();
    private static final int CAPACITY = 512;
    private static long generation, schemaGeneration, dropped, sequence, clearedThrough;
    private static boolean paused, inspect;
    private static Mock mock;
    private static int delay;
    private static boolean offline;
    private static long throttleEnd;

    static synchronized void enable(boolean requested) {
        // The host must explicitly select an emulator. ART itself accepts
        // this debug agent only for debuggable processes.
        enabled = requested && ("ranchu".equals(Build.HARDWARE) || "goldfish".equals(Build.HARDWARE)
            || Build.PRODUCT.startsWith("sdk_gphone") || Build.PRODUCT.startsWith("sdk_phone"));
        if (!enabled) {
            clear();
            mock = null;
            sawOkHttp = paused = inspect = offline = false;
            delay = 0;
        }
        try {
            // Never replace an app-supplied cache or a platform HTTP cache.
            if (enabled && ResponseCache.getDefault() == null) ResponseCache.setDefault(platform);
            else if (!enabled && ResponseCache.getDefault() == platform) ResponseCache.setDefault(null);
        } catch (RuntimeException ignored) { /* The other transports still work. */ }
    }

    static synchronized JSONObject action(String name, String payload) {
        if (!enabled) return error("Debug tracing is available on opted-in Android emulators only.");
        if (payload.length() > 150000) return error("Request too large.");
        try {
            JSONObject args = new JSONObject(payload);
            expire();
            switch (name) {
                case "trace_read":
                    return read(args);
                case "trace_clear":
                    clear();
                    break;
                case "trace_pause":
                    if (!args.has("paused")) throw new IllegalArgumentException();
                    boolean pause = flag(args, "paused", false);
                    boolean inspectJson = flag(args, "inspect_json", inspect);
                    if (pause != paused) generation++;
                    paused = pause;
                    if (inspectJson != inspect) {
                        inspect = inspectJson;
                        schemaGeneration++;
                        if (!inspect) {
                            for (JSONObject event : events) event.remove("shape");
                        }
                    }
                    break;
                case "mock_set":
                    mock = new Mock(args);
                    break;
                case "mock_clear":
                    if (mock != null && args.has("rule_id") && !args.getString("rule_id").equals(mock.id))
                        return error("Rule changed. The active rule was left untouched.");
                    mock = null;
                    break;
                case "throttle":
                    int value = bounded(args, "delay_ms", 0, 0, 10000);
                    boolean fail = flag(args, "offline", false);
                    throttleEnd = expiry(args);
                    delay = value;
                    offline = fail;
                    break;
                case "telemetry":
                    return DebugTelemetry.sample();
                default:
                    return error("Unknown debug command.");
            }
            return read(new JSONObject(), 0);
        } catch (JSONException | IllegalArgumentException badInput) {
            return error("Invalid debug arguments. Use a plain host, path without query, valid HTTP status and bounded timings.");
        }
    }

    private static JSONObject error(String message) {
        return Json.put(Json.object(), "error", message);
    }

    private static void clear() {
        generation++;
        clearedThrough = sequence;
        dropped = 0;
        events.clear();
    }

    private static void expire() {
        long now = SystemClock.elapsedRealtime();
        if (mock != null && now >= mock.deadline) mock = null;
        if (now >= throttleEnd) {
            delay = 0;
            offline = false;
        }
    }

    private static long expiry(JSONObject args) throws JSONException {
        return SystemClock.elapsedRealtime() + bounded(args, "ttl_seconds", 60, 1, 300) * 1000L;
    }

    private static boolean flag(JSONObject args, String key, boolean fallback) throws JSONException {
        if (!args.has(key)) return fallback;
        if (!(args.get(key) instanceof Boolean)) throw new IllegalArgumentException();
        return args.getBoolean(key);
    }

    private static String text(JSONObject args, String key) throws JSONException {
        if (!(args.get(key) instanceof String)) throw new IllegalArgumentException();
        return args.getString(key);
    }

    private static int bounded(JSONObject args, String key, int fallback, int min, int max) throws JSONException {
        if (!args.has(key)) return fallback;
        Object number = args.get(key);
        int n = args.getInt(key);
        if (!(number instanceof Number) || ((Number) number).doubleValue() != n || n < min || n > max)
            throw new IllegalArgumentException();
        return n;
    }

    private static JSONObject read(JSONObject args) {
        return read(args, Math.max(1, Math.min(200, args.optInt("limit", 200))));
    }

    private static JSONObject read(JSONObject args, int limit) {
        long after = Math.max(0, args.optLong("after", 0));
        int skip = args.has("after") ? 0 : Math.max(0, events.size() - limit);
        JSONArray rows = new JSONArray();
        for (JSONObject event : events) {
            if (rows.length() == limit) break;
            if (skip > 0) { skip--; continue; }
            if (event.optLong("id") > after) rows.put(event);
        }
        JSONObject answer = Json.put(Json.object(), "events", rows);
        Json.put(answer, "cleared_through", clearedThrough);
        Json.put(answer, "dropped", dropped);
        Json.put(answer, "paused", paused);
        Json.put(answer, "inspect_json", inspect);
        Json.put(answer, "coverage",
            (sawOkHttp ? "OkHttp observed" : "Waiting for supported OkHttp calls")
            + " · Mocks and delay only for OkHttp · HttpURLConnection cache callbacks only"
            + " · No native sockets, WebView or pre-attach history");
        Json.put(answer, "delay_ms", delay);
        Json.put(answer, "offline", offline);
        if (mock != null) {
            JSONObject m = Json.put(Json.object(), "method", mock.method);
            Json.put(m, "rule_id", mock.id);
            Json.put(m, "host", mock.host);
            Json.put(m, "path", safePath(mock.path));
            Json.put(m, "hits", mock.hits);
            Json.put(m, "active", !mock.once || !mock.claimed);
            Json.put(m, "once", mock.once);
            Json.put(m, "status", mock.status);
            Json.put(answer, "mock", m);
        }
        return answer;
    }

    static final class Mock {
        final String method, host, path, id;
        final int status, delay;
        final byte[] body;
        final boolean once, timeout;
        final long deadline;
        boolean claimed;
        int hits;

        Mock(JSONObject input) throws JSONException {
            method = text(input, "method").toUpperCase(Locale.ROOT);
            host = text(input, "host").toLowerCase(Locale.ROOT);
            path = text(input, "path");
            id = input.has("rule_id") ? text(input, "rule_id") : UUID.randomUUID().toString();
            timeout = flag(input, "timeout", false);
            once = flag(input, "once", true);
            if (!input.has("status")) throw new IllegalArgumentException();
            status = bounded(input, "status", 200, 200, 599);
            delay = bounded(input, "delay_ms", 0, 0, 10000);
            deadline = expiry(input);
            String json = input.has("body") ? text(input, "body") : "{}";
            body = json.getBytes(StandardCharsets.UTF_8);
            if (!method.matches("GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS")
                || !host.matches("[a-z0-9][a-z0-9.-]{0,252}") || !path.startsWith("/")
                || path.getBytes(StandardCharsets.UTF_8).length > 1024 || path.matches("(?s).*[\\s*?#].*")
                || !id.matches("[a-zA-Z0-9_.-]{1,100}") || body.length > 32768)
                throw new IllegalArgumentException();
            if (!json.isEmpty()) validateJSON(json);
        }

        private static void validateJSON(String json) {
            // The wrapper lets JsonReader accept a single JSON scalar as well.
            try (JsonReader reader = new JsonReader(new StringReader("[" + json + "]"))) {
                reader.beginArray();
                if (!reader.hasNext()) throw new IllegalArgumentException();
                reader.skipValue();
                reader.endArray();
                if (reader.peek() != JsonToken.END_DOCUMENT) throw new IllegalArgumentException();
            } catch (IOException | IllegalStateException malformed) {
                throw new IllegalArgumentException();
            }
        }

        boolean matches(String verb, URL url) {
            if ((once && claimed) || !method.equals(verb) || !path.equals(url.getPath())) return false;
            return host.equalsIgnoreCase(url.getHost());
        }
    }

    /** A bounded, redacted ticket; no inputs are kept after the callback returns. */
    static final class Call {
        final String method, host, path;
        final long started = SystemClock.elapsedRealtimeNanos();
        final long epoch = generation;
        final long schemaEpoch = schemaGeneration;
        final Mock rule;
        final int latency;
        final boolean disconnected, record, shape;

        Call(String verb, URL url, boolean canMock) {
            method = verb.matches("GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS|TRACE|CONNECT") ? verb : "OTHER";
            String h = url.getHost();
            host = h.length() <= 255 ? h : ":host";
            path = safePath(url.getPath());
            rule = canMock && mock != null && mock.matches(verb, url) ? mock : null;
            // Reserve once before sleeping. Interrupted or failed delivery is
            // still a consumed rule, but it is not proof of a simulated result.
            if (rule != null) rule.claimed = true;
            latency = rule != null ? rule.delay : canMock ? delay : 0;
            disconnected = rule == null && canMock && offline;
            record = !paused;
            shape = record && inspect;
        }
    }

    static synchronized Call begin(String method, URL url, boolean canMock) {
        if (!enabled) return null;
        expire();
        if (paused && (!canMock || (mock == null && delay == 0 && !offline))) return null;
        return new Call(method, url, canMock);
    }

    static synchronized boolean shouldInspect(Call call) {
        return enabled && call.shape && inspect && !paused
            && call.epoch == generation && call.schemaEpoch == schemaGeneration;
    }

    static void complete(Call call, int status, long size, String failure, String shape) {
        complete(call, status, size, failure, shape, false);
    }

    static synchronized void complete(Call call, int status, long size, String failure, String shape, boolean delivered) {
        boolean simulated = delivered && call != null && call.rule != null;
        if (simulated) call.rule.hits++;
        if (call == null || !enabled || !call.record || call.epoch != generation || paused) return;
        JSONObject event = Json.put(Json.object(), "id", ++sequence);
        Json.put(event, "time_ms", System.currentTimeMillis());
        Json.put(event, "method", call.method);
        Json.put(event, "host", call.host);
        Json.put(event, "path", call.path);
        Json.put(event, "duration_ms", (SystemClock.elapsedRealtimeNanos() - call.started) / 1e6);
        Json.put(event, "status", status);
        Json.put(event, "bytes", Math.max(0, size));
        Json.put(event, "mocked", simulated);
        if (simulated) Json.put(event, "rule_id", call.rule.id);
        Json.put(event, "error", failure);
        if (shape != null && shape.length() <= 2048 && shouldInspect(call)) Json.put(event, "shape", shape);
        if (events.size() == CAPACITY) { events.removeFirst(); dropped++; }
        events.addLast(event);
    }

    static String safePath(String path) {
        if (path == null || path.isEmpty()) return "/";
        StringBuilder safe = new StringBuilder();
        boolean hideNext = false;
        for (String segment : path.substring(1).split("/", 24)) {
            if (safe.length() > 240) { safe.append("/…"); break; }
            boolean literal = segment.matches("[a-zA-Z_-]{0,24}|v[0-9]{1,3}");
            safe.append('/').append(literal && !hideNext ? segment : ":id");
            hideNext = segment.toLowerCase(Locale.ROOT).matches(
                "tokens?|auth|verify|invite|password|reset|secret|keys?|users?|emails?|profiles?|accounts?|sessions?");
        }
        return safe.toString();
    }

    /** Observe only calls that the platform hands to a cache. No fake cache hits,
     * writes, application cache replacement, request headers or bodies. */
    private static final class PlatformObserver extends ResponseCache {
        private final ThreadLocal<Call> active = new ThreadLocal<>();

        @Override public CacheResponse get(URI uri, String verb, Map<String, List<String>> ignored) {
            active.remove();
            try {
                if (enabled && ("http".equals(uri.getScheme()) || "https".equals(uri.getScheme())))
                    active.set(begin(verb, uri.toURL(), false));
            } catch (Exception ignoredFailure) { }
            return null;
        }

        @Override public CacheRequest put(URI uri, URLConnection connection) {
            Call call = active.get();
            active.remove();
            try {
                if (call != null && connection instanceof HttpURLConnection
                    && call.host.equals(uri.getHost()) && call.path.equals(safePath(uri.getRawPath()))) {
                    complete(call, ((HttpURLConnection) connection).getResponseCode(),
                        connection.getContentLengthLong(), null, null);
                }
            } catch (Exception ignoredFailure) { }
            return null;
        }
    }
}
