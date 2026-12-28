package dev.voly.agent;

import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.lang.reflect.InvocationHandler;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.lang.reflect.Proxy;
import java.net.URL;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;

/**
 * One response per opt-in, expiring ticket. A stream only retains its ticket.
 * Disabling capture or evicting an entry releases even an unfinished sample.
 */
final class DebugResponseCapture {
    private static final int MAX = 256 * 1024;
    private static final String TOO_LARGE = "Response exceeds 256 KiB.";
    private static final String UNSUPPORTED = "Cannot capture this OkHttp body without reading the app's stream.";
    private final DebugRequestExport.Sanitizer sanitizer = new DebugRequestExport.Sanitizer();
    private int status;
    private JSONObject headers = Json.object();
    private String mime, body, omitted = "The request did not return an HTTP response.";
    private ByteArrayOutputStream sample;
    private long expected;

    synchronized JSONObject snapshot() {
        JSONObject result = Json.put(Json.object(), "status", status);
        Json.put(result, "headers", headers);
        Json.put(result, "redacted", sanitizer.redacted());
        if (mime != null) Json.put(result, "mime", mime);
        if (body != null) Json.put(result, "body", body);
        if (sample != null) Json.put(result, "pending", true);
        if (omitted != null) Json.put(result, "omitted", omitted);
        return result;
    }

    // Called before DebugNetwork.complete makes this entry addressable by ID.
    Object observe(Object ticket, String host, Object response, int code, ClassLoader loader) {
        status = code;
        try {
            URL url = (URL) Reflect.call(Reflect.call(Reflect.call(response, "request"), "url"), "url");
            if (url == null || !host.equalsIgnoreCase(url.getHost())) {
                omit("The final response is outside the selected host.");
                return response;
            }
            try {
                headers = sanitizer.responseHeaders(Reflect.call(response, "headers"));
            } catch (Exception invalid) {
                omit("Response headers are unavailable or exceed 16 KiB.");
                return response;
            }
            Object content = Reflect.call(response, "body");
            if (content == null) {
                omit("No response body.");
                return response;
            }
            if (!DebugOkHttp.builtInResponse(content)) {
                omit(UNSUPPORTED);
                return response;
            }
            expected = (long) Reflect.call(content, "contentLength");
            Object type = Reflect.call(content, "contentType");
            if (type != null) {
                String media = DebugRequestExport.Sanitizer.mime(type.toString());
                if (media.matches("[a-z0-9.+_-]{1,64}/[a-z0-9.+_-]{1,128}")) mime = media;
            }
            String encoding = (String) Reflect.call(response, "header", new Class<?>[]{String.class}, "Content-Encoding");
            if (expected == 0) body = "";
            else if (expected > MAX) omit(TOO_LARGE);
            else if (encoding != null && !encoding.equalsIgnoreCase("identity")) omit("Encoded response body.");
            else if (mime == null || !("application/json".equals(mime) || mime.endsWith("+json")
                || "application/x-www-form-urlencoded".equals(mime) || "text/plain".equals(mime)))
                omit("Expected a UTF-8 JSON, form or plain text response.");
            else {
                Object source = Reflect.call(content, "source");
                Object buffer = Reflect.call(source, "getBuffer");
                long buffered = (long) Reflect.call(buffer, "size");
                if (buffered > MAX) {
                    omit(TOO_LARGE);
                    return response;
                }
                sample = new ByteArrayOutputStream();
                omitted = "Waiting for the app to read the response body.";
                if (buffer == source || buffered == expected) {
                    append(buffer, buffered);
                    finish();
                } else if (source.getClass().getName().equals("okio.RealBufferedSource")) {
                    return wrap(loader, ticket, response, source, type);
                } else omit(UNSUPPORTED);
            }
            if (body != null) omitted = null;
        } catch (Exception | LinkageError | StackOverflowError ignored) {
            omit(UNSUPPORTED);
        }
        return response;
    }

    /** No reads, requests or peeks are performed here. The delegate is the
     * original BufferedSource, including all bytes it may have prefetched. */
    private Object wrap(ClassLoader loader, Object ticket, Object response, Object source, Object type)
            throws ReflectiveOperationException {
        Class<?> raw = loader.loadClass("okio.Source");
        Class<?> buffered = loader.loadClass("okio.BufferedSource");
        Class<?> media = loader.loadClass("okhttp3.MediaType");
        Class<?> content = loader.loadClass("okhttp3.ResponseBody");
        Object tee = Proxy.newProxyInstance(loader, new Class<?>[]{raw}, new PassiveSource(source, ticket));
        Object replacement = loader.loadClass("okio.Okio").getMethod("buffer", raw).invoke(null, tee);
        Object rb = content.getMethod("create", media, long.class, buffered).invoke(null, type, expected, replacement);
        Object builder = response.getClass().getMethod("newBuilder").invoke(response);
        builder.getClass().getMethod("body", content).invoke(builder, rb);
        return builder.getClass().getMethod("build").invoke(builder);
    }

    private synchronized void omit(String reason) {
        sample = null;
        body = null;
        omitted = reason;
    }

    /** Copy only newly delivered bytes from the destination. Reading the
     * private copy cannot advance the application's source or its sink. */
    private synchronized boolean append(Object sink, long count) {
        if (sample == null) return false;
        if (count == -1) {
            finish();
            return false;
        }
        if (count < 0 || count > MAX - sample.size()) {
            omit(TOO_LARGE);
            return false;
        }
        try {
            Class<?> buffer = sink.getClass();
            Object copy = buffer.getConstructor().newInstance();
            long offset = (long) Reflect.call(sink, "size") - count;
            buffer.getMethod("copyTo", buffer, long.class, long.class).invoke(sink, copy, offset, count);
            sample.write((byte[]) Reflect.call(copy, "readByteArray"));
            if (sample.size() == expected) finish();
        } catch (Exception | LinkageError ignored) {
            omit(UNSUPPORTED);
        }
        return sample != null;
    }

    private synchronized void finish() {
        if (sample == null) return;
        if (expected >= 0 && sample.size() != expected) {
            omit("Incomplete response body.");
            return;
        }
        try {
            String text = StandardCharsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(sample.toByteArray())).toString();
            body = text.isEmpty() ? "" : sanitizer.clean(text, mime, true);
            if (body.getBytes(StandardCharsets.UTF_8).length > MAX) omit(TOO_LARGE);
            else omitted = null;
        } catch (Exception | LinkageError | StackOverflowError invalid) {
            omit("Invalid or unsupported UTF-8 response body.");
        } finally {
            sample = null;
        }
    }

    /** A static proxy is intentional. Never retain this capture through the
     * application's response. Look it up by opaque ticket only after reads. */
    private static final class PassiveSource implements InvocationHandler {
        private final Object source;
        private Object ticket;

        PassiveSource(Object source, Object ticket) {
            this.source = source;
            this.ticket = ticket;
        }

        @Override public Object invoke(Object proxy, Method method, Object[] args) throws Throwable {
            String name = method.getName();
            if (name.equals("equals")) return proxy == args[0];
            if (name.equals("hashCode")) return System.identityHashCode(proxy);
            Object value;
            try {
                value = method.invoke(source, args);
            } catch (InvocationTargetException error) {
                end("Response stream failed.");
                throw error.getCause();
            }
            if (ticket != null && name.equals("read")) {
                DebugResponseCapture capture = DebugNetwork.responseCapture(ticket);
                if (capture == null || !capture.append(args[0], (long) value)) ticket = null;
            } else if (name.equals("close")) end("Response closed before the app read the entire body.");
            return value;
        }

        private void end(String reason) {
            if (ticket == null) return;
            DebugResponseCapture capture = DebugNetwork.responseCapture(ticket);
            if (capture != null) capture.omit(reason);
            ticket = null;
        }
    }
}
