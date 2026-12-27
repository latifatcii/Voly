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
import java.util.HashSet;
import java.util.Locale;
import java.util.Set;
import java.util.regex.Pattern;

/** Access is serialized by DebugNetwork. Only an opaque token travels with
 * each call. Disabling capture can therefore erase even in-flight entries. */
final class DebugRequestExport {
    final String host;
    final long deadline;
    private final ArrayDeque<Entry> entries = new ArrayDeque<>();

    private static final class Entry {
        final Object ticket = new Object();
        JSONObject details;
        long id;
    }

    DebugRequestExport(String host, long deadline) {
        this.host = host;
        this.deadline = deadline;
    }

    static JSONObject sanitize(String method, URL url, Object request) {
        try {
            return new Sanitizer().read(method, url, request);
        } catch (Exception | LinkageError | StackOverflowError unsupported) {
            // Never return an exception message here: it can include raw input.
            return Json.put(Json.object(), "error",
                "Cannot export this OkHttp request. Use a URL up to 8 KiB, unique headers and an in-memory JSON or form body up to 16 KiB. Streams and custom bodies are never read.");
        }
    }

    Object reserve() {
        Entry entry = new Entry();
        if (entries.size() == 20) entries.removeFirst();
        entries.addLast(entry);
        return entry.ticket;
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
        for (Entry entry : entries) if (entry.id == id) return entry.details;
        return null;
    }

    static boolean privatePathSegment(String segment) {
        if (segment.length() > 256) return true;
        String key = android.net.Uri.decode(segment).toLowerCase(Locale.ROOT);
        return Sanitizer.sensitive(key) || Sanitizer.PRIVATE_PATH.matcher(key).matches();
    }

    private static final class Sanitizer {
        private static final int LIMIT = 16 * 1024;
        private boolean redacted;
        private int budget = LIMIT;
        private final JSONObject headers = new JSONObject();
        private final Set<String> seen = new HashSet<>();

        JSONObject read(String method, URL url, Object request) throws Exception {
            if (url.toExternalForm().length() > 8192 || bytes(url.toExternalForm()) > 8192
                || !url.getProtocol().matches("https?") || !method.matches("[A-Z]{1,16}")) throw new IOException();
            redacted = url.getUserInfo() != null;
            String address = url.getProtocol() + "://" + url.getHost()
                + (url.getPort() == -1 ? "" : ":" + url.getPort()) + path(url.getPath())
                + (url.getQuery() == null ? "" : "?" + fields(url.getQuery()));
            JSONObject result = new JSONObject().put("method", method).put("url", address);
            Class<?> type = request.getClass();
            Object body = type.getMethod("body").invoke(request);
            Object all = type.getMethod("headers").invoke(request);
            Method name = all.getClass().getMethod("name", int.class);
            Method value = all.getClass().getMethod("value", int.class);
            int count = (int) all.getClass().getMethod("size").invoke(all);
            if (count > 512) throw new IOException();
            for (int i = 0; i < count; i++) {
                String key = (String) name.invoke(all, i);
                String text = (String) value.invoke(all, i);
                if (body == null && key.equalsIgnoreCase("Content-Length") && !text.equals("0")) throw new IOException();
                if (key.equalsIgnoreCase("Host") || key.equalsIgnoreCase("Connection")
                    || key.equalsIgnoreCase("Content-Length") || key.equalsIgnoreCase("Transfer-Encoding")) continue;
                if (body != null && key.equalsIgnoreCase("Content-Type")) continue;
                header(key, text);
            }
            if (body != null) result.put("body", body(body));
            return result.put("headers", headers).put("redacted", redacted);
        }

        private void header(String key, String value) throws Exception {
            if (key.length() > LIMIT || value.length() > LIMIT) throw new IOException();
            if (sensitive(key)) { redacted = true; return; }
            budget -= bytes(key) + bytes(value);
            if (budget < 0 || !seen.add(key.toLowerCase(Locale.ROOT))) throw new IOException();
            headers.put(key, value);
        }

        // Never call writeTo(), contentLength() or inspect arbitrary request bodies.
        // Only these concrete built-in OkHttp layouts own a bounded in-memory value.
        private String body(Object body) throws Exception {
            Class<?> type = body.getClass();
            String kind = type.getName();
            boolean form = kind.equals("okhttp3.FormBody");
            if (!form && !kind.equals("okhttp3.RequestBody$Companion$toRequestBody$1")
                && !kind.equals("okhttp3.RequestBody$Companion$toRequestBody$2")) throw new IOException();
            if (!Boolean.FALSE.equals(Reflect.call(body, "isOneShot"))
                || !Boolean.FALSE.equals(Reflect.call(body, "isDuplex"))) throw new IOException();
            Object contentType = type.getMethod("contentType").invoke(body);
            if (contentType == null) throw new IOException();
            header("Content-Type", contentType.toString());
            String mime = contentType.toString().split(";", 2)[0].trim().toLowerCase(Locale.ROOT);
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
                text = StandardCharsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(raw, offset, length)).toString();
                if (text.indexOf('\0') >= 0) throw new IOException();
            }
            if (mime.equals("application/x-www-form-urlencoded")) return fields(text);
            if (!mime.equals("application/json") && !mime.endsWith("+json")) throw new IOException();
            StringWriter clean = new StringWriter();
            boolean changed;
            try (JsonReader in = new JsonReader(new StringReader(text)); JsonWriter out = new JsonWriter(clean)) {
                changed = json(in, out, 0);
                if (in.peek() != JsonToken.END_DOCUMENT) throw new IOException();
            }
            redacted |= changed;
            return changed ? clean.toString() : text;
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

        private String path(String input) {
            String[] parts = input.split("/", -1);
            boolean hideSuffix = false;
            for (int i = 0; i < parts.length; i++) {
                if (parts[i].isEmpty()) continue;
                if (hideSuffix) {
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
                if (sensitive(URLDecoder.decode(key, "UTF-8"))) {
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
                case STRING: out.value(in.nextString()); break;
                case BOOLEAN: out.value(in.nextBoolean()); break;
                case NULL: in.nextNull(); out.nullValue(); break;
                default: throw new IOException();
            }
            return changed;
        }
    }
}
