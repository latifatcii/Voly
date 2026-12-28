package dev.voly.agent;

import android.os.Build;
import android.os.Handler;
import android.os.Looper;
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
import java.net.URLDecoder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Objects;
import java.util.Set;
import java.util.UUID;

/** The trace contains summaries only. Opt-in exchange data has a separate expiring buffer. */
final class DebugNetwork {
    private DebugNetwork() {}

    static volatile boolean enabled;
    static volatile boolean sawOkHttp;
    private static final PlatformObserver platform = new PlatformObserver();
    private static final ArrayDeque<JSONObject> events = new ArrayDeque<>();
    private static final int CAPACITY = 512;
    private static long generation, schemaGeneration, dropped, sequence, clearedThrough;
    private static boolean paused, inspect;
    private static final ArrayDeque<Mock> mocks = new ArrayDeque<>();
    private static int delay;
    private static boolean offline;
    private static long throttleEnd;
    private static DebugRequestExport export;
    private static Handler cleanup;
    private static final Runnable expireExport = () -> {
        synchronized (DebugNetwork.class) { expire(); }
    };

    static synchronized void enable(boolean requested) {
        // The host must explicitly select an emulator. ART itself accepts
        // this debug agent only for debuggable processes.
        enabled = requested && ("ranchu".equals(Build.HARDWARE) || "goldfish".equals(Build.HARDWARE)
            || Build.PRODUCT.startsWith("sdk_gphone") || Build.PRODUCT.startsWith("sdk_phone"));
        if (!enabled) {
            clear();
            mocks.clear();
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
        // Include escaping overhead for the 32 KiB JSON body and all three bounded maps.
        if (payload.length() > ("mock_set".equals(name) ? 256 * 1024 : 150000)) return error("Request too large.");
        try {
            JSONObject args = new JSONObject(payload);
            expire();
            switch (name) {
                case "trace_read":
                    return read(args);
                case "curl_capture":
                    if (!args.has("enabled")) return error("Specify enabled.");
                    if (!flag(args, "enabled", false)) {
                        clearExport();
                        return new JSONObject().put("enabled", false).put("details_enabled", false);
                    }
                    String host = text(args, "host").toLowerCase(Locale.ROOT);
                    int ttl = bounded(args, "ttl_seconds", 60, 1, 300);
                    if (paused || !host.matches("[a-z0-9][a-z0-9.-]{0,252}"))
                        return error("Resume capture and provide one exact host without a scheme or port.");
                    boolean includeResponse = flag(args, "include_response", false);
                    clearExport();
                    if (cleanup == null) cleanup = new Handler(Looper.getMainLooper());
                    long deadline = SystemClock.elapsedRealtime() + ttl * 1000L;
                    if (!cleanup.postDelayed(expireExport, ttl * 1000L))
                        return error("Could not schedule removal of request details.");
                    export = new DebugRequestExport(host, deadline, includeResponse);
                    return new JSONObject().put("enabled", true).put("host", host).put("ttl_seconds", ttl)
                        .put("include_response", includeResponse).put("details_enabled", includeResponse);
                case "network_details":
                case "export_curl":
                    long id = args.getLong("id");
                    if (!(args.get("id") instanceof Number) || args.getDouble("id") != id || id < 1)
                        return error("Select a captured request ID.");
                    if ("network_details".equals(name)) {
                        JSONObject details = export == null ? null : export.details(id);
                        return details != null ? details :
                            error("No details. Enable request and response capture for the host, then repeat the OkHttp call.");
                    }
                    JSONObject request = export == null ? null : export.request(id);
                    return request != null ? request :
                        error("No request details. Enable cURL for the exact host and repeat an OkHttp call before expiry.");
                case "trace_clear":
                    clear();
                    break;
                case "trace_pause":
                    if (!args.has("paused")) throw new IllegalArgumentException();
                    boolean pause = flag(args, "paused", false);
                    boolean inspectJson = flag(args, "inspect_json", inspect);
                    if (pause != paused) generation++;
                    paused = pause;
                    if (paused) clearExport();
                    if (inspectJson != inspect) {
                        inspect = inspectJson;
                        schemaGeneration++;
                        if (!inspect) {
                            for (JSONObject event : events) event.remove("shape");
                        }
                    }
                    break;
                case "mock_set":
                    Mock rule = new Mock(args);
                    Mock replaced = null, consumed = null;
                    for (Mock existing : mocks) {
                        if (existing.sameRoute(rule)) replaced = existing;
                        else if (existing.id.equals(rule.id)) return error("That rule ID is already in use.");
                        if (!existing.active()) consumed = existing;
                    }
                    if (replaced != null) mocks.remove(replaced);
                    else if (mocks.size() >= 20) {
                        if (consumed == null) return error("Remove a rule before adding another. The limit is 20.");
                        mocks.remove(consumed);
                    }
                    mocks.addFirst(rule);
                    break;
                case "mock_clear":
                    if (!args.has("rule_id")) mocks.clear();
                    else {
                        String expected = text(args, "rule_id");
                        if (!mocks.removeIf(entry -> entry.id.equals(expected)) && !mocks.isEmpty())
                            return error("Rule changed. Existing rules were left untouched.");
                    }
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
        clearExport();
        generation++;
        clearedThrough = sequence;
        dropped = 0;
        events.clear();
    }

    private static void clearExport() {
        export = null;
        if (cleanup != null) cleanup.removeCallbacks(expireExport);
    }

    private static void expire() {
        long now = SystemClock.elapsedRealtime();
        if (export != null && now >= export.deadline) clearExport();
        mocks.removeIf(entry -> now >= entry.deadline);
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
            + " · Mocks, delay, cURL and details only for supported OkHttp calls · HttpURLConnection cache callbacks only"
            + " · No native sockets, WebView or pre-attach history");
        Json.put(answer, "delay_ms", delay);
        Json.put(answer, "offline", offline);
        if (export != null) {
            Json.put(answer, "curl_host", export.host);
            Json.put(answer, "curl_seconds", Math.max(1L, (export.deadline - SystemClock.elapsedRealtime() + 999) / 1000));
            Json.put(answer, "curl_ids", export.ids());
        }
        boolean details = export != null && export.includeResponse;
        Json.put(answer, "details_enabled", details);
        Json.put(answer, "details_ids", details ? export.ids() : new JSONArray());
        JSONArray summaries = new JSONArray();
        for (Mock rule : mocks) summaries.put(rule.summary());
        Json.put(answer, "mocks", summaries);
        Json.put(answer, "advanced_matchers", true);
        if (summaries.length() > 0) Json.put(answer, "mock", summaries.optJSONObject(0));
        return answer;
    }

    static final class Mock {
        final String method, host, path, id;
        final int status, delay;
        final byte[] body;
        final Map<String, String> query, requestHeaders, headers;
        final String operation;
        final int specificity;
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
            query = fields(input, "query_params", false);
            headers = fields(input, "response_headers", true);
            requestHeaders = fields(input, "request_headers", true);
            operation = input.has("operation_name") ? text(input, "operation_name") : null;
            if (operation != null && !operation.matches("[_A-Za-z][_0-9A-Za-z]{0,127}"))
                throw new IllegalArgumentException();
            specificity = query.size() + requestHeaders.size() + (operation == null ? 0 : 1);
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

        private static Map<String, String> fields(JSONObject args, String name, boolean header) throws JSONException {
            Map<String, String> pairs = new LinkedHashMap<>();
            if (!args.has(name)) return pairs;
            JSONObject values = args.getJSONObject(name);
            if (values.length() > 20) throw new IllegalArgumentException();
            Set<String> seen = new HashSet<>();
            for (Iterator<String> keys = values.keys(); keys.hasNext();) {
                String key = keys.next();
                String value = text(values, key);
                if (key.isEmpty() || key.getBytes(StandardCharsets.UTF_8).length > 128
                    || value.getBytes(StandardCharsets.UTF_8).length > 1024
                    || key.matches("(?s).*\\p{Cc}.*") || value.matches("(?s).*\\p{Cc}.*"))
                    throw new IllegalArgumentException();
                if (DebugRequestExport.sensitiveField(key, value)) throw new IllegalArgumentException();
                if (header) {
                    String lower = key.toLowerCase(Locale.ROOT);
                    if (!seen.add(lower) || !key.matches("[A-Za-z0-9!#$%&'*+.^_`|~-]+")
                        || !value.matches("[ -~]*")
                        || lower.matches("connection|keep-alive|proxy-connection|transfer-encoding|content-encoding|"
                            + "content-length|content-range|host|trailer|te|upgrade|location|strict-transport-security|"
                            + "alt-svc|clear-site-data")) throw new IllegalArgumentException();
                }
                pairs.put(name.equals("request_headers") ? key.toLowerCase(Locale.ROOT) : key, value);
            }
            return pairs;
        }

        JSONObject summary() {
            JSONObject m = Json.put(Json.object(), "method", method);
            Json.put(m, "rule_id", id);
            Json.put(m, "host", host);
            Json.put(m, "path", safePath(path));
            Json.put(m, "hits", hits);
            Json.put(m, "active", active());
            Json.put(m, "once", once);
            Json.put(m, "status", status);
            Json.put(m, "timeout", timeout);
            Json.put(m, "delay_ms", delay);
            Json.put(m, "query_count", query.size());
            Json.put(m, "header_count", headers.size());
            Json.put(m, "request_header_count", requestHeaders.size());
            Json.put(m, "has_operation", operation != null);
            return m;
        }

        boolean sameRoute(Mock other) {
            return method.equals(other.method) && host.equals(other.host)
                && path.equals(other.path) && query.equals(other.query)
                && requestHeaders.equals(other.requestHeaders) && Objects.equals(operation, other.operation);
        }

        boolean active() { return !once || !claimed; }

        // The caller holds the trace lock only when snapshotting and claiming.
        // Keep reflection and JSON parsing out of this critical section.
        static List<Mock> candidates(String method, URL url) {
            List<Mock> matches = null;
            String path = url.getPath().isEmpty() ? "/" : url.getPath();
            for (Mock rule : mocks) {
                if (!rule.active() || !rule.method.equals(method) || !rule.path.equals(path)
                    || !rule.host.equalsIgnoreCase(url.getHost())) continue;
                if (matches == null) matches = new ArrayList<>();
                matches.add(rule);
            }
            return matches;
        }

        private boolean acceptsHeaders(Object request) {
            for (Map.Entry<String, String> field : requestHeaders.entrySet()) {
                String key = field.getKey();
                Object values = Reflect.call(request, "headers", new Class<?>[]{String.class}, key);
                Object first = values instanceof List && !((List<?>) values).isEmpty()
                    ? ((List<?>) values).get(0) : null;
                if (first == null && key.equals("content-type"))
                    first = DebugRequestExport.implicitContentType(request);
                if (!field.getValue().equals(first)) return false;
            }
            return true;
        }

        static void filter(List<Mock> matches, URL url, Object request) {
            Set<Map.Entry<String, String>> params = null;
            String operationName = null;
            boolean inspected = false;
            for (Iterator<Mock> it = matches.iterator(); it.hasNext();) {
                Mock rule = it.next();
                boolean fromQuery = rule.operation != null && rule.method.equals("GET");
                if (!rule.query.isEmpty() || fromQuery) {
                    if (params == null) params = decodeQuery(url.getQuery());
                    if (!params.containsAll(rule.query.entrySet())
                        || (fromQuery && !params.contains(new java.util.AbstractMap.SimpleImmutableEntry<>(
                            "operationName", rule.operation)))) {
                        it.remove();
                        continue;
                    }
                }
                if (!rule.acceptsHeaders(request)) { it.remove(); continue; }
                if (rule.operation != null && !fromQuery) {
                    if (!inspected) {
                        operationName = DebugRequestExport.operationName(request);
                        inspected = true;
                    }
                    if (!rule.operation.equals(operationName)) it.remove();
                }
            }
        }

        static Mock claim(List<Mock> matches) {
            Mock best = null;
            // Recheck the original rule object. A clear, replacement, expiry or
            // concurrent one-shot claim while matching must invalidate it.
            for (Mock rule : matches) {
                if (!rule.active() || !mocks.contains(rule)) continue;
                if (best == null || rule.specificity > best.specificity) best = rule;
            }
            if (best != null) best.claimed = true;
            return best;
        }

        private static Set<Map.Entry<String, String>> decodeQuery(String raw) {
            Set<Map.Entry<String, String>> result = new HashSet<>();
            if (raw == null || raw.length() > 65536) return result;
            try {
                for (String pair : raw.split("&")) {
                    int eq = pair.indexOf('=');
                    String key = eq < 0 ? pair : pair.substring(0, eq);
                    String value = eq < 0 ? "" : pair.substring(eq + 1);
                    result.add(new java.util.AbstractMap.SimpleImmutableEntry<>(
                        URLDecoder.decode(key, "UTF-8"), URLDecoder.decode(value, "UTF-8")));
                }
            } catch (IllegalArgumentException | IOException badEscape) {
                result.clear();
            }
            return result;
        }
    }

    /** A bounded, redacted ticket; no inputs are kept after the callback returns. */
    static final class Call {
        final String method, scheme, host, path;
        final int port;
        // HAR and waterfall use wall time at start, even when completion order differs.
        final long wall = System.currentTimeMillis();
        final long started = SystemClock.elapsedRealtimeNanos();
        final long epoch = generation;
        final long schemaEpoch = schemaGeneration;
        Mock rule;
        // Summary-only metadata. Never retain the actual Content-Type or a body.
        long requestBytes = -1;
        String requestKind, responseKind, httpVersion;
        int latency;
        boolean disconnected;
        final boolean record, shape, details;
        final Object ticket;

        Call(String verb, URL url, boolean canMock, boolean hasRequest) {
            method = verb.matches("GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS|TRACE|CONNECT") ? verb : "OTHER";
            scheme = url.getProtocol().toLowerCase(Locale.ROOT);
            port = url.getPort() >= 0 ? url.getPort() : url.getDefaultPort();
            String h = url.getHost();
            host = h.length() <= 255 ? h : ":host";
            path = safePath(url.getPath());
            latency = canMock ? delay : 0;
            disconnected = canMock && offline;
            record = !paused;
            shape = record && inspect;
            ticket = record && export != null && hasRequest && export.host.equalsIgnoreCase(host)
                ? export.reserve() : null;
            details = ticket != null && export.includeResponse;
        }
    }

    static Call begin(String method, URL url, boolean canMock) {
        return begin(method, url, canMock, null);
    }

    static Call begin(String method, URL url, boolean canMock, Object okHttpRequest) {
        Call call;
        List<Mock> candidates;
        synchronized (DebugNetwork.class) {
            if (!enabled) return null;
            expire();
            if (paused && (!canMock || (mocks.isEmpty() && delay == 0 && !offline))) return null;
            call = new Call(method, url, canMock, okHttpRequest != null);
            candidates = canMock && !mocks.isEmpty() ? Mock.candidates(method, url) : null;
        }
        if (candidates != null) {
            Mock.filter(candidates, url, okHttpRequest);
            synchronized (DebugNetwork.class) {
                expire();
                call.rule = Mock.claim(candidates);
                if (call.rule != null) {
                    call.latency = call.rule.delay;
                    call.disconnected = false;
                }
            }
        }
        if (call.ticket != null) {
            // Don't hold the trace lock while inspecting OkHttp objects. If the
            // host cleared capture meanwhile, the reserved ticket no longer exists.
            JSONObject details = DebugRequestExport.sanitize(method, url, okHttpRequest, call.details);
            synchronized (DebugNetwork.class) {
                expire();
                if (export != null) export.stage(call.ticket, details);
            }
        }
        return call;
    }

    static synchronized DebugResponseCapture responseCapture(Object ticket) {
        expire();
        return export == null ? null : export.responseCapture(ticket);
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
        Json.put(event, "time_ms", call.wall);
        Json.put(event, "method", call.method);
        if (call.scheme.equals("http") || call.scheme.equals("https")) {
            Json.put(event, "scheme", call.scheme);
            if (call.port > 0 && call.port <= 65535) Json.put(event, "port", call.port);
        }
        Json.put(event, "host", call.host);
        Json.put(event, "path", call.path);
        Json.put(event, "duration_ms", (SystemClock.elapsedRealtimeNanos() - call.started) / 1e6);
        Json.put(event, "status", status);
        Json.put(event, "bytes", Math.max(0, size));
        if (call.requestBytes >= 0) Json.put(event, "request_bytes", call.requestBytes);
        if (call.requestKind != null) Json.put(event, "request_kind", call.requestKind);
        if (call.responseKind != null) Json.put(event, "response_kind", call.responseKind);
        if (call.httpVersion != null) Json.put(event, "http_version", call.httpVersion);
        Json.put(event, "mocked", simulated);
        if (simulated) Json.put(event, "rule_id", call.rule.id);
        Json.put(event, "error", failure);
        if (shape != null && shape.length() <= 2048 && shouldInspect(call)) Json.put(event, "shape", shape);
        expire();
        if (events.size() == CAPACITY) {
            JSONObject removed = events.removeFirst();
            if (export != null) export.discard(removed.optLong("id"));
            dropped++;
        }
        events.addLast(event);
        if (export != null && call.ticket != null) export.complete(call.ticket, sequence);
    }

    /** Only a fixed vocabulary can leave the agent, never a vendor name,
     * charset, multipart boundary, or arbitrary MIME parameter. */
    static String mediaKind(String reported) {
        if (reported == null) return null;
        int end = reported.indexOf(';');
        String mime = (end < 0 ? reported : reported.substring(0, end)).trim().toLowerCase(Locale.ROOT);
        if (mime.isEmpty()) return null;
        switch (mime) {
            case "application/json": case "text/json": return "json";
            case "application/x-www-form-urlencoded": case "multipart/form-data": return "form";
            case "text/html": case "application/xhtml+xml": return "html";
            case "application/xml": case "text/xml": return "xml";
            case "application/javascript": case "application/x-javascript": case "application/ecmascript":
            case "text/javascript": case "text/ecmascript": return "js";
            case "text/css": return "css";
            default:
                if (mime.startsWith("image/") || mime.startsWith("audio/") || mime.startsWith("video/")) return "media";
                if (mime.endsWith("+json")) return "json";
                if (mime.endsWith("+xml")) return "xml";
                if (mime.startsWith("text/")) return "text";
                return "other";
        }
    }

    static String safePath(String path) {
        if (path == null || path.isEmpty()) return "/";
        StringBuilder safe = new StringBuilder();
        boolean hideNext = false, hideRest = false;
        for (String segment : path.substring(1).split("/", 24)) {
            if (safe.length() > 240) { safe.append("/…"); break; }
            boolean literal = segment.matches("[a-zA-Z_-]{0,24}|v[0-9]{1,3}");
            safe.append('/').append(literal && !hideNext && !hideRest ? segment : ":id");
            hideRest = hideRest || DebugRequestExport.privatePathSegment(segment);
            hideNext = segment.toLowerCase(Locale.ROOT).matches("users?|profiles?|accounts?");
        }
        return safe.toString();
    }

    /** Observe only calls that the platform hands to a cache. No fake cache hits,
     * writes, application cache replacement, body reads or retained headers. */
    private static final class PlatformObserver extends ResponseCache {
        private final ThreadLocal<Call> active = new ThreadLocal<>();

        @Override public CacheResponse get(URI uri, String verb, Map<String, List<String>> headers) {
            active.remove();
            try {
                if (enabled && ("http".equals(uri.getScheme()) || "https".equals(uri.getScheme()))) {
                    Call call = begin(verb, uri.toURL(), false);
                    active.set(call);
                    if (call != null && headers != null) {
                        for (Map.Entry<String, List<String>> field : headers.entrySet()) {
                            if ("Content-Type".equalsIgnoreCase(field.getKey()) && !field.getValue().isEmpty()) {
                                call.requestKind = mediaKind(field.getValue().get(0));
                                break;
                            }
                        }
                    }
                }
            } catch (Exception ignoredFailure) { }
            return null;
        }

        @Override public CacheRequest put(URI uri, URLConnection connection) {
            Call call = active.get();
            active.remove();
            try {
                if (call != null && connection instanceof HttpURLConnection
                    && call.host.equals(uri.getHost()) && call.path.equals(safePath(uri.getRawPath()))) {
                    int status = ((HttpURLConnection) connection).getResponseCode();
                    try { call.responseKind = mediaKind(connection.getHeaderField("Content-Type")); }
                    catch (RuntimeException ignored) { /* Keep the existing summary. */ }
                    complete(call, status, connection.getContentLengthLong(), null, null);
                }
            } catch (Exception ignoredFailure) { }
            return null;
        }
    }
}
