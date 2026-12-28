package dev.voly.agent;

import java.io.IOException;
import java.io.InterruptedIOException;
import java.lang.reflect.InvocationHandler;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.lang.reflect.Proxy;
import java.net.SocketTimeoutException;
import java.net.URL;
import java.net.UnknownHostException;
import java.util.ArrayList;
import java.util.Iterator;
import java.util.Locale;

import org.json.JSONArray;
import org.json.JSONObject;
import org.json.JSONTokener;

/**
 * OkHttp is optional and belongs to the app class loader. Only a per-call
 * chain with a recognized layout is instrumented, never a shared client,
 * builder, network interceptor list or platform stack.
 */
final class DebugOkHttp implements InvocationHandler {
    private final ClassLoader loader;
    private final Method request, proceed, method, url, toUrl, code, body, contentLength;

    private DebugOkHttp(ClassLoader loader) throws ReflectiveOperationException {
        this.loader = loader;
        Class<?> chain = loader.loadClass("okhttp3.Interceptor$Chain");
        Class<?> req = loader.loadClass("okhttp3.Request");
        Class<?> rsp = loader.loadClass("okhttp3.Response");
        request = chain.getMethod("request");
        proceed = chain.getMethod("proceed", req);
        method = req.getMethod("method");
        url = req.getMethod("url");
        toUrl = loader.loadClass("okhttp3.HttpUrl").getMethod("url");
        code = rsp.getMethod("code");
        body = rsp.getMethod("body");
        contentLength = loader.loadClass("okhttp3.ResponseBody").getMethod("contentLength");
    }

    @SuppressWarnings("unchecked")
    static void install(Object chain) {
        if (!DebugNetwork.enabled || chain == null || !Integer.valueOf(0).equals(Reflect.field(chain, "index"))) return;
        Object list = Reflect.field(chain, "interceptors");
        if (!(list instanceof ArrayList)) return;
        ArrayList<Object> interceptors = (ArrayList<Object>) list;
        if (interceptors.isEmpty()) return;
        try {
            Object first = interceptors.get(0);
            if (Proxy.isProxyClass(first.getClass()) && Proxy.getInvocationHandler(first) instanceof DebugOkHttp) return;
            ClassLoader loader = chain.getClass().getClassLoader();
            Class<?> type = loader.loadClass("okhttp3.Interceptor");
            Object observer = Proxy.newProxyInstance(loader, new Class<?>[]{type}, new DebugOkHttp(loader));
            interceptors.add(0, observer);
            DebugNetwork.sawOkHttp = true;
        } catch (Throwable ignored) { /* Unknown or obfuscated version. Proceed normally. */ }
    }

    @Override public Object invoke(Object proxy, Method m, Object[] args) throws Throwable {
        switch (m.getName()) {
            case "toString": return "Voly debug interceptor";
            case "hashCode": return System.identityHashCode(proxy);
            case "equals": return proxy == args[0];
            case "intercept": return intercept(args[0]);
            default: throw new UnsupportedOperationException(m.getName());
        }
    }

    private Object intercept(Object chain) throws Throwable {
        Object req = request.invoke(chain);
        DebugNetwork.Call call = null;
        try {
            call = DebugNetwork.begin((String) method.invoke(req), (URL) toUrl.invoke(url.invoke(req)), true, req);
            if (call != null && call.record) describeRequest(call, req);
        } catch (Exception ignored) { /* Observer failure must not suppress a real request. */ }

        Object result;
        boolean delivered = false;
        try {
            if (call != null && (call.latency > 0 || call.rule != null || call.disconnected)) {
                Object task = Reflect.call(chain, "call");
                for (int remaining = call.latency; ; remaining -= 100) {
                    if (Boolean.TRUE.equals(Reflect.call(task, "isCanceled")))
                        throw new InterruptedIOException("Canceled");
                    if (remaining <= 0) break;
                    try { Thread.sleep(Math.min(100, remaining)); }
                    catch (InterruptedException e) {
                        Thread.currentThread().interrupt();
                        throw new InterruptedIOException("Debug delay interrupted");
                    }
                }
            }
            if (call != null && call.disconnected) throw new UnknownHostException("Offline test");
            if (call != null && call.rule != null) {
                if (call.rule.timeout) {
                    delivered = true;
                    throw new SocketTimeoutException("Timeout test");
                }
                try {
                    result = simulated(req, call.rule);
                    delivered = true;
                }
                catch (ReflectiveOperationException e) {
                    // Fail closed if the library cannot construct the mock. Never
                    // make a real request in place of a matched test rule.
                    throw new IOException("OkHttp version cannot build a test response.");
                }
            } else {
                try { result = proceed.invoke(chain, req); }
                catch (InvocationTargetException e) { throw e.getCause(); }
            }
        } catch (Throwable e) {
            DebugNetwork.complete(call, 0, 0, e instanceof SocketTimeoutException ? "timeout" :
                e instanceof UnknownHostException ? "offline or unknown host" :
                e instanceof InterruptedIOException ? "interrupted" : "request failed", null, delivered);
            throw e;
        }
        if (call != null) {
            int status = 0;
            long size = 0;
            String shape = null;
            try {
                status = (int) code.invoke(result);
                Object content = body.invoke(result);
                if (call.record) {
                    call.httpVersion = httpVersion(Reflect.call(result, "protocol"));
                    call.responseKind = DebugNetwork.mediaKind(headerValue(result, "Content-Type"));
                    if (builtInResponse(content)) {
                        size = (long) contentLength.invoke(content);
                        if (call.responseKind == null) call.responseKind = bodyKind(content);
                        if (size > 0 && size <= 16384 && DebugNetwork.shouldInspect(call)) shape = inspect(result, content);
                    }
                }
            } catch (Exception | StackOverflowError ignored) { /* Skip malformed/deeply nested JSON. */ }
            if (call.details) {
                DebugResponseCapture capture = DebugNetwork.responseCapture(call.ticket);
                if (capture != null) result = capture.observe(call.ticket, call.host, result, status, loader);
            }
            DebugNetwork.complete(call, status, size, null, shape, delivered);
        }
        return result;
    }

    private static String headerValue(Object message, String field) {
        return (String) Reflect.call(message, "header", new Class<?>[]{String.class}, field);
    }

    private static String bodyKind(Object body) {
        Object type = Reflect.call(body, "contentType");
        return type == null ? null : DebugNetwork.mediaKind(type.toString());
    }

    static boolean builtInResponse(Object body) {
        if (body == null) return false;
        String type = body.getClass().getName();
        return type.equals("okhttp3.internal.http.RealResponseBody")
            || type.equals("okhttp3.ResponseBody$Companion$asResponseBody$1");
    }

    private static void describeRequest(DebugNetwork.Call call, Object request) throws ReflectiveOperationException {
        call.requestKind = DebugNetwork.mediaKind(headerValue(request, "Content-Type"));
        Object body = request.getClass().getMethod("body").invoke(request);
        if (body == null) {
            String length = headerValue(request, "Content-Length");
            if (headerValue(request, "Transfer-Encoding") == null && (length == null || "0".equals(length.trim())))
                call.requestBytes = 0;
            return;
        }
        // Multipart and form contentLength() can traverse and encode parts. Only
        // use fixed, inline lengths. Never call a custom body or read its data.
        String type = body.getClass().getName();
        if (!type.equals("okhttp3.MultipartBody") && !DebugRequestExport.Sanitizer.inMemory(body)) return;
        String kind = bodyKind(body);
        if (kind != null) call.requestKind = kind;
        if (type.equals("okhttp3.RequestBody$Companion$toRequestBody$2")) {
            Object count = Reflect.field(body, "$byteCount");
            if (count instanceof Integer) call.requestBytes = (int) count;
        } else if (type.equals("okhttp3.RequestBody$Companion$toRequestBody$1")) {
            Object bytes = Reflect.field(body, "$this_toRequestBody");
            if (bytes != null && bytes.getClass().getName().equals("okio.ByteString")) {
                Object count = Reflect.call(bytes, "size");
                if (count instanceof Integer) call.requestBytes = (int) count;
            }
        }
    }

    private static String httpVersion(Object protocol) {
        if (!(protocol instanceof Enum<?>)) return null;
        switch (((Enum<?>) protocol).name()) {
            case "HTTP_1_0": case "HTTP_1_1": return "h1";
            case "HTTP_2": case "H2_PRIOR_KNOWLEDGE": return "h2";
            case "HTTP_3": return "h3";
            default: return null;
        }
    }

    private Object simulated(Object req, DebugNetwork.Mock rule) throws ReflectiveOperationException {
        Class<?> protocol = loader.loadClass("okhttp3.Protocol");
        Class<?> builderType = loader.loadClass("okhttp3.Response$Builder");
        Class<?> media = loader.loadClass("okhttp3.MediaType");
        Class<?> content = loader.loadClass("okhttp3.ResponseBody");
        Object builder = builderType.getConstructor().newInstance();
        builderType.getMethod("request", loader.loadClass("okhttp3.Request")).invoke(builder, req);
        builderType.getMethod("protocol", protocol).invoke(builder, protocol.getField("HTTP_1_1").get(null));
        builderType.getMethod("code", int.class).invoke(builder, rule.status);
        builderType.getMethod("message", String.class).invoke(builder, "Voly test");
        String mime = "application/json; charset=utf-8";
        for (java.util.Map.Entry<String, String> pair : rule.headers.entrySet())
            if (pair.getKey().equalsIgnoreCase("Content-Type")) mime = pair.getValue();
        byte[] bytes = rule.method.equals("HEAD") || rule.status == 204 || rule.status == 205 || rule.status == 304
            ? new byte[0] : rule.body;
        Object type = media.getMethod("parse", String.class).invoke(null, mime);
        Object rb = content.getMethod("create", media, byte[].class).invoke(null, type, bytes);
        builderType.getMethod("body", content).invoke(builder, rb);
        Method header = builderType.getMethod("header", String.class, String.class);
        for (java.util.Map.Entry<String, String> pair : rule.headers.entrySet())
            header.invoke(builder, pair.getKey(), pair.getValue());
        header.invoke(builder, "Content-Type", mime);
        header.invoke(builder, "Content-Length", Integer.toString(bytes.length));
        return builderType.getMethod("build").invoke(builder);
    }

    private String inspect(Object response, Object content) throws Exception {
        Object mime = Reflect.call(content, "contentType");
        if (mime == null || !mime.toString().toLowerCase(Locale.ROOT).contains("json")) return null;
        // Do not block the app waiting for a body. Inspect only bytes already
        // buffered by Okio without requesting any additional network reads.
        Object source = Reflect.call(content, "source");
        Object buffer = Reflect.call(source, "getBuffer");
        if (buffer == null) buffer = Reflect.call(source, "buffer");
        Object available = Reflect.call(buffer, "size");
        if (!(available instanceof Number) || ((Number)available).longValue() < (long)contentLength.invoke(content))
            return null;
        Object copy = response.getClass().getMethod("peekBody", long.class).invoke(response, contentLength.invoke(content));
        String sample = (String) loader.loadClass("okhttp3.ResponseBody").getMethod("string").invoke(copy);
        return schema(new JSONTokener(sample).nextValue(), 0).toString();
    }

    private static Object schema(Object value, int depth) {
        if (depth >= 5) return "…";
        if (value instanceof JSONObject) {
            JSONObject raw = (JSONObject)value;
            JSONObject shape = Json.object();
            Iterator<String> names = raw.keys();
            for (int i = 0; names.hasNext() && i < 32; i++) {
                String key = names.next();
                if (DebugRequestExport.sensitiveField(key, "")) continue;
                String label = key.matches("[a-zA-Z_]{1,24}") ? key : "field_" + i;
                Json.put(shape, label, schema(raw.opt(key), depth + 1));
            }
            return shape;
        }
        if (value instanceof JSONArray) {
            JSONArray raw = (JSONArray)value;
            return raw.length() == 0 ? new JSONArray() : new JSONArray().put(schema(raw.opt(0), depth + 1));
        }
        if (value instanceof Number) return "number";
        if (value instanceof Boolean) return "boolean";
        return value == JSONObject.NULL || value == null ? "null" : "string";
    }
}
