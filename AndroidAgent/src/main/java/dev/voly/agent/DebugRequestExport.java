package dev.voly.agent;

import android.util.JsonReader;
import android.util.JsonToken;
import android.util.JsonWriter;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.IOException;
import java.io.StringReader;
import java.io.StringWriter;
import java.lang.reflect.Method;
import java.math.BigDecimal;
import java.net.URL;
import java.net.URLDecoder;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.ArrayDeque;
import java.util.HashMap;
import java.util.Locale;
import java.util.Map;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/** Access is serialized by DebugNetwork. Only an opaque token travels with
 * each call. Disabling capture can therefore erase even in-flight entries. */
final class DebugRequestExport {
    final String host;
    final long deadline;
    final boolean includeResponse;
    private static final String EXPORT_ERROR =
        "Cannot export this OkHttp request. Use a URL up to 8 KiB, unique headers and an in-memory JSON or form body up to 16 KiB. Streams and custom bodies are never read.";
    private final ArrayDeque<Entry> entries = new ArrayDeque<>();

    private static final class Entry {
        final Object ticket = new Object();
        JSONObject details;
        DebugResponseCapture response;
        long id;
    }

    DebugRequestExport(String host, long deadline, boolean includeResponse) {
        this.includeResponse = includeResponse;
        this.host = host;
        this.deadline = deadline;
    }

    static JSONObject sanitize(String method, URL url, Object request, boolean details) {
        try {
            return new Sanitizer().read(method, url, request, details);
        } catch (Exception | LinkageError | StackOverflowError unsupported) {
            // Never return an exception message here: it can include raw input.
            if (!details) return Json.put(Json.object(), "error", EXPORT_ERROR);
            JSONObject partial = Json.put(Json.object(), "omitted", EXPORT_ERROR);
            Json.put(partial, "method", method.matches("[A-Z]{1,16}") ? method : "OTHER");
            Json.put(partial, "url", "REDACTED");
            Json.put(partial, "headers", Json.object());
            return Json.put(partial, "redacted", true);
        }
    }

    Object reserve() {
        Entry entry = new Entry();
        if (includeResponse) entry.response = new DebugResponseCapture();
        if (entries.size() == 20) entries.removeFirst();
        entries.addLast(entry);
        return entry.ticket;
    }

    DebugResponseCapture responseCapture(Object ticket) {
        for (Entry entry : entries) if (entry.ticket == ticket) return entry.response;
        return null;
    }

    JSONObject details(long id) {
        for (Entry entry : entries) if (entry.id == id && entry.response != null) {
            JSONObject result = Json.put(Json.object(), "id", id);
            Json.put(result, "request", entry.details);
            return Json.put(result, "response", entry.response.snapshot());
        }
        return null;
    }

    void stage(Object ticket, JSONObject details) {
        for (Entry entry : entries) if (entry.ticket == ticket) entry.details = details;
    }

    void complete(Object ticket, long id) {
        for (Entry entry : entries) if (entry.ticket == ticket) entry.id = id;
    }

    void discard(long id) { entries.removeIf(entry -> entry.id == id); }

    JSONArray ids() {
        JSONArray ids = new JSONArray();
        for (Entry entry : entries) if (entry.id != 0) ids.put(entry.id);
        return ids;
    }

    JSONObject request(long id) {
        for (Entry entry : entries) if (entry.id == id) {
            if (entry.details.has("omitted") || entry.details.optString("mime").equals("text/plain"))
                return Json.put(Json.object(), "error", EXPORT_ERROR);
            if (!entry.details.has("mime")) return entry.details;
            JSONObject out = Json.object();
            for (String key : new String[]{"method", "url", "headers", "redacted", "body"})
                if (entry.details.has(key)) Json.put(out, key, entry.details.opt(key));
            return out;
        }
        return null;
    }

    static boolean privatePathSegment(String segment) {
        if (segment.length() > 256) return true;
        String key = android.net.Uri.decode(segment).toLowerCase(Locale.ROOT);
        return Sanitizer.sensitive(key) || Sanitizer.PRIVATE_PATH.matcher(key).matches();
    }

    static boolean sensitiveField(String name, String value) {
        return Sanitizer.sensitive(name) || Sanitizer.unsafeValue(name) || Sanitizer.unsafeValue(value);
    }

    static String implicitContentType(Object request) {
        Object body = Reflect.call(request, "body");
        Object media = Sanitizer.inMemory(body) ? Reflect.call(body, "contentType") : null;
        return media == null ? null : media.toString();
    }

    /** Only read the root operationName. Variables and other values are not retained. */
    static String operationName(Object request) {
        try {
            Object body = Reflect.call(request, "body");
            if (!Sanitizer.inMemory(body) || body.getClass().getName().equals("okhttp3.FormBody")) return null;
            Object type = Reflect.call(body, "contentType");
            if (type == null) type = Reflect.call(request, "header", new Class<?>[]{String.class}, "Content-Type");
            if (type != null) {
                String mime = Sanitizer.mime(type.toString());
                if (!mime.equals("application/json") && !mime.endsWith("+json")) return null;
            }
            try (JsonReader reader = new JsonReader(new StringReader(Sanitizer.memoryText(body)))) {
                String operation = null;
                reader.beginObject();
                while (reader.hasNext()) {
                    if ("operationName".equals(reader.nextName())) {
                        if (operation != null || reader.peek() != JsonToken.STRING) return null;
                        operation = reader.nextString();
                    } else reader.skipValue();
                }
                reader.endObject();
                return reader.peek() == JsonToken.END_DOCUMENT ? operation : null;
            }
        } catch (Exception | LinkageError | StackOverflowError unsupported) {
            return null;
        }
    }

    static final class Sanitizer {
        private static final int LIMIT = 16 * 1024;
        private boolean redacted;
        private int budget = LIMIT;
        private final JSONObject headers = new JSONObject();
        private final Map<String, String> seen = new HashMap<>();

        JSONObject read(String method, URL url, Object request, boolean details) throws Exception {
            if (url.toExternalForm().length() > 8192 || bytes(url.toExternalForm()) > 8192
                || !url.getProtocol().matches("https?") || !method.matches("[A-Z]{1,16}")) throw new IOException();
            redacted = url.getUserInfo() != null;
            String address = url.getProtocol() + "://" + url.getHost()
                + (url.getPort() == -1 ? "" : ":" + url.getPort()) + path(url.getPath())
                + (url.getQuery() == null ? "" : "?" + fields(url.getQuery()));
            JSONObject result = new JSONObject().put("method", method).put("url", address);
            Class<?> type = request.getClass();
            Object body = type.getMethod("body").invoke(request);
            try {
                readHeaders(type.getMethod("headers").invoke(request), true, body != null);
            } catch (Exception badHeaders) {
                if (!details) throw badHeaders;
                return result.put("headers", Json.object()).put("redacted", true)
                    .put("omitted", "Cannot capture request with duplicate, malformed or oversized headers (16 KiB).");
            }
            if (body != null) {
                try {
                    result.put("body", body(body, details));
                } catch (Exception unsupported) {
                    if (!details) throw unsupported;
                    result.put("omitted", "Requires a built-in, in-memory UTF-8 JSON, form or text body up to 16 KiB.");
                }
                if (details && headers.has("Content-Type")) result.put("mime", mime(headers.getString("Content-Type")));
            }
            return result.put("headers", headers).put("redacted", redacted);
        }

        JSONObject responseHeaders(Object all) throws Exception {
            readHeaders(all, false, false);
            return headers;
        }

        boolean redacted() { return redacted; }

        private void readHeaders(Object all, boolean request, boolean hasBody) throws Exception {
            Method name = all.getClass().getMethod("name", int.class);
            Method value = all.getClass().getMethod("value", int.class);
            int count = (int) all.getClass().getMethod("size").invoke(all);
            if (count > 512) throw new IOException();
            for (int i = 0; i < count; i++) {
                String key = (String) name.invoke(all, i);
                String text = (String) value.invoke(all, i);
                if (request && !hasBody && key.equalsIgnoreCase("Content-Length") && !text.equals("0")) throw new IOException();
                if (request && (key.equalsIgnoreCase("Host") || key.equalsIgnoreCase("Connection")
                    || key.equalsIgnoreCase("Content-Length") || key.equalsIgnoreCase("Transfer-Encoding"))) continue;
                if (hasBody && key.equalsIgnoreCase("Content-Type")) continue;
                header(key, text, request);
            }
        }

        private void header(String key, String value, boolean unique) throws Exception {
            if (key.length() > LIMIT || value.length() > LIMIT) throw new IOException();
            budget -= bytes(key) + bytes(value);
            if (budget < 0) throw new IOException();
            if (sensitiveField(key, value) || CONTROL.matcher(value).find()) { redacted = true; return; }
            String existing = seen.putIfAbsent(key.toLowerCase(Locale.ROOT), key);
            if (existing == null) headers.put(key, value);
            else if (unique) throw new IOException();
            else headers.put(existing, headers.getString(existing) + ", " + value);
        }

        // Never call writeTo(), contentLength() or inspect arbitrary request bodies.
        // Both GraphQL matching and export use only concrete, in-memory OkHttp layouts.
        static boolean inMemory(Object body) {
            if (body == null) return false;
            String kind = body.getClass().getName();
            if (!kind.equals("okhttp3.FormBody") && !kind.equals("okhttp3.RequestBody$Companion$toRequestBody$1")
                && !kind.equals("okhttp3.RequestBody$Companion$toRequestBody$2")) return false;
            return Boolean.FALSE.equals(Reflect.call(body, "isOneShot"))
                && Boolean.FALSE.equals(Reflect.call(body, "isDuplex"));
        }

        private static String memoryText(Object body) throws IOException {
            Object data = Reflect.field(body, "$this_toRequestBody");
            byte[] raw;
            int offset, length;
            if (data instanceof byte[]) {
                raw = (byte[]) data;
                offset = (int) Reflect.field(body, "$offset");
                length = (int) Reflect.field(body, "$byteCount");
            } else if (data != null && data.getClass().getName().equals("okio.ByteString")) {
                raw = (byte[]) Reflect.field(data, "data");
                offset = 0;
                length = raw.length;
            } else throw new IOException();
            if (length > LIMIT) throw new IOException();
            String text = StandardCharsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(raw, offset, length)).toString();
            if (text.indexOf('\0') >= 0) throw new IOException();
            return text;
        }

        private String body(Object body, boolean details) throws Exception {
            if (!inMemory(body)) throw new IOException();
            Class<?> type = body.getClass();
            boolean form = type.getName().equals("okhttp3.FormBody");
            Object contentType = type.getMethod("contentType").invoke(body);
            if (contentType == null) throw new IOException();
            header("Content-Type", contentType.toString(), true);
            String mime = mime(contentType.toString());
            String text;
            if (form) {
                int count = (int) type.getMethod("size").invoke(body);
                Method key = type.getMethod("encodedName", int.class);
                Method value = type.getMethod("encodedValue", int.class);
                StringBuilder out = new StringBuilder();
                for (int i = 0; i < count; i++) {
                    String k = (String) key.invoke(body, i), v = (String) value.invoke(body, i);
                    if (k.length() > LIMIT || v.length() > LIMIT || out.length() + k.length() + v.length() > LIMIT)
                        throw new IOException();
                    if (i > 0) out.append('&');
                    out.append(k).append('=').append(v);
                }
                text = out.toString();
                if (bytes(text) > LIMIT) throw new IOException();
            } else {
                text = memoryText(body);
            }
            String clean = clean(text, mime, details);
            if (bytes(clean) > LIMIT) throw new IOException();
            return clean;
        }

        static String mime(String raw) {
            return raw.split(";", 2)[0].trim().toLowerCase(Locale.ROOT);
        }

        String clean(String text, String mime, boolean allowPlain) throws IOException {
            if (text.indexOf('\0') >= 0) throw new IOException();
            if (allowPlain && mime.equals("text/plain")) {
                // Some endpoints return JSON with a text/plain media type.
                String trimmed = text.trim();
                if (trimmed.startsWith("{") || trimmed.startsWith("[") || trimmed.startsWith("\"")) {
                    try { return clean(text, "application/json", false); }
                    catch (IOException | RuntimeException invalid) { /* Check as free text below. */ }
                }
                if (!unsafeValue(text)) return text;
                redacted = true;
                return "REDACTED";
            }
            if (mime.equals("application/x-www-form-urlencoded")) return fields(text);
            if (!mime.equals("application/json") && !mime.endsWith("+json")) throw new IOException();
            StringWriter clean = new StringWriter();
            boolean changed;
            // Android's strict JsonReader only accepts containers at top level.
            try (JsonReader in = new JsonReader(new StringReader("[" + text + "]")); JsonWriter out = new JsonWriter(clean)) {
                in.beginArray();
                out.beginArray();
                changed = json(in, out, 0);
                in.endArray();
                out.endArray();
                if (in.peek() != JsonToken.END_DOCUMENT) throw new IOException();
            }
            redacted |= changed;
            return changed ? clean.toString().substring(1, clean.getBuffer().length() - 1) : text;
        }

        private static int bytes(String text) { return text.getBytes(StandardCharsets.UTF_8).length; }

        private static final Pattern PUNCTUATION = Pattern.compile("[^a-z0-9]");
        private static final Pattern SENSITIVE = Pattern.compile("auth|cookie|credential|token|secret|passw|passwd|"
            + "passcode|session|key|signature|csrf|xsrf|bearer|jwt|email|phone|address|deviceid|userid|creditcard|"
            + "otp|referer|referrer|^(sig|code|pwd|pin|cvv|sid)$");
        private static final Pattern PRIVATE_PATH = Pattern.compile("invite|reset|verify|activation|magic-link|login");

        private static boolean sensitive(String key) {
            String name = PUNCTUATION.matcher(key.toLowerCase(Locale.ROOT)).replaceAll("");
            return SENSITIVE.matcher(name).find();
        }

        private static final Pattern CONTROL = Pattern.compile("\\p{Cc}");
        private static final Pattern CREDENTIAL = Pattern.compile("(?i)(?:\\b(?:bearer|basic)\\s+\\S"
            + "|\\beyJ[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+"
            + "|https?://[^\\s/?#]*@|-----BEGIN [^-\\n]*PRIVATE KEY-----)");
        private static final Pattern ASSIGNMENT = Pattern.compile("(?<![\\w.~-])([\\w.~-]+)[\\x22']?\\s*[:=]");

        private static boolean unsafeValue(String value) {
            String decoded = value.indexOf('%') < 0 ? value : android.net.Uri.decode(value);
            if (CREDENTIAL.matcher(decoded).find()) return true;
            Matcher assignment = ASSIGNMENT.matcher(decoded);
            while (assignment.find()) if (sensitive(assignment.group(1))) return true;
            return false;
        }

        private String path(String input) {
            String[] parts = input.split("/", -1);
            boolean hideSuffix = false;
            for (int i = 0; i < parts.length; i++) {
                if (parts[i].isEmpty()) continue;
                if (hideSuffix || unsafeValue(parts[i])) {
                    parts[i] = "REDACTED";
                    redacted = true;
                } else hideSuffix = privatePathSegment(parts[i]);
            }
            return String.join("/", parts);
        }

        private String fields(String input) throws IOException {
            String[] parts = input.split("&", -1);
            for (int i = 0; i < parts.length; i++) {
                int equals = parts[i].indexOf('=');
                String key = equals < 0 ? parts[i] : parts[i].substring(0, equals);
                if (unsafeValue(key)) {
                    parts[i] = "REDACTED";
                    redacted = true;
                } else if (sensitive(URLDecoder.decode(key, "UTF-8")) ||
                    (equals >= 0 && unsafeValue(URLDecoder.decode(parts[i].substring(equals + 1), "UTF-8")))) {
                    parts[i] = key + "=REDACTED";
                    redacted = true;
                }
            }
            return String.join("&", parts);
        }

        private static boolean json(JsonReader in, JsonWriter out, int depth) throws IOException {
            if (depth >= 24) throw new IOException();
            boolean changed = false;
            switch (in.peek()) {
                case BEGIN_OBJECT:
                    in.beginObject();
                    out.beginObject();
                    while (in.hasNext()) {
                        String key = in.nextName();
                        if (unsafeValue(key)) {
                            in.skipValue();
                            changed = true;
                            continue;
                        }
                        out.name(key);
                        if (sensitive(key)) {
                            in.skipValue();
                            out.value("REDACTED");
                            changed = true;
                        } else changed |= json(in, out, depth + 1);
                    }
                    in.endObject();
                    out.endObject();
                    break;
                case BEGIN_ARRAY:
                    in.beginArray();
                    out.beginArray();
                    while (in.hasNext()) changed |= json(in, out, depth + 1);
                    in.endArray();
                    out.endArray();
                    break;
                case NUMBER: out.value(new BigDecimal(in.nextString())); break;
                case STRING:
                    String value = in.nextString();
                    changed = unsafeValue(value);
                    out.value(changed ? "REDACTED" : value);
                    break;
                case BOOLEAN: out.value(in.nextBoolean()); break;
                case NULL: in.nextNull(); out.nullValue(); break;
                default: throw new IOException();
            }
            return changed;
        }
    }
}
