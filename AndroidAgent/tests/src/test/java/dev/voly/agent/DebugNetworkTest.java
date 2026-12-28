package dev.voly.agent;

import android.os.SystemClock;
import android.os.Looper;

import org.json.JSONArray;
import org.json.JSONObject;
import org.junit.After;
import org.junit.Before;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.Shadows;
import org.robolectric.annotation.Config;
import org.robolectric.shadows.ShadowBuild;

import java.io.InterruptedIOException;
import java.lang.reflect.Field;
import java.net.ResponseCache;
import java.net.SocketTimeoutException;
import java.net.URL;
import java.net.UnknownHostException;
import java.util.ArrayList;
import java.util.Collections;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

import okhttp3.Interceptor;
import okhttp3.FormBody;
import okhttp3.MediaType;
import okhttp3.OkHttpClient;
import okhttp3.Protocol;
import okhttp3.Request;
import okhttp3.RequestBody;
import okhttp3.Response;
import okhttp3.ResponseBody;
import okhttp3.internal.connection.RealCall;
import okhttp3.internal.http.RealInterceptorChain;

import static org.junit.Assert.*;

/** Exercises the injected interceptor on real OkHttp chains, in memory and over loopback. */
@RunWith(RobolectricTestRunner.class)
@Config(sdk = 35)
public class DebugNetworkTest {
    private static final String USER_PATH = "/v2/users/alice/orders/7391";
    private static final String URL = "https://test.invalid" + USER_PATH + "?token=PRIVATE";
    private static final String JSON = "{\"name\":\"PRIVATE\",\"rows\":[{\"total\":42}]}";
    private static final String RULE = "{\"method\":\"GET\",\"host\":\"test.invalid\","
        + "\"path\":\"" + USER_PATH + "\",\"status\":429,\"rule_id\":\"scenario1\"";
    private final AtomicInteger calls = new AtomicInteger();
    private ResponseCache previous;

    @Before public void start() {
        previous = ResponseCache.getDefault();
        ShadowBuild.setHardware("ranchu");
        DebugNetwork.enable(true);
    }

    @After public void stop() {
        DebugNetwork.enable(false);
        ResponseCache.setDefault(previous);
    }

    private JSONObject run(String action, String payload) {
        JSONObject response = DebugNetwork.action(action, payload);
        assertFalse(response.toString(), response.has("error"));
        return response;
    }

    private JSONArray events() throws Exception {
        return run("trace_read", "{}").getJSONArray("events");
    }

    private Response request() throws Exception {
        return request(false);
    }

    private Response request(boolean cancelled) throws Exception {
        Request req = new Request.Builder().url(URL).header("X-Private", "PRIVATE").build();
        return request(req, cancelled);
    }

    private Response request(Request req, boolean cancelled) throws Exception {
        Interceptor app = chain -> {
            calls.incrementAndGet();
            return new Response.Builder().protocol(Protocol.HTTP_1_1).code(201).message("Created")
                .request(chain.request()).body(ResponseBody.create(JSON, MediaType.get("application/json"))).build();
        };
        return request(req, cancelled, app);
    }

    private Response request(Request req, boolean cancelled, Interceptor app) throws Exception {
        RealCall call = (RealCall) new OkHttpClient().newCall(req);
        ArrayList<Interceptor> list = new ArrayList<>(Collections.singletonList(app));
        RealInterceptorChain chain = new RealInterceptorChain(call, list, 0, null, req, 1000, 1000, 1000);
        DebugOkHttp.install(chain);
        DebugOkHttp.install(chain);
        assertEquals(2, list.size());
        if (cancelled) call.cancel();
        return chain.proceed(req);
    }

    @Test public void unmodifiedResponseAndRedactedTrace() throws Exception {
        try (Response response = request()) {
            assertEquals(201, response.code());
            assertEquals(JSON, response.body().string());
        }
        assertEquals(1, calls.get());
        JSONObject event = events().getJSONObject(0);
        assertEquals("/v2/users/:id/orders/:id", event.getString("path"));
        assertEquals("test.invalid", event.getString("host"));
        assertFalse(event.toString().contains("PRIVATE"));
        assertFalse(event.has("shape"));
        assertFalse(event.has("body"));
        run("trace_pause", "{\"paused\":false,\"inspect_json\":true}");
        try (Response response = request()) {
            assertEquals(JSON, response.body().string());
        }
        String shape = events().getJSONObject(1).getString("shape");
        assertTrue(shape.contains("number"));
        assertFalse(shape.contains("PRIVATE"));
        assertFalse(shape.contains("42"));
    }

    @Test public void summaryUsesStartTimeAndEffectiveOriginWhenCallsCompleteOutOfOrder() throws Exception {
        DebugNetwork.Call first = DebugNetwork.begin("GET", new URL("HTTPS://test.invalid/orders?token=PRIVATE"), true);
        SystemClock.sleep(250);
        DebugNetwork.Call second = DebugNetwork.begin("GET", new URL("http://test.invalid:8080/orders"), false);
        SystemClock.sleep(75);
        DebugNetwork.complete(second, 201, 42, null, null);
        SystemClock.sleep(125);
        DebugNetwork.complete(first, 200, 48, null, null);
        JSONArray captured = events();
        JSONObject slow = captured.getJSONObject(1), fast = captured.getJSONObject(0);
        assertEquals(first.wall, slow.getLong("time_ms"));
        assertEquals(second.wall, fast.getLong("time_ms"));
        assertEquals(450.0, slow.getDouble("duration_ms"), 1.0);
        assertEquals(75.0, fast.getDouble("duration_ms"), 1.0);
        assertEquals("https", slow.getString("scheme"));
        assertEquals(443, slow.getInt("port"));
        assertEquals("http", fast.getString("scheme"));
        assertEquals("test.invalid", fast.getString("host"));
        assertEquals(8080, fast.getInt("port"));
        assertFalse(captured.toString().contains("PRIVATE"));
        DebugNetwork.complete(DebugNetwork.begin("GET", new URL("http://test.invalid"), true), 204, 0, null, null);
        assertEquals(80, events().getJSONObject(2).getInt("port"));
    }

    @Test public void oneShotMockAndConditionalCleanup() throws Exception {
        run("mock_set", RULE + ",\"once\":true,\"body\":\"[123]\"}");
        assertTrue(DebugNetwork.action("mock_clear", "{\"rule_id\":\"wrong\"}").has("error"));
        try (Response response = request()) {
            assertEquals(429, response.code());
            assertEquals("[123]", response.body().string());
        }
        assertEquals(0, calls.get());
        assertEquals("scenario1", events().getJSONObject(0).getString("rule_id"));
        assertEquals(1, run("trace_read", "{}").getJSONObject("mock").getInt("hits"));
        try (Response response = request()) { assertEquals(201, response.code()); }
        assertEquals(1, calls.get());
        assertFalse(events().getJSONObject(1).getBoolean("mocked"));
        assertFalse(run("mock_clear", "{\"rule_id\":\"scenario1\"}").has("mock"));
    }

    @Test public void offlineAndTimeoutNeverLeakToNetwork() throws Exception {
        run("throttle", "{\"offline\":true,\"ttl_seconds\":3}");
        assertThrows(UnknownHostException.class, this::request);
        run("mock_set", RULE + ",\"timeout\":true,\"ttl_seconds\":1}");
        assertThrows(SocketTimeoutException.class, this::request);
        assertEquals("timeout", events().getJSONObject(1).getString("error"));
        assertTrue(events().getJSONObject(1).getBoolean("mocked"));
        assertEquals("scenario1", events().getJSONObject(1).getString("rule_id"));
        assertEquals(0, calls.get());
        SystemClock.sleep(4000);
        try (Response response = request()) { assertEquals(201, response.code()); }
        assertEquals(1, calls.get());
    }

    @Test public void turningOffJsonRemovesPriorShapesAndInvalidatesPendingInspections() throws Exception {
        run("trace_pause", "{\"paused\":false,\"inspect_json\":true}");
        try (Response response = request()) { assertEquals(201, response.code()); }
        assertTrue(events().getJSONObject(0).has("shape"));
        DebugNetwork.Call pending = DebugNetwork.begin("GET", new URL(URL), true);
        assertTrue(DebugNetwork.shouldInspect(pending));
        run("trace_pause", "{\"paused\":false,\"inspect_json\":false}");
        assertFalse(events().getJSONObject(0).has("shape"));
        assertFalse(DebugNetwork.shouldInspect(pending));
        run("trace_pause", "{\"paused\":false,\"inspect_json\":true}");
        assertFalse(DebugNetwork.shouldInspect(pending));
        DebugNetwork.complete(pending, 200, 17, null, "{\"prior\":\"string\"}");
        assertEquals(2, events().length());
        assertFalse(events().getJSONObject(1).has("shape"));
        try (Response response = request()) { assertEquals(201, response.code()); }
        assertTrue(events().getJSONObject(2).has("shape"));
    }

    @Test public void cancelledDelayDoesNotConfirmDeliveryOrContactUpstream() throws Exception {
        JSONObject set = run("mock_set", RULE + ",\"delay_ms\":150,\"timeout\":true}");
        assertTrue(set.getJSONArray("mocks").getJSONObject(0).getBoolean("timeout"));
        assertEquals(150, set.getJSONObject("mock").getInt("delay_ms"));
        assertThrows(InterruptedIOException.class, () -> request(true));
        JSONObject row = events().getJSONObject(0);
        assertEquals("interrupted", row.getString("error"));
        assertFalse(row.getBoolean("mocked"));
        assertFalse(row.has("rule_id"));
        assertEquals(0, calls.get());
        JSONObject rule = run("trace_read", "{}").getJSONObject("mock");
        assertEquals(0, rule.getInt("hits"));
        assertFalse(rule.getBoolean("active"));
    }

    @Test public void unsuccessfulMockConstructionCannotCountAsAHit() throws Exception {
        run("mock_set", RULE + "}");
        DebugNetwork.Call call = DebugNetwork.begin("GET", new URL(URL), true);
        assertNotNull(call.rule);
        DebugNetwork.complete(call, 0, 0, "request failed", null, false);
        JSONObject row = events().getJSONObject(0);
        assertFalse(row.getBoolean("mocked"));
        assertFalse(row.has("rule_id"));
        assertEquals(0, run("trace_read", "{}").getJSONObject("mock").getInt("hits"));
    }

    @Test public void clearExposesLastPriorIdAndPreservesExclusiveCursorOrder() throws Exception {
        URL url = new URL(URL);
        long initial = run("trace_read", "{}").getLong("cleared_through");
        DebugNetwork.complete(DebugNetwork.begin("GET", url, true), 200, 0, null, null);
        long previous = events().getJSONObject(0).getLong("id");
        assertTrue(previous > initial);
        assertEquals(previous, run("trace_clear", "{}").getLong("cleared_through"));
        for (int i = 0; i < 3; i++)
            DebugNetwork.complete(DebugNetwork.begin("GET", url, true), 200, i, null, null);
        JSONObject first = run("trace_read", "{\"after\":0,\"limit\":1}");
        long cursor = first.getJSONArray("events").getJSONObject(0).getLong("id");
        assertEquals(previous + 1, cursor);
        assertEquals(previous, first.getLong("cleared_through"));
        JSONObject second = run("trace_read", "{\"after\":" + cursor + ",\"limit\":1}");
        assertEquals(previous, second.getLong("cleared_through"));
        assertEquals(cursor + 1, second.getJSONArray("events").getJSONObject(0).getLong("id"));
        assertEquals(cursor + 2, run("trace_read", "{\"limit\":1}")
            .getJSONArray("events").getJSONObject(0).getLong("id"));
    }

    @Test public void concurrentRequestsConsumeOneShotExactlyOnce() throws Exception {
        run("mock_set", RULE + "}");
        int workers = 16;
        ExecutorService pool = Executors.newFixedThreadPool(workers);
        CountDownLatch ready = new CountDownLatch(workers), gate = new CountDownLatch(1);
        ArrayList<Future<Integer>> results = new ArrayList<>();
        try {
            for (int i = 0; i < workers; i++) results.add(pool.submit(() -> {
                ready.countDown();
                gate.await();
                try (Response response = request()) { return response.code(); }
            }));
            assertTrue(ready.await(5, TimeUnit.SECONDS));
            gate.countDown();
            int mocked = 0;
            for (Future<Integer> result : results) {
                int code = result.get(10, TimeUnit.SECONDS);
                if (code == 429) mocked++;
                else assertEquals(201, code);
            }
            assertEquals(1, mocked);
            assertEquals(workers - 1, calls.get());
            JSONArray rows = events();
            assertEquals(workers, rows.length());
            for (int i = 1; i < workers; i++)
                assertEquals(rows.getJSONObject(i - 1).getLong("id") + 1, rows.getJSONObject(i).getLong("id"));
            assertFalse(run("trace_read", "{}").getJSONObject("mock").getBoolean("active"));
        } finally {
            gate.countDown();
            pool.shutdownNow();
        }
    }

    @Test public void clearDiscardsInFlightAndCursorReadsOldestFirst() throws Exception {
        URL url = new URL(URL);
        DebugNetwork.Call previousCall = DebugNetwork.begin("GET", url, true);
        run("trace_clear", "{}");
        DebugNetwork.complete(previousCall, 200, 0, null, null);
        assertEquals(0, events().length());
        for (int i = 0; i < 520; i++)
            DebugNetwork.complete(DebugNetwork.begin("GET", url, true), 200, i, null, null);
        JSONArray latest = events();
        assertEquals(200, latest.length());
        assertEquals(320, latest.getJSONObject(0).getInt("bytes"));
        assertEquals(519, latest.getJSONObject(199).getInt("bytes"));
        JSONObject page = run("trace_read", "{\"after\":0,\"limit\":2}");
        assertEquals(8, page.getInt("dropped"));
        assertEquals(8, page.getJSONArray("events").getJSONObject(0).getInt("bytes"));
        run("trace_pause", "{\"paused\":true}");
        assertNull(DebugNetwork.begin("GET", url, true));
    }

    @Test public void invalidRulesPreserveExistingMock() throws Exception {
        run("mock_set", RULE + "}");
        for (String bad : new String[]{",\"delay_ms\":-1}", ",\"delay_ms\":0.5}", ",\"ttl_seconds\":0}",
                ",\"delay_ms\":10001}", ",\"ttl_seconds\":301}", ",\"once\":\"no\"}",
                ",\"body\":\"bad JSON\"}", ",\"path\":\"/session/*\"}",
                ",\"path\":\"/private?token\"}", ",\"rule_id\":\"bad id\"}"})
            assertTrue(DebugNetwork.action("mock_set", RULE + bad).has("error"));
        assertEquals("scenario1", run("trace_read", "{}").getJSONObject("mock").getString("rule_id"));
        DebugNetwork.enable(false);
        assertTrue(DebugNetwork.action("trace_read", "{}").has("error"));
        DebugNetwork.enable(true);
        assertFalse(run("trace_read", "{}").has("mock"));
    }

    private void capture() {
        run("curl_capture", "{\"enabled\":true,\"host\":\"TEST.invalid\",\"ttl_seconds\":30}");
    }

    private JSONObject export(Request req) throws Exception {
        try (Response response = request(req, false)) {
            assertSame(req, response.request());
            assertEquals(201, response.code());
        }
        JSONArray events = events();
        long id = events.getJSONObject(events.length() - 1).getLong("id");
        return DebugNetwork.action("export_curl", "{\"id\":" + id + "}");
    }

    @Test public void exportIsScopedToNewOkHttpCallsAndSanitizesAllFields() throws Exception {
        Request req = new Request.Builder()
            .url("https://PRIVATE:PRIVATE@test.invalid:8042/v1/orders?item=a%2Bb&%74oken=PRIVATE&item=3#PRIVATE")
            .header("X-Public", "value").header("Authorization", "Bearer PRIVATE")
            .header("Cookie", "PRIVATE").header("X-API-Key", "PRIVATE")
            .post(RequestBody.create("{\"items\":[{\"card\":5,\"password\":\"PRIVATE\",\"valid\":true}],"
                + "\"details\":{\"access_token\":\"PRIVATE\"}}", MediaType.get("application/my+json"))).build();
        assertTrue(export(req).has("error"));
        assertFalse(run("trace_read", "{}").has("curl_ids"));
        capture();
        assertTrue(export(req.newBuilder().url("https://sub.test.invalid/orders").build()).has("error"));
        JSONObject out = export(req);
        assertEquals("POST", out.getString("method"));
        assertEquals("https://test.invalid:8042/v1/orders?item=a%2Bb&%74oken=REDACTED&item=3", out.getString("url"));
        assertTrue(out.getBoolean("redacted"));
        assertFalse(out.toString().contains("PRIVATE"));
        assertEquals("value", out.getJSONObject("headers").getString("X-Public"));
        assertTrue(out.getJSONObject("headers").getString("Content-Type").startsWith("application/my+json"));
        JSONObject body = new JSONObject(out.getString("body"));
        assertEquals("REDACTED", body.getJSONObject("details").getString("access_token"));
        assertEquals(5, body.getJSONArray("items").getJSONObject(0).getInt("card"));
        assertEquals("REDACTED", body.getJSONArray("items").getJSONObject(0).getString("password"));
        DebugNetwork.complete(DebugNetwork.begin("GET", new URL(URL), false), 200, 50, null, null);
        JSONObject trace = run("trace_read", "{}");
        assertEquals("test.invalid", trace.getString("curl_host"));
        assertEquals(1, trace.getJSONArray("curl_ids").length());
        assertTrue(trace.getInt("curl_seconds") > 0 && trace.getInt("curl_seconds") <= 30);
        assertFalse(trace.toString().contains("PRIVATE"));
        assertFalse(trace.toString().contains("X-Public"));
        assertFalse(trace.toString().contains("item="));
        assertEquals(3, calls.get());
        JSONObject reset = export(new Request.Builder().url("https://test.invalid/re%73et/PRIVATE/PRIVATE").build());
        assertEquals("https://test.invalid/re%73et/REDACTED/REDACTED", reset.getString("url"));
        assertTrue(reset.getBoolean("redacted"));
        assertFalse(events().toString().contains("PRIVATE"));
    }

    @Test public void exportPreservesBuiltInFormsByteStringsAndByteRanges() throws Exception {
        capture();
        Request.Builder builder = new Request.Builder().url("http://test.invalid/orders?color=blue");
        FormBody form = new FormBody.Builder().add("filter", "red & blue").add("session_id", "PRIVATE").build();
        JSONObject out = export(builder.post(form).build());
        assertEquals("filter=red%20%26%20blue&session_id=REDACTED", out.getString("body"));
        assertEquals("application/x-www-form-urlencoded", out.getJSONObject("headers").getString("Content-Type"));
        assertTrue(out.getBoolean("redacted"));
        MediaType json = MediaType.get("application/json");
        String original = "{ \"text\": \"don't change this\" }";
        JSONObject string = export(builder.post(RequestBody.create(okio.ByteString.encodeUtf8(original), json)).build());
        assertEquals(original, string.getString("body"));
        assertFalse(string.getBoolean("redacted"));
        byte[] raw = "PRIVATE[1,2]PRIVATE".getBytes(java.nio.charset.StandardCharsets.UTF_8);
        JSONObject range = export(builder.post(RequestBody.create(raw, json, 7, 5)).build());
        assertEquals("[1,2]", range.getString("body"));
        assertFalse(range.toString().contains("PRIVATE"));
    }

    @Test public void exportNeverTouchesCustomStreamingBodiesOrPretendsToHaveBinaryData() throws Exception {
        capture();
        Request.Builder builder = new Request.Builder().url(URL);
        AtomicInteger accessed = new AtomicInteger();
        RequestBody custom = new RequestBody() {
            @Override public boolean isOneShot() { accessed.incrementAndGet(); return true; }
            @Override public boolean isDuplex() { accessed.incrementAndGet(); return true; }
            @Override public long contentLength() { accessed.incrementAndGet(); return 100; }
            @Override public MediaType contentType() { accessed.incrementAndGet(); return MediaType.get("application/json"); }
            @Override public void writeTo(okio.BufferedSink ignored) { accessed.incrementAndGet(); }
        };
        assertTrue(export(builder.post(custom).build()).has("error"));
        assertEquals(0, accessed.get());
        MediaType json = MediaType.get("application/json");
        for (RequestBody body : new RequestBody[]{RequestBody.create(new byte[16385], json),
                RequestBody.create(new byte[]{(byte) 0xff}, json),
                RequestBody.create("PRIVATE", json), RequestBody.create("{}", MediaType.get("text/plain"))}) {
            JSONObject error = export(builder.post(body).build());
            assertTrue(error.has("error"));
            assertFalse(error.toString().contains("PRIVATE"));
        }
        assertEquals(5, calls.get());
    }

    @Test public void exportExpiresWhenIdleAndErasesInFlightAndCompletedDetails() throws Exception {
        for (String invalid : new String[]{"{}", "{\"enabled\":true,\"host\":\"*\"}",
                "{\"enabled\":true,\"host\":\"test.invalid:443\"}", "{\"enabled\":true,\"host\":\"a\",\"ttl_seconds\":301}"})
            assertTrue(DebugNetwork.action("curl_capture", invalid).has("error"));
        Request req = new Request.Builder().url(URL).build();
        capture();
        DebugNetwork.Call previousCall = DebugNetwork.begin("GET", new URL(URL), true, req);
        run("curl_capture", "{\"enabled\":false}");
        capture();
        DebugNetwork.complete(previousCall, 200, 0, null, null);
        assertEquals(0, run("trace_read", "{}").getJSONArray("curl_ids").length());
        for (int i = 0; i < 21; i++) assertFalse(export(req).has("error"));
        JSONArray ids = run("trace_read", "{}").getJSONArray("curl_ids");
        assertEquals(20, ids.length());
        String first = "{\"id\":" + events().getJSONObject(1).getLong("id") + "}";
        assertTrue(DebugNetwork.action("export_curl", first).has("error"));
        run("trace_pause", "{\"paused\":true}");
        assertFalse(run("trace_read", "{}").has("curl_ids"));
        assertTrue(DebugNetwork.action("curl_capture", "{\"enabled\":true,\"host\":\"test.invalid\"}").has("error"));
        run("trace_pause", "{\"paused\":false}");
        capture();
        run("trace_clear", "{}");
        assertFalse(run("trace_read", "{}").has("curl_host"));
        run("curl_capture", "{\"enabled\":true,\"host\":\"test.invalid\",\"ttl_seconds\":1}");
        assertFalse(export(req).has("error"));
        Shadows.shadowOf(Looper.getMainLooper()).idleFor(2, TimeUnit.SECONDS);
        Field buffer = DebugNetwork.class.getDeclaredField("export");
        buffer.setAccessible(true);
        assertNull(buffer.get(null));
        assertFalse(run("trace_read", "{}").has("curl_seconds"));
    }

    private void captureDetails() throws Exception {
        assertTrue(run("curl_capture", "{\"enabled\":true,\"host\":\"test.invalid\",\"include_response\":true}")
            .getBoolean("details_enabled"));
    }

    private String lastId() throws Exception {
        JSONArray rows = events();
        return "{\"id\":" + rows.getJSONObject(rows.length() - 1).getLong("id") + "}";
    }

    private JSONObject lastResponse() throws Exception {
        return run("network_details", lastId()).getJSONObject("response");
    }

    private Response response(ResponseBody body) throws Exception {
        return request(new Request.Builder().url(URL).build(), false, chain ->
            new Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).code(200)
                .message("OK").body(body).build());
    }

    private static ResponseBody streamed(String value, long length, AtomicInteger reads) {
        okio.Source source = new okio.ForwardingSource(new okio.Buffer().writeUtf8(value)) {
            @Override public long read(okio.Buffer sink, long count) throws java.io.IOException {
                reads.incrementAndGet();
                return super.read(sink, Math.min(11L, count));
            }
        };
        return new okhttp3.internal.http.RealResponseBody("application/json", length, okio.Okio.buffer(source));
    }

    @Test public void responseCaptureRequiresSeparateConsentAndExactHost() throws Exception {
        JSONObject before = run("trace_read", "{}");
        assertFalse(before.getBoolean("details_enabled"));
        assertEquals(0, before.getJSONArray("mocks").length());
        assertTrue(DebugNetwork.action("curl_capture",
            "{\"enabled\":true,\"host\":\"test.invalid\",\"include_response\":1}").has("error"));
        capture();
        try (Response r = request()) { assertEquals(JSON, r.body().string()); }
        assertTrue(DebugNetwork.action("network_details", lastId()).has("error"));
        assertEquals(0, run("trace_read", "{}").getJSONArray("details_ids").length());
        captureDetails();
        assertTrue(export(new Request.Builder().url("https://sub.test.invalid/").build()).has("error"));
        assertTrue(DebugNetwork.action("network_details", lastId()).has("error"));
        try (Response r = request()) { assertEquals(JSON, r.body().string()); }
        assertEquals(JSON, lastResponse().getString("body"));
        assertEquals(1, run("trace_read", "{}").getJSONArray("details_ids").length());
        assertFalse(run("curl_capture", "{\"enabled\":false}").getBoolean("details_enabled"));
        assertTrue(DebugNetwork.action("network_details", lastId()).has("error"));
    }

    @Test public void detailsShowSanitizedRequestAndResponseWithoutLeakingIntoTrace() throws Exception {
        captureDetails();
        String payload = "{\"items\":[{\"id\":7,\"password\":\"PRIVATE\",\"description\":\"Bearer PRIVATE\"}],"
            + "\"link\":\"https://test.invalid/file?X-Amz-Signature=PRIVATE\","
            + "\"jwtValue\":\"eyJabc.PRIVATE.zzz\",\"text\":\"OK\"}";
        Request req = new Request.Builder().url("https://test.invalid/search?q=kalem&redirect=foo%3Fsig%3DPRIVATE")
            .header("X-Feature", "public").header("Cookie", "PRIVATE").header("X-Origin", "Basic PRIVATE")
            .post(RequestBody.create(payload, MediaType.get("application/json"))).build();
        try (Response response = request(req, false, chain -> new Response.Builder()
                .protocol(Protocol.HTTP_1_1).code(202).message("Accepted").request(chain.request())
                .addHeader("X-Feature", "public").addHeader("x-feature", "second")
                .header("X-Link", "https://cdn.invalid?%73ignature=PRIVATE")
                .header("Set-Cookie", "id=PRIVATE").header("X-Auth", "PRIVATE")
                .body(ResponseBody.create(payload, MediaType.get("application/test+json"))).build())) {
            JSONObject complete = run("network_details", lastId());
            assertEquals(payload, response.body().string());
            assertFalse(complete.toString(), complete.toString().contains("PRIVATE"));
            JSONObject request = complete.getJSONObject("request"), reply = complete.getJSONObject("response");
            assertTrue(request.getBoolean("redacted"));
            assertTrue(request.getString("url").contains("q=kalem&redirect=REDACTED"));
            assertEquals("public", request.getJSONObject("headers").getString("X-Feature"));
            assertEquals("application/json", request.getString("mime"));
            assertEquals(202, reply.getInt("status"));
            assertTrue(reply.getBoolean("redacted"));
            assertEquals("application/test+json", reply.getString("mime"));
            assertEquals("public, second", reply.getJSONObject("headers").getString("X-Feature"));
            assertFalse(reply.getJSONObject("headers").has("Set-Cookie"));
            assertEquals(request.getString("body"), reply.getString("body"));
            JSONObject clean = new JSONObject(reply.getString("body"));
            assertEquals("OK", clean.getString("text"));
            assertEquals("REDACTED", clean.getJSONArray("items").getJSONObject(0).getString("description"));
            assertEquals("REDACTED", clean.getString("link"));
            assertEquals(7, clean.getJSONArray("items").getJSONObject(0).getInt("id"));
            assertEquals(request.getString("body"), run("export_curl", lastId()).getString("body"));
            String trace = run("trace_read", "{}").toString();
            assertFalse(trace.contains("PRIVATE"));
            assertFalse(trace.contains("kalem"));
            assertFalse(trace.contains("X-Feature"));
        }
    }

    @Test public void streamedDetailsReadOnlyWhatTheAppReadsAndRespectEviction() throws Exception {
        captureDetails();
        String payload = "{\"nested\":{\"secret\":\"PRIVATE\",\"ok\":true},\"rows\":[1,2,3]}";
        for (long length : new long[]{-1, payload.length()}) {
            AtomicInteger reads = new AtomicInteger();
            try (Response r = response(streamed(payload, length, reads))) {
                assertEquals(0, reads.get());
                assertTrue(lastResponse().toString(), lastResponse().getBoolean("pending"));
                assertEquals("{", r.body().source().readUtf8(1));
                assertEquals(1, reads.get());
                assertFalse(lastResponse().has("body"));
                assertEquals(payload.substring(1), r.body().source().readUtf8());
                assertFalse(lastResponse().has("pending"));
                String clean = lastResponse().getString("body");
                assertTrue(clean.contains("REDACTED"));
                assertFalse(clean.contains("PRIVATE"));
            }
        }
        try (Response r = response(streamed(payload, -1, new AtomicInteger()))) {
            assertEquals("{", r.body().source().readUtf8(1));
        }
        assertFalse(lastResponse().has("pending"));
        assertFalse(lastResponse().has("body"));
        assertTrue(lastResponse().has("omitted"));
        try (Response r = response(streamed(payload, -1, new AtomicInteger()))) {
            assertEquals("{", r.body().source().readUtf8(1));
            String id = lastId();
            run("trace_clear", "{}");
            captureDetails();
            assertEquals(payload.substring(1), r.body().source().readUtf8());
            assertTrue(DebugNetwork.action("network_details", id).has("error"));
            assertEquals(0, run("trace_read", "{}").getJSONArray("details_ids").length());
        }
    }

    @Test public void detailsRespectBodyLimitsMediaTypesAndRedirects() throws Exception {
        captureDetails();
        MediaType text = MediaType.get("text/plain");
        for (String raw : new String[]{"OK", "token=PRIVATE", "Basic PRIVATE", new String(new char[262144]).replace('\0','a')}) {
            try (Response r = response(ResponseBody.create(raw, text))) {
                assertEquals(raw, r.body().string());
                assertEquals(raw.contains("PRIVATE") ? "REDACTED" : raw, lastResponse().getString("body"));
            }
        }
        String json = "{\"token=PRIVATE\":\"PRIVATE\",\"note\":\"https://cdn.invalid/?access_token_id=PRIVATE\","
            + "\"nested\":{\"secret\":\"PRIVATE\"},\"id\":72}";
        try (Response r = response(ResponseBody.create(json, text))) {
            assertEquals(json, r.body().string());
            assertFalse(lastResponse().toString().contains("PRIVATE"));
            assertEquals(72, new JSONObject(lastResponse().getString("body")).getInt("id"));
        }
        String form = "q=blue%20cat&session=PRIVATE";
        try (Response r = response(ResponseBody.create(form, MediaType.get("application/x-www-form-urlencoded")))) {
            assertEquals(form, r.body().string());
            assertEquals("q=blue%20cat&session=REDACTED", lastResponse().getString("body"));
        }
        for (ResponseBody body : new ResponseBody[]{ResponseBody.create("PRIVATE", MediaType.get("image/jpeg")),
                ResponseBody.create(new byte[262145], text), ResponseBody.create(new byte[]{(byte) 0xff}, text),
                ResponseBody.create("PRIVATE", MediaType.get("application/json"))}) {
            try (Response r = response(body)) { assertSame(body, r.body()); }
            assertFalse(lastResponse().has("body"));
            assertTrue(lastResponse().has("omitted"));
        }
        Request req = new Request.Builder().url(URL).post(RequestBody.create("OK", text)).build();
        assertTrue(export(req).has("error"));
        assertEquals("OK", run("network_details", lastId()).getJSONObject("request").getString("body"));
        try (Response r = request(req, false, chain -> new Response.Builder().protocol(Protocol.HTTP_1_1)
                .code(200).message("OK").request(req.newBuilder().url("https://other.invalid/").build())
                .header("X-Source", "PRIVATE").body(ResponseBody.create("PRIVATE", text)).build())) {
            assertEquals("PRIVATE", r.body().string());
            assertFalse(lastResponse().toString().contains("PRIVATE"));
            assertTrue(lastResponse().has("omitted"));
        }
        run("throttle", "{\"offline\":true}");
        assertThrows(UnknownHostException.class, this::request);
        assertEquals(0, lastResponse().getInt("status"));
        assertTrue(lastResponse().has("omitted"));
    }

    @Test public void realLoopbackResponseReachesTheAppAndTheSanitizedInspector() throws Exception {
        captureDetails();
        String payload = "{\"ok\":true,\"token\":\"PRIVATE\"}";
        try (java.net.ServerSocket server = new java.net.ServerSocket(0, 1, java.net.InetAddress.getByName("127.0.0.1"))) {
            server.setSoTimeout(5000);
            ExecutorService pool = Executors.newSingleThreadExecutor();
            try {
                Future<?> serverResult = pool.submit(() -> {
                    try (java.net.Socket peer = server.accept()) {
                        peer.setSoTimeout(5000);
                        java.io.BufferedReader request = new java.io.BufferedReader(new java.io.InputStreamReader(
                            peer.getInputStream(), java.nio.charset.StandardCharsets.US_ASCII));
                        String line;
                        do { line = request.readLine(); } while (line != null && !line.isEmpty());
                        String wire = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nSet-Cookie: id=PRIVATE\r\n"
                            + "X-Reply: yes\r\nConnection: close\r\nContent-Length: " + payload.length() + "\r\n\r\n" + payload;
                        peer.getOutputStream().write(wire.getBytes(java.nio.charset.StandardCharsets.US_ASCII));
                    }
                    return null;
                });
                OkHttpClient client = new OkHttpClient.Builder().proxy(java.net.Proxy.NO_PROXY)
                    .dns(host -> Collections.singletonList(java.net.InetAddress.getByName("127.0.0.1")))
                    .callTimeout(5, TimeUnit.SECONDS).build();
                Request req = new Request.Builder().url("http://test.invalid:" + server.getLocalPort() + "/orders").build();
                try (Response r = request(req, false, chain -> client.newCall(chain.request()).execute())) {
                    assertEquals(200, r.code());
                    assertEquals(payload, r.body().string());
                    JSONObject captured = lastResponse();
                    assertEquals("yes", captured.getJSONObject("headers").getString("X-Reply"));
                    assertEquals("REDACTED", new JSONObject(captured.getString("body")).getString("token"));
                    assertFalse(captured.toString().contains("PRIVATE"));
                }
                serverResult.get(5, TimeUnit.SECONDS);
            } finally { pool.shutdownNow(); }
        }
    }

    @Test public void multipleRulesPrioritizeTheMostSpecificQueryThenNewestAndReplaceByRoute() throws Exception {
        captureDetails();
        JSONObject base = new JSONObject(RULE + "}").put("once", false);
        JSONObject specific = new JSONObject(base.toString()).put("rule_id", "specific").put("once", true)
            .put("query_params", new JSONObject().put("q", "red blue").put("color", "a+b"))
            .put("response_headers", new JSONObject().put("X-Debug", "fixture-header")
                .put("content-type", "application/test+json"))
            .put("body", "{\"x\":\"fixture-value\",\"secret\":\"PRIVATE\"}").put("status", 202);
        run("mock_set", specific.toString());
        run("mock_set", base.toString());
        JSONObject simple = new JSONObject(base.toString()).put("rule_id", "simple").put("status", 204)
            .put("query_params", new JSONObject().put("q", "red blue"));
        run("mock_set", simple.toString());
        JSONObject newest = new JSONObject(base.toString()).put("rule_id", "newest").put("status", 403)
            .put("query_params", new JSONObject().put("color", "a+b"));
        run("mock_set", newest.toString());
        Request req = new Request.Builder().url(URL + "&q=wrong&%71=red+blue&color=a%2Bb").build();
        try (Response r = request(req, false)) {
            assertEquals(202, r.code());
            assertEquals("application/test+json", r.header("Content-Type"));
            assertEquals("fixture-header", r.header("X-Debug"));
            assertEquals(specific.getString("body"), r.body().string());
            JSONObject details = lastResponse();
            assertEquals("fixture-header", details.getJSONObject("headers").getString("X-Debug"));
            assertTrue(details.getString("body").contains("fixture-value"));
            assertFalse(details.toString().contains("PRIVATE"));
        }
        JSONObject trace = run("trace_read", "{}");
        assertFalse(trace.toString().contains("fixture-header"));
        assertFalse(trace.toString().contains("fixture-value"));
        assertFalse(trace.toString().contains("red blue"));
        JSONArray mocks = trace.getJSONArray("mocks");
        assertEquals(4, mocks.length());
        assertEquals("newest", mocks.getJSONObject(0).getString("rule_id"));
        JSONObject used = mocks.getJSONObject(3);
        assertEquals(2, used.getInt("header_count"));
        assertEquals(2, used.getInt("query_count"));
        assertEquals(1, used.getInt("hits"));
        assertFalse(used.getBoolean("active"));
        try (Response r = request(req, false)) { assertEquals(403, r.code()); }
        run("mock_clear", "{\"rule_id\":\"newest\"}");
        try (Response r = request(req, false)) { assertEquals(204, r.code()); }
        simple.put("status", 502).put("rule_id", "replacement");
        assertEquals(3, run("mock_set", simple.toString()).getJSONArray("mocks").length());
        try (Response r = request(req, false)) { assertEquals(502, r.code()); }
        try (Response r = request()) { assertEquals(429, r.code()); }
        assertEquals(0, calls.get());
        assertEquals(0, run("mock_clear", "{}").getJSONArray("mocks").length());
        try (Response r = request()) { assertEquals(201, r.code()); }
    }

    @Test public void malformedHeadersAndDuplicateIdsCannotReplaceActiveRules() throws Exception {
        JSONObject rule = new JSONObject(RULE + "}");
        run("mock_set", rule.toString());
        for (String forbidden : new String[]{"Host", "location", "Authorization", "X-Api-Key", "Set-Cookie",
                "Content-Encoding", "Content-Length", "Transfer-Encoding", "Connection", "Bad Header"}) {
            rule.put("response_headers", new JSONObject().put(forbidden, "unsafe"));
            assertTrue(forbidden, DebugNetwork.action("mock_set", rule.toString()).has("error"));
        }
        for (JSONObject map : new JSONObject[]{new JSONObject().put("X", "one").put("x", "two"),
                new JSONObject().put("X", 4), new JSONObject().put("X", "a\r\nSet-Cookie: b"),
                new JSONObject().put("X", "Bearer PRIVATE"), new JSONObject().put("X", "ğ")}) {
            assertTrue(DebugNetwork.action("mock_set", rule.put("response_headers", map).toString()).has("error"));
        }
        rule.remove("response_headers");
        rule.put("query_params", new JSONObject().put("q", "variant"));
        assertTrue(DebugNetwork.action("mock_set", rule.toString()).has("error"));
        rule.put("rule_id", "new");
        JSONObject tooMany = new JSONObject();
        for (int i = 0; i < 21; i++) tooMany.put("k" + i, "v");
        for (JSONObject map : new JSONObject[]{tooMany, new JSONObject().put("", "v"), new JSONObject().put("q", "a\nb"),
                new JSONObject().put("token", "PRIVATE"), new JSONObject().put("q", "https://cdn.invalid?sig=PRIVATE"),
                new JSONObject().put("q", 5), new JSONObject().put("q", new String(new char[513]).replace('\0','ğ'))}) {
            assertTrue(DebugNetwork.action("mock_set", rule.put("query_params", map).toString()).has("error"));
        }
        assertEquals(1, run("trace_read", "{}").getJSONArray("mocks").length());
        try (Response r = request()) { assertEquals(429, r.code()); }
    }

    @Test public void capacityRejectsLiveRuleEvictionAndReclaimsConsumedRules() throws Exception {
        JSONObject rule = new JSONObject(RULE + "}");
        run("mock_set", rule.toString());
        for (int i = 1; i <= 20; i++) {
            rule.put("path", "/order" + i).put("rule_id", "r" + i).put("ttl_seconds", 2);
            if (i < 20) run("mock_set", rule.toString());
            else assertTrue(DebugNetwork.action("mock_set", rule.toString()).has("error"));
        }
        try (Response r = request()) { assertEquals(429, r.code()); }
        assertEquals(20, run("mock_set", rule.toString()).getJSONArray("mocks").length());
        SystemClock.sleep(3000);
        assertEquals(0, run("trace_read", "{}").getJSONArray("mocks").length());
    }

    @Test public void headerLimitsAndExpiredStreamsNeverPublishPartialValues() throws Exception {
        run("curl_capture", "{\"enabled\":true,\"host\":\"test.invalid\",\"ttl_seconds\":1,\"include_response\":true}");
        Request req = new Request.Builder().url(URL).header("X-Oversized", new String(new char[16384]).replace('\0','a')).build();
        try (Response r = request(req, false, chain -> new Response.Builder().request(req)
                .protocol(Protocol.HTTP_1_1).code(200).message("OK").header("X-Long", req.header("X-Oversized"))
                .body(ResponseBody.create(JSON, MediaType.get("application/json"))).build())) {
            assertEquals(JSON, r.body().string());
            JSONObject details = run("network_details", lastId());
            for (String side : new String[]{"request", "response"}) {
                assertTrue(details.getJSONObject(side).has("omitted"));
                assertEquals(0, details.getJSONObject(side).getJSONObject("headers").length());
            }
            assertTrue(DebugNetwork.action("export_curl", lastId()).has("error"));
        }
        try (Response r = response(streamed(JSON, -1, new AtomicInteger()))) {
            String id = lastId();
            assertEquals("{", r.body().source().readUtf8(1));
            Shadows.shadowOf(Looper.getMainLooper()).idleFor(2, TimeUnit.SECONDS);
            assertEquals(JSON.substring(1), r.body().source().readUtf8());
            assertTrue(DebugNetwork.action("network_details", id).has("error"));
            assertFalse(run("trace_read", "{}").getBoolean("details_enabled"));
        }
    }

    @Test public void streamFailurePropagatesOriginalErrorAndDiscardsSample() throws Exception {
        captureDetails();
        java.io.IOException failure = new java.io.IOException("PRIVATE");
        okio.Source source = new okio.ForwardingSource(new okio.Buffer().writeUtf8("{")) {
            @Override public long read(okio.Buffer sink, long count) throws java.io.IOException {
                long result = super.read(sink, count);
                if (result == -1) throw failure;
                return result;
            }
        };
        try (Response r = response(new okhttp3.internal.http.RealResponseBody(
                "application/json", -1, okio.Okio.buffer(source)))) {
            assertSame(failure, assertThrows(java.io.IOException.class, () -> r.body().string()));
            JSONObject detail = lastResponse();
            assertFalse(detail.has("body"));
            assertFalse(detail.has("pending"));
            assertTrue(detail.has("omitted"));
            assertFalse(detail.toString().contains("PRIVATE"));
        }
    }

    @Test public void rulesCombineHeadersQueriesAndOperationsWithoutLeakingValues() throws Exception {
        assertTrue(run("trace_read", "{}").getBoolean("advanced_matchers"));
        JSONObject base = new JSONObject(RULE + "}").put("method", "POST").put("once", false);
        JSONObject headers = new JSONObject().put("X-Shop", "North").put("X-Mode", "Listings");
        JSONObject specific = new JSONObject(base.toString()).put("rule_id", "specific").put("status", 202)
            .put("request_headers", headers).put("operation_name", "ProductList")
            .put("query_params", new JSONObject().put("q", "red blue"));
        run("mock_set", specific.toString());
        JSONObject operation = new JSONObject(base.toString()).put("rule_id", "operation").put("status", 207)
            .put("operation_name", "ProductList");
        run("mock_set", operation.toString());
        JSONObject byHeaders = new JSONObject(base.toString()).put("rule_id", "region").put("status", 209)
            .put("request_headers", headers);
        run("mock_set", byHeaders.toString());
        JSONObject state = run("mock_set", base.toString());
        JSONArray rules = state.getJSONArray("mocks");
        assertEquals(4, rules.length());
        assertTrue(rules.getJSONObject(3).getBoolean("has_operation"));
        assertFalse(rules.getJSONObject(1).getBoolean("has_operation"));
        assertEquals(2, rules.getJSONObject(3).getInt("request_header_count"));
        assertEquals(0, rules.getJSONObject(3).getInt("header_count"));
        String body = "{\"variables\":{\"operationName\":\"Ignored\"},\"operationName\":\"ProductList\"}";
        Request req = new Request.Builder().url(URL + "&q=red+blue").header("x-shop", "North")
            .addHeader("X-SHOP", "Second").header("x-mode", "Listings")
            .post(RequestBody.create(body, MediaType.get("application/graphql+json"))).build();
        try (Response r = request(req, false)) { assertEquals(202, r.code()); }
        try (Response r = request(req.newBuilder().url(URL).build(), false)) { assertEquals(209, r.code()); }
        try (Response r = request(req.newBuilder().header("X-Shop", "north").build(), false)) { assertEquals(207, r.code()); }
        try (Response r = request(req.newBuilder().removeHeader("X-Mode")
                .post(RequestBody.create("{\"operationName\":\"productlist\"}", MediaType.get("application/json"))).build(), false)) {
            assertEquals(429, r.code());
        }
        JSONObject changed = specific.put("status", 203).put("rule_id", "changed")
            .put("request_headers", new JSONObject().put("X-MODE", "Listings").put("x-shop", "North"));
        assertEquals(4, run("mock_set", changed.toString()).getJSONArray("mocks").length());
        try (Response r = request(req, false)) { assertEquals(203, r.code()); }
        String trace = run("trace_read", "{}").toString().toLowerCase(java.util.Locale.ROOT);
        for (String value : new String[]{"x-shop", "listings", "north", "productlist", "red blue"})
            assertFalse(value, trace.contains(value));
        assertEquals(0, calls.get());
    }

    @Test public void getOperationMatchesDecodedRepeatedQueryAndRejectsInvalidMatchers() throws Exception {
        JSONObject rule = new JSONObject(RULE + "}").put("operation_name", "_GetOrder9");
        run("mock_set", rule.toString());
        for (Object invalid : new Object[]{"", "5First", "Name!", "ö", "a\n", true, 5,
                new String(new char[129]).replace('\0', 'a')}) {
            assertTrue(DebugNetwork.action("mock_set", rule.put("operation_name", invalid).toString()).has("error"));
        }
        rule.put("operation_name", "_GetOrder9");
        for (JSONObject invalid : new JSONObject[]{new JSONObject().put("Authorization", "sensitive"),
                new JSONObject().put("Host", "test.invalid"), new JSONObject().put("X", "Bearer PRIVATE"),
                new JSONObject().put("X-Shop", "North").put("x-shop", "South"),
                new JSONObject().put("Cookie", "PRIVATE"), new JSONObject().put("Set-Cookie", "PRIVATE")}) {
            assertTrue(DebugNetwork.action("mock_set", rule.put("request_headers", invalid).toString()).has("error"));
        }
        try (Response r = request()) { assertEquals(201, r.code()); }
        Request req = new Request.Builder().url(URL + "&operationName=Other&operation%4Eame=%5FGetOrder9").build();
        try (Response r = request(req, false)) { assertEquals(429, r.code()); }
        try (Response r = request(req, false)) { assertEquals(201, r.code()); }
        assertFalse(run("trace_read", "{}").toString().contains("_GetOrder9"));
    }

    @Test public void operationMatcherSkipsCustomLargeMalformedAndNonJsonBodies() throws Exception {
        JSONObject stub = new JSONObject(RULE + "}").put("method", "POST").put("once", false)
            .put("operation_name", "ProductList");
        run("mock_set", stub.toString());
        AtomicInteger accessed = new AtomicInteger();
        RequestBody custom = new RequestBody() {
            @Override public boolean isOneShot() { accessed.incrementAndGet(); return true; }
            @Override public boolean isDuplex() { accessed.incrementAndGet(); return true; }
            @Override public long contentLength() { accessed.incrementAndGet(); return 200; }
            @Override public MediaType contentType() { accessed.incrementAndGet(); return MediaType.get("application/json"); }
            @Override public void writeTo(okio.BufferedSink sink) { accessed.incrementAndGet(); }
        };
        Request.Builder builder = new Request.Builder().url(URL + "&operationName=ProductList");
        MediaType type = MediaType.get("application/json");
        String valid = "{\"operationName\":\"ProductList\"}";
        String large = valid + new String(new char[16385 - valid.length()]).replace('\0', ' ');
        for (RequestBody b : new RequestBody[]{custom, RequestBody.create(large, type),
                RequestBody.create(valid + "{}", type), RequestBody.create(valid, MediaType.get("text/plain")),
                RequestBody.create("{\"operationName\":7}", type), RequestBody.create("{\"nested\":" + valid + "}", type)}) {
            try (Response r = request(builder.post(b).build(), false)) { assertEquals(201, r.code()); }
        }
        assertEquals(0, accessed.get());
        try (Response r = request(builder.post(RequestBody.create(okio.ByteString.encodeUtf8(valid), null)).build(), false)) {
            assertEquals(429, r.code());
        }
        stub.put("request_headers", new JSONObject().put("Content-Type", "application/json")).put("status", 207)
            .put("rule_id", "withMime");
        run("mock_set", stub.toString());
        try (Response r = request(builder.post(RequestBody.create(valid.getBytes(java.nio.charset.StandardCharsets.UTF_8),
                type)).build(), false)) { assertEquals(207, r.code()); }
        try (Response r = request(builder.post(custom).build(), false)) { assertEquals(201, r.code()); }
        assertEquals(0, accessed.get());
    }

    @Test public void filterMetadataUsesOnlyCanonicalTypesAndEffectiveInlineLength() throws Exception {
        Request req = new Request.Builder().url(URL).post(RequestBody.create(
            "ignore{ \"name\": \"PRIVATE\" }ignore".getBytes(java.nio.charset.StandardCharsets.UTF_8),
            MediaType.get("application/private+json; x-private=PRIVATE"), 6, 21)).build();
        try (Response r = request(req, false, chain -> new Response.Builder().request(chain.request())
                .protocol(Protocol.HTTP_2).code(200).message("OK")
                .header("Content-Type", "APPLICATION/XHTML+XML; charset=utf-8; private=PRIVATE")
                .body(ResponseBody.create("PRIVATE", null)).build())) {
            assertEquals("PRIVATE", r.body().string());
        }
        try (Response r = request()) { assertEquals(JSON, r.body().string()); }
        Request bytes = req.newBuilder().post(RequestBody.create(okio.ByteString.encodeUtf8("ğ"),
                MediaType.get("application/PRIVATE"))).build();
        try (Response r = request(bytes, false)) { assertEquals(201, r.code()); }
        JSONObject trace = run("trace_read", "{}");
        assertFalse(trace.getBoolean("details_enabled"));
        assertFalse(trace.has("curl_ids"));
        assertFalse(trace.toString().toLowerCase(java.util.Locale.ROOT).contains("private"));
        assertFalse(trace.toString().contains("charset"));
        JSONArray rows = trace.getJSONArray("events");
        assertEquals(21, rows.getJSONObject(0).getLong("request_bytes"));
        assertEquals("json", rows.getJSONObject(0).getString("request_kind"));
        assertEquals("html", rows.getJSONObject(0).getString("response_kind"));
        assertEquals("h2", rows.getJSONObject(0).getString("http_version"));
        assertEquals(0, rows.getJSONObject(1).getLong("request_bytes"));
        assertFalse(rows.getJSONObject(1).has("request_kind"));
        assertEquals("json", rows.getJSONObject(1).getString("response_kind"));
        assertEquals("h1", rows.getJSONObject(1).getString("http_version"));
        assertEquals(2, rows.getJSONObject(2).getLong("request_bytes"));
        assertEquals("other", rows.getJSONObject(2).getString("request_kind"));
    }

    @Test public void filterMetadataNeverCallsAppBodiesOrGuessesUnknownLengthsAndProtocols() throws Exception {
        AtomicInteger calls = new AtomicInteger();
        RequestBody custom = new RequestBody() {
            @Override public boolean isOneShot() { calls.incrementAndGet(); return true; }
            @Override public boolean isDuplex() { calls.incrementAndGet(); return true; }
            @Override public long contentLength() { calls.incrementAndGet(); return 12; }
            @Override public MediaType contentType() { calls.incrementAndGet(); return MediaType.get("text/plain"); }
            @Override public void writeTo(okio.BufferedSink sink) { calls.incrementAndGet(); }
        };
        ResponseBody returned = new ResponseBody() {
            @Override public long contentLength() { calls.incrementAndGet(); return 12; }
            @Override public MediaType contentType() { calls.incrementAndGet(); return MediaType.get("text/plain"); }
            @Override public okio.BufferedSource source() { calls.incrementAndGet(); return new okio.Buffer(); }
            @Override public void close() { }
        };
        Request req = new Request.Builder().url(URL).header("Content-Length", "123").post(custom).build();
        try (Response r = request(req, false, chain -> new Response.Builder().request(chain.request())
                .protocol(Protocol.SPDY_3).code(200).message("OK").body(returned).build())) {
            assertSame(returned, r.body());
        }
        assertEquals(0, calls.get());
        JSONObject row = events().getJSONObject(0);
        for (String key : new String[]{"request_kind", "response_kind", "request_bytes", "http_version"})
            assertFalse(row.has(key));
        Request multipart = req.newBuilder().post(new okhttp3.MultipartBody.Builder("PRIVATE")
            .setType(okhttp3.MultipartBody.FORM).addPart(custom).build()).build();
        try (Response r = request(multipart, false)) { assertEquals(201, r.code()); }
        assertEquals(0, calls.get());
        assertFalse(events().getJSONObject(1).has("request_bytes"));
        assertEquals("form", events().getJSONObject(1).getString("request_kind"));
        assertFalse(events().toString().contains("PRIVATE"));
        try (Response r = request(req.newBuilder().get().build(), false)) { assertEquals(201, r.code()); }
        assertFalse(events().getJSONObject(2).has("request_bytes"));
    }

    @Test public void filterMetadataHasClosedVocabularyForReportedMimeTypes() {
        assertNull(DebugNetwork.mediaKind(null));
        assertNull(DebugNetwork.mediaKind("   ; boundary=PRIVATE"));
        for (String[] pair : new String[][]{
                {"json", "application/json", "text/json", "application/graphql+json"},
                {"html", "text/html", "application/xhtml+xml"}, {"xml", "application/xml", "text/xml", "application/rss+xml"},
                {"form", "application/x-www-form-urlencoded", "multipart/form-data; boundary=PRIVATE"},
                {"js", "application/javascript", "text/javascript", "application/x-javascript", "text/ecmascript"},
                {"css", "TEXT/CSS"}, {"media", "image/svg+xml", "audio/mpeg", "video/mp4"},
                {"text", "text/plain", "text/event-stream"}, {"other", "application/octet-stream", "PRIVATE"}}) {
            for (int i = 1; i < pair.length; i++) assertEquals(pair[i], pair[0], DebugNetwork.mediaKind(pair[i]));
        }
    }

    @Test public void platformCallbackRecordsCategoriesWithoutKeepingHeaderValues() throws Exception {
        ResponseCache.setDefault(null);
        DebugNetwork.enable(true);
        ResponseCache observer = ResponseCache.getDefault();
        URL url = new URL(URL);
        assertNull(observer.get(url.toURI(), "POST", Collections.singletonMap("content-type",
            Collections.singletonList("application/x-www-form-urlencoded; value=PRIVATE"))));
        assertNull(observer.put(url.toURI(), new java.net.HttpURLConnection(url) {
            @Override public void connect() { fail("No additional requests"); }
            @Override public void disconnect() { }
            @Override public boolean usingProxy() { return false; }
            @Override public int getResponseCode() { return 200; }
            @Override public long getContentLengthLong() { return 21; }
            @Override public String getHeaderField(String name) {
                assertEquals("Content-Type", name);
                return "image/svg+xml; boundary=PRIVATE";
            }
        }));
        JSONObject event = events().getJSONObject(0);
        assertEquals("form", event.getString("request_kind"));
        assertEquals("media", event.getString("response_kind"));
        assertFalse(event.has("request_bytes"));
        assertFalse(event.has("http_version"));
        assertFalse(event.toString().contains("PRIVATE"));
    }
}
